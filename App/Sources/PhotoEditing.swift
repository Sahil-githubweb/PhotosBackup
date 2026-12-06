import CoreImage
import UIKit

// MARK: - Edit model

/// Everything an edit made in this app changes, stored with the photo as its
/// PhotoKit adjustment data so the edit stays reversible and re-editable.
/// Values are normalized: sliders run -1...1 (or 0...1), geometry is in unit
/// coordinates with the origin at the top left.
struct EditRecipe: Codable, Equatable {
    // Crop & rotate
    var quarterTurns = 0
    var flipped = false
    /// Degrees, clockwise positive, -45...45.
    var straighten: Double = 0
    /// Unit rect in the rotated, straightened image.
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var aspect: CropAspect = .free

    // Suggestions & filters
    var autoEnhance = false
    var filter: FilterPreset = .none
    var filterStrength: Double = 1

    // Light
    var brightness: Double = 0
    var contrast: Double = 0
    var whitePoint: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var blackPoint: Double = 0
    // Color
    var saturation: Double = 0
    var warmth: Double = 0
    var tint: Double = 0
    // Detail
    var pop: Double = 0
    var sharpen: Double = 0
    var denoise: Double = 0
    var vignette: Double = 0

    // Markup
    var strokes: [MarkupStroke] = []

    var isIdentity: Bool { self == EditRecipe() }
    static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
}

struct RGBAColor: Codable, Equatable, Hashable {
    var red: Double, green: Double, blue: Double, alpha: Double = 1
    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: alpha) }
    static let palette: [RGBAColor] = [
        RGBAColor(red: 1, green: 1, blue: 1),
        RGBAColor(red: 0, green: 0, blue: 0),
        RGBAColor(red: 0.96, green: 0.26, blue: 0.21),
        RGBAColor(red: 1, green: 0.76, blue: 0.03),
        RGBAColor(red: 0.30, green: 0.69, blue: 0.31),
        RGBAColor(red: 0.13, green: 0.59, blue: 0.95),
        RGBAColor(red: 0.61, green: 0.15, blue: 0.69),
    ]
}

struct MarkupStroke: Codable, Equatable, Identifiable {
    var id = UUID()
    /// Unit points in the final, cropped image; origin top left.
    var points: [CGPoint]
    var color: RGBAColor
    /// Line width as a fraction of the image's shorter side.
    var width: Double
    var highlighter: Bool
}

enum CropAspect: String, Codable, CaseIterable, Identifiable {
    case free, original, square
    case fourThree = "4:3", threeFour = "3:4"
    case sixteenNine = "16:9", nineSixteen = "9:16"
    case threeTwo = "3:2", twoThree = "2:3"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "Square"
        default: return rawValue
        }
    }

    /// Width / height in pixels, or nil when the crop is unconstrained.
    func ratio(imageSize: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        case .square: return 1
        case .fourThree: return 4.0 / 3
        case .threeFour: return 3.0 / 4
        case .sixteenNine: return 16.0 / 9
        case .nineSixteen: return 9.0 / 16
        case .threeTwo: return 3.0 / 2
        case .twoThree: return 2.0 / 3
        }
    }
}

/// Tone changes a filter preset adds on top of the sliders, scaled by its strength.
struct ToneDelta: Equatable {
    var brightness = 0.0, contrast = 0.0, saturation = 0.0, warmth = 0.0, tint = 0.0
    var blackPoint = 0.0, pop = 0.0, vignette = 0.0
}

enum FilterPreset: String, Codable, CaseIterable, Identifiable {
    case none, vivid, warm, cool, golden, fade, drama, crisp, film, retro, instant, noir, mono, silver

    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "None"
        default: return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    /// Core Image's photo effect underneath, if any.
    var photoEffect: String? {
        switch self {
        case .film: return "CIPhotoEffectChrome"
        case .retro: return "CIPhotoEffectTransfer"
        case .instant: return "CIPhotoEffectInstant"
        case .noir: return "CIPhotoEffectNoir"
        case .mono: return "CIPhotoEffectMono"
        case .silver: return "CIPhotoEffectTonal"
        default: return nil
        }
    }

