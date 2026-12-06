import CoreImage
import Photos
import UIKit

/// What the editor hands back after saving.
struct PhotoEditResult {
    /// SHA-1 of the version the edit replaced, as a backup uploads it; nil
    /// when it could not be read (only in iCloud) or for a copy.
    var previousHash: Data?
    /// Whether the photo already carried an edit before this one.
    var wasEditedBefore: Bool
    var savedAsCopy: Bool
}

/// Reads and writes edits through PhotoKit. Saving in place keeps the original
/// inside the photo, so Revert in this app or in Photos undoes the edit, and
/// iOS asks before each change.
enum PhotoEditSaver {
    static let formatIdentifier = "com.g8row.photosbackup.edit"
    static let formatVersion = "1"

    enum Failure: LocalizedError {
        case noInput
        case unreadable
        case renderFailed
        case cancelled

        var errorDescription: String? {
            switch self {
            case .noInput: return "The photo couldn't be opened for editing."
            case .unreadable: return "The photo's image couldn't be read."
            case .renderFailed: return "The edited photo couldn't be created."
            case .cancelled: return "Editing was cancelled."
            }
        }
    }

    struct Session {
        let input: PHContentEditingInput
        /// The upright, unedited image the recipe applies to.
        let base: CIImage
        /// The recipe of an earlier edit made in this app, to keep editing it.
        let restored: EditRecipe?
    }

    static func open(_ asset: PHAsset) async throws -> Session {
        let input = try await contentEditingInput(for: asset)
        guard let base = uprightImage(from: input) else { throw Failure.unreadable }
        return Session(input: input, base: base, restored: restoredRecipe(from: input))
    }

    private static func contentEditingInput(for asset: PHAsset) async throws -> PHContentEditingInput {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        // Accepting our own adjustment data makes PhotoKit hand over the
        // unedited original, so a second edit builds on it, not on the render.
        options.canHandleAdjustmentData = { data in
            data.formatIdentifier == formatIdentifier && data.formatVersion == formatVersion
        }
        return try await withCheckedThrowingContinuation { continuation in
            asset.requestContentEditingInput(with: options) { input, info in
                if let input {
                    continuation.resume(returning: input)
                } else if (info[PHContentEditingInputCancelledKey] as? Bool) == true {
                    continuation.resume(throwing: Failure.cancelled)
                } else {
                    continuation.resume(throwing: (info[PHContentEditingInputErrorKey] as? Error) ?? Failure.noInput)
                }
            }
        }
    }

    static func restoredRecipe(from input: PHContentEditingInput) -> EditRecipe? {
        guard let data = input.adjustmentData,
              data.formatIdentifier == formatIdentifier, data.formatVersion == formatVersion else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: data.data)
    }

    static func uprightImage(from input: PHContentEditingInput) -> CIImage? {
        guard let url = input.fullSizeImageURL, let image = CIImage(contentsOf: url) else { return nil }
        return image.oriented(forExifOrientation: input.fullSizeImageOrientation).zeroed()
    }

    /// Saves over the photo, keeping the original inside it.
    static func save(_ recipe: EditRecipe, session: Session, asset: PHAsset) async throws {
        let output = PHContentEditingOutput(contentEditingInput: session.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: formatIdentifier, formatVersion: formatVersion,
                                                 data: try JSONEncoder().encode(recipe))
        let renderer = EditRenderer()
        if asset.mediaSubtypes.contains(.photoLive),
           let live = PHLivePhotoEditingContext(livePhotoEditingInput: session.input) {
            // Live Photo frames arrive in their stored orientation: turn each
            // upright, edit it, and turn it back.
            let orientation = live.orientation
            let back = EditGeometry.inverse(orientation)
            live.frameProcessor = { frame, _ in
                let upright = frame.image.oriented(orientation).zeroed()
                return renderer.render(upright, recipe: recipe).oriented(back).zeroed()
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                live.saveLivePhoto(to: output, options: nil) { success, error in
                    if success { continuation.resume() } else { continuation.resume(throwing: error ?? Failure.renderFailed) }
                }
            }
        } else {
            let edited = renderer.render(session.base, recipe: recipe)
            let data = try jpegData(edited, properties: session.base.properties, context: renderer.context)
            try data.write(to: output.renderedContentURL, options: .atomic)
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).contentEditingOutput = output
        }
    }

    /// Saves the edit as a new photo and leaves the original untouched.
    static func saveCopy(_ recipe: EditRecipe, session: Session, of asset: PHAsset) async throws {
        let renderer = EditRenderer()
        let edited = renderer.render(session.base, recipe: recipe)
        let data = try jpegData(edited, properties: session.base.properties, context: renderer.context)
        let created = asset.creationDate
        let location = asset.location
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
            request.creationDate = created
            request.location = location
        }
    }

    static func revert(_ asset: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).revertAssetContentToOriginal()
        }
    }

    /// A full-quality JPEG carrying the original's metadata, marked upright
    /// because the rotation is already in the pixels.
    static func jpegData(_ image: CIImage, properties: [String: Any], context: CIContext) throws -> Data {
        var metadata = properties
        metadata[kCGImagePropertyOrientation as String] = 1
        metadata.removeValue(forKey: kCGImagePropertyPixelWidth as String)
        metadata.removeValue(forKey: kCGImagePropertyPixelHeight as String)
        if var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            metadata[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = context.jpegRepresentation(of: image.settingProperties(metadata), colorSpace: space,
                                                    options: [quality: 0.93]) else {
            throw Failure.renderFailed
        }
        return data
    }

    static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.errorDescription ?? "Something went wrong." }
        if let photos = error as? PHPhotosError {
            switch photos.code {
            case .userCancelled:
                return "Not saved: permission to change the photo wasn't given."
            case .accessUserDenied, .accessRestricted:
                return "Not saved: Photos Backup isn't allowed to change photos. Allow full access in Settings → Privacy & Security → Photos."
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