    var delta: ToneDelta {
        switch self {
        case .vivid: return ToneDelta(contrast: 0.15, saturation: 0.35, pop: 0.2)
        case .warm: return ToneDelta(saturation: 0.1, warmth: 0.35)
        case .cool: return ToneDelta(warmth: -0.35, tint: -0.05)
        case .golden: return ToneDelta(brightness: 0.08, contrast: 0.1, saturation: 0.15, warmth: 0.5, vignette: 0.2)
        case .fade: return ToneDelta(contrast: -0.25, saturation: -0.2, blackPoint: -0.6)
        case .drama: return ToneDelta(contrast: 0.35, saturation: -0.15, pop: 0.5, vignette: 0.35)
        case .crisp: return ToneDelta(contrast: 0.2, saturation: 0.1, pop: 0.35)
        case .film: return ToneDelta(contrast: 0.05)
        case .retro: return ToneDelta(blackPoint: -0.3, vignette: 0.25)
        case .noir: return ToneDelta(contrast: 0.15, vignette: 0.2)
        default: return ToneDelta()
        }
    }
}

enum Adjustment: String, CaseIterable, Identifiable {
    case brightness, contrast, whitePoint, highlights, shadows, blackPoint
    case saturation, warmth, tint
    case pop, sharpen, denoise, vignette

    var id: String { rawValue }

    var title: String {
        switch self {
        case .brightness: return "Brightness"
        case .contrast: return "Contrast"
        case .whitePoint: return "White point"
        case .highlights: return "Highlights"
        case .shadows: return "Shadows"
        case .blackPoint: return "Black point"
        case .saturation: return "Saturation"
        case .warmth: return "Warmth"
        case .tint: return "Tint"
        case .pop: return "Pop"
        case .sharpen: return "Sharpen"
        case .denoise: return "Denoise"
        case .vignette: return "Vignette"
        }
    }

    var symbol: String {
        switch self {
        case .brightness: return "sun.max"
        case .contrast: return "circle.lefthalf.filled"
        case .whitePoint: return "circle"
        case .highlights: return "sun.max.circle"
        case .shadows: return "moon"
        case .blackPoint: return "circle.fill"
        case .saturation: return "drop"
        case .warmth: return "thermometer"
        case .tint: return "eyedropper"
        case .pop: return "sparkle"
        case .sharpen: return "triangle"
        case .denoise: return "aqi.medium"
        case .vignette: return "smallcircle.filled.circle"
        }
    }

    var keyPath: WritableKeyPath<EditRecipe, Double> {
        switch self {
        case .brightness: return \.brightness
        case .contrast: return \.contrast
        case .whitePoint: return \.whitePoint
        case .highlights: return \.highlights
        case .shadows: return \.shadows
        case .blackPoint: return \.blackPoint
        case .saturation: return \.saturation
        case .warmth: return \.warmth
        case .tint: return \.tint
        case .pop: return \.pop
        case .sharpen: return \.sharpen
        case .denoise: return \.denoise
        case .vignette: return \.vignette
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .sharpen, .denoise: return 0...1
        default: return -1...1
        }
    }
}

// MARK: - Geometry

enum CropCorner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

enum EditGeometry {
    static let minimumCropSide: CGFloat = 0.08

    /// Scale of the largest centered rect with the image's own proportions that
    /// still fits inside it after rotating by `degrees`, so straightening never
    /// shows empty corners.
    static func straightenScale(width: CGFloat, height: CGFloat, degrees: Double) -> CGFloat {
        guard width > 0, height > 0 else { return 1 }
        let radians = abs(degrees) * .pi / 180
        let c = CGFloat(cos(radians)), s = CGFloat(sin(radians))
        return min(width / (width * c + height * s), height / (width * s + height * c))
    }

    static func turnedSize(_ size: CGSize, quarterTurns: Int) -> CGSize {
        ((quarterTurns % 4) + 4) % 4 % 2 == 1 ? CGSize(width: size.height, height: size.width) : size
    }

    /// Largest centered unit rect whose pixel proportions are `ratio`.
    static func fitted(ratio: CGFloat?, imageSize: CGSize) -> CGRect {
        guard let ratio, ratio > 0, imageSize.width > 0, imageSize.height > 0 else { return EditRecipe.unitRect }
        let imageRatio = imageSize.width / imageSize.height
        var width: CGFloat = 1, height: CGFloat = 1
        if imageRatio > ratio { width = ratio / imageRatio } else { height = imageRatio / ratio }
        return CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }

    /// Keeps a unit rect inside the image and at least the minimum size,
    /// moving it before shrinking it.
    static func clamped(_ rect: CGRect) -> CGRect {
        var r = rect.standardized
        r.size.width = min(max(r.width, minimumCropSide), 1)
        r.size.height = min(max(r.height, minimumCropSide), 1)
        r.origin.x = min(max(r.minX, 0), 1 - r.width)
        r.origin.y = min(max(r.minY, 0), 1 - r.height)
        return r
    }

    static func moved(_ start: CGRect, by delta: CGSize) -> CGRect {
        clamped(start.offsetBy(dx: delta.width, dy: delta.height))
    }

    /// Drags one corner of the crop while the opposite corner stays put,
    /// keeping the pixel proportions `ratio` when one is set.
    static func resized(_ start: CGRect, corner: CropCorner, by delta: CGSize,
                        ratio: CGFloat?, imageSize: CGSize) -> CGRect {
        let anchor: CGPoint
        var moving: CGPoint
        switch corner {
        case .topLeft: anchor = CGPoint(x: start.maxX, y: start.maxY); moving = CGPoint(x: start.minX, y: start.minY)
        case .topRight: anchor = CGPoint(x: start.minX, y: start.maxY); moving = CGPoint(x: start.maxX, y: start.minY)
        case .bottomLeft: anchor = CGPoint(x: start.maxX, y: start.minY); moving = CGPoint(x: start.minX, y: start.maxY)
        case .bottomRight: anchor = CGPoint(x: start.minX, y: start.minY); moving = CGPoint(x: start.maxX, y: start.maxY)
        }
        moving.x = min(max(moving.x + delta.width, 0), 1)
        moving.y = min(max(moving.y + delta.height, 0), 1)
        let xSign: CGFloat = (corner == .topRight || corner == .bottomRight) ? 1 : -1
        let ySign: CGFloat = (corner == .bottomLeft || corner == .bottomRight) ? 1 : -1
        // Room left between the anchor and the image edge in the drag direction.
        let roomX = xSign > 0 ? 1 - anchor.x : anchor.x
        let roomY = ySign > 0 ? 1 - anchor.y : anchor.y
        var width = max(minimumCropSide, min(abs(moving.x - anchor.x), roomX))
        var height = max(minimumCropSide, min(abs(moving.y - anchor.y), roomY))
        if let ratio, ratio > 0, imageSize.width > 0, imageSize.height > 0 {
            // Unit height for a unit width at this pixel ratio.
            let factor = imageSize.width / (ratio * imageSize.height)
            height = width * factor
            if height > roomY { height = roomY; width = height / factor }
            if width > roomX { width = roomX; height = width * factor }
        }
        let originX = xSign > 0 ? anchor.x : anchor.x - width
        let originY = ySign > 0 ? anchor.y : anchor.y - height
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    /// Inverse of an EXIF orientation: turns an upright image back into the
    /// orientation its source was stored in.
    static func inverse(_ orientation: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .left: return .right
        case .right: return .left
        default: return orientation
        }
    }
}

extension CIImage {
    /// The same image with its extent moved to the origin.
    func zeroed() -> CIImage {
        transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
}

// MARK: - Rendering

/// Applies an `EditRecipe` to an upright image. Every step is resolution
/// independent, so the small preview and the full-size save look the same.
final class EditRenderer {
    let context: CIContext
    private var autoFilters: [CIFilter]?
    private var markupCache: (strokes: [MarkupStroke], size: CGSize, image: CIImage)?

    init(context: CIContext = CIContext(options: [.cacheIntermediates: false])) {
        self.context = context
    }

    /// - Parameters:
    ///   - includeCrop: false shows the whole rotated image, for the crop tool.
    ///   - includeMarkup: false leaves strokes off, for the markup tool, which
    ///     draws them live itself.
    func render(_ input: CIImage, recipe: EditRecipe, includeCrop: Bool = true, includeMarkup: Bool = true) -> CIImage {
        var image = input.zeroed()
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return input }
        let detailScale = max(extent.width, extent.height) / 4000

        if recipe.autoEnhance {
            let filters = autoFilters ?? image.autoAdjustmentFilters(options: [.redEye: false])
            autoFilters = filters
            for filter in filters {
                filter.setValue(image, forKey: kCIInputImageKey)
                image = (filter.outputImage ?? image).cropped(to: extent)
            }
        }

        let strength = recipe.filterStrength
        let delta = recipe.filter.delta
        image = applyTone(image, recipe: recipe, delta: delta, strength: strength).cropped(to: extent)

        if let effect = recipe.filter.photoEffect {
            let filtered = image.applyingFilter(effect)
            image = strength >= 1 ? filtered : image.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: filtered, kCIInputTimeKey: max(0, strength),
            ])
            image = image.cropped(to: extent)
        }

        let pop = clamp(recipe.pop + delta.pop * strength)
        if pop != 0 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 25 * detailScale, kCIInputIntensityKey: pop * 0.5,
            ]).cropped(to: extent)
        }
        if recipe.denoise > 0 {
            image = image.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": 0.02 * recipe.denoise, "inputSharpness": 0.4,
            ]).cropped(to: extent)
        }
        if recipe.sharpen > 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: recipe.sharpen * 0.8, kCIInputRadiusKey: max(0.5, 1.69 * detailScale * 2),
            ]).cropped(to: extent)
        }

        image = applyGeometry(image, recipe: recipe, includeCrop: includeCrop)

        let vignette = clamp(recipe.vignette + delta.vignette * strength)
        if vignette != 0 {
            let e = image.extent
            image = image.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: e.midX, y: e.midY),
                kCIInputRadiusKey: hypot(e.width, e.height) * 0.45,
                kCIInputIntensityKey: vignette,
                "inputFalloff": 0.6,
            ]).cropped(to: e)
        }

        if includeMarkup, !recipe.strokes.isEmpty, let overlay = markup(recipe.strokes, size: image.extent.size) {
            image = overlay.composited(over: image).cropped(to: image.extent)
        }
        return image
    }

    private func clamp(_ value: Double, _ range: ClosedRange<Double> = -1...1) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private func applyTone(_ input: CIImage, recipe r: EditRecipe, delta d: ToneDelta, strength s: Double) -> CIImage {
        var image = input
        let brightness = clamp(r.brightness + d.brightness * s)
        let contrast = clamp(r.contrast + d.contrast * s)
        let saturation = clamp(r.saturation + d.saturation * s)
        let warmth = clamp(r.warmth + d.warmth * s)
        let tint = clamp(r.tint + d.tint * s)
        let blackPoint = clamp(r.blackPoint + d.blackPoint * s)

        if brightness != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: brightness * 1.2])
        }
        if r.highlights < 0 || r.shadows != 0 {
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1 + min(0, r.highlights) * 0.8,
                "inputShadowAmount": r.shadows * 0.8,
            ])
        }
        if contrast != 0 || saturation != 0 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + contrast * 0.4,
                kCIInputSaturationKey: max(0, 1 + saturation),
                kCIInputBrightnessKey: 0,
            ])
        }
        if r.whitePoint != 0 || blackPoint != 0 || r.highlights > 0 {
            let points: [CGFloat] = [
                CGFloat(min(max(-blackPoint * 0.08, 0), 0.08)),
                CGFloat(0.25 - blackPoint * 0.05),
                CGFloat(0.5 + r.whitePoint * 0.02),
                CGFloat(0.75 + max(0, r.highlights) * 0.07 + r.whitePoint * 0.05),
                CGFloat(1 + min(0, r.whitePoint) * 0.08),
            ]
            image = image.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: points[0]),
                "inputPoint1": CIVector(x: 0.25, y: points[1]),
                "inputPoint2": CIVector(x: 0.5, y: points[2]),
                "inputPoint3": CIVector(x: 0.75, y: points[3]),
                "inputPoint4": CIVector(x: 1, y: points[4]),
            ])
        }
        if warmth != 0 || tint != 0 {
            // A plain channel matrix: warm lifts red and lowers blue, a magenta
            // tint lowers green. Predictable in either direction.
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(1 + 0.12 * warmth + 0.04 * tint), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(1 - 0.08 * tint), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(1 - 0.12 * warmth + 0.04 * tint), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        return image
    }

    private func applyGeometry(_ input: CIImage, recipe r: EditRecipe, includeCrop: Bool) -> CIImage {
        var image = input
        for _ in 0..<(((r.quarterTurns % 4) + 4) % 4) {
            image = image.oriented(.right).zeroed()
        }
        if r.flipped { image = image.oriented(.upMirrored).zeroed() }
        if r.straighten != 0 {
            let e = image.extent
            let scale = EditGeometry.straightenScale(width: e.width, height: e.height, degrees: r.straighten)
            let center = CGPoint(x: e.midX, y: e.midY)
            let rotation = CGAffineTransform(translationX: center.x, y: center.y)
                .rotated(by: CGFloat(-r.straighten * .pi / 180))
                .translatedBy(x: -center.x, y: -center.y)
            let w = e.width * scale, h = e.height * scale
            image = image.clampedToExtent().transformed(by: rotation)
                .cropped(to: CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h))
                .zeroed()
        }
        let crop = EditGeometry.clamped(r.crop)
        if includeCrop, crop != EditRecipe.unitRect {
            let e = image.extent
            let rect = CGRect(x: crop.minX * e.width, y: (1 - crop.maxY) * e.height,
                              width: crop.width * e.width, height: crop.height * e.height)
                .integral.intersection(e)
            if !rect.isEmpty { image = image.cropped(to: rect).zeroed() }
        }
        return image
    }

    /// Strokes drawn at up to 4096 px on the long side, then scaled to the
    /// image: a 48 MP canvas would cost hundreds of MB for a few lines.
    private func markup(_ strokes: [MarkupStroke], size: CGSize) -> CIImage? {
        if let cache = markupCache, cache.strokes == strokes, cache.size == size { return cache.image }
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, 4096 / max(size.width, size.height))
        let canvas = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let drawn = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
            MarkupDrawing.draw(strokes, in: context.cgContext, size: canvas)
        }
        guard let cgImage = drawn.cgImage else { return nil }
        let overlay = CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(scaleX: size.width / canvas.width, y: size.height / canvas.height))
        markupCache = (strokes, size, overlay)
        return overlay
    }

    /// A finished render as a picture for the screen.
    func cgImage(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: image.extent)
    }
}

enum MarkupDrawing {
    /// Draws unit-coordinate strokes into a top-left-origin context of `size`.
    static func draw(_ strokes: [MarkupStroke], in context: CGContext, size: CGSize) {
        let side = min(size.width, size.height)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes where !stroke.points.isEmpty {
            var color = stroke.color
            if stroke.highlighter { color.alpha = 0.4 }
            context.setStrokeColor(color.uiColor.cgColor)
            context.setLineWidth(CGFloat(stroke.width) * side * (stroke.highlighter ? 2.5 : 1))
            let points = stroke.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            context.beginPath()
            context.move(to: points[0])
            if points.count == 1 {
                context.addLine(to: points[0])
            } else {
                for point in points.dropFirst() { context.addLine(to: point) }
            }
            context.strokePath()
        }
    }
}
