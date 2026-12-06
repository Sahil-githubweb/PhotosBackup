import CoreImage
import XCTest
@testable import PhotosBackup

final class PhotoEditingTests: XCTestCase {

    // MARK: Geometry

    func testStraightenScaleIsOneWhenLevelAndShrinksWhenTilted() {
        XCTAssertEqual(EditGeometry.straightenScale(width: 4000, height: 3000, degrees: 0), 1, accuracy: 1e-9)
        let tilted = EditGeometry.straightenScale(width: 4000, height: 3000, degrees: 10)
        XCTAssertLessThan(tilted, 1)
        XCTAssertGreaterThan(tilted, 0.5)
        XCTAssertEqual(tilted, EditGeometry.straightenScale(width: 4000, height: 3000, degrees: -10), accuracy: 1e-9)
    }

    func testStraightenedRectFitsInsideTheRotatedImage() {
        // Every corner of the shrunken rect must lie inside the rotated original.
        let w: CGFloat = 4000, h: CGFloat = 3000, degrees = 17.0
        let k = EditGeometry.straightenScale(width: w, height: h, degrees: degrees)
        let r = degrees * .pi / 180
        for (sx, sy) in [(-1.0, -1.0), (1, -1), (-1, 1), (1, 1)] {
            let x = CGFloat(sx) * w * k / 2, y = CGFloat(sy) * h * k / 2
            // Corner expressed in the rotated image's own axes.
            let u = x * CGFloat(cos(r)) + y * CGFloat(sin(r))
            let v = -x * CGFloat(sin(r)) + y * CGFloat(cos(r))
            XCTAssertLessThanOrEqual(abs(u), w / 2 + 0.5)
            XCTAssertLessThanOrEqual(abs(v), h / 2 + 0.5)
        }
    }

    func testFittedSquareInLandscapeUsesFullHeight() {
        let rect = EditGeometry.fitted(ratio: 1, imageSize: CGSize(width: 4000, height: 3000))
        XCTAssertEqual(rect.height, 1, accuracy: 1e-9)
        XCTAssertEqual(rect.width, 0.75, accuracy: 1e-9)
        XCTAssertEqual(rect.midX, 0.5, accuracy: 1e-9)
        XCTAssertEqual(EditGeometry.fitted(ratio: nil, imageSize: CGSize(width: 10, height: 10)), EditRecipe.unitRect)
    }

    func testResizeKeepsThePixelRatioAndStaysInside() {
        let size = CGSize(width: 4000, height: 3000)
        let start = EditGeometry.fitted(ratio: 1, imageSize: size)
        for corner in CropCorner.allCases {
            let resized = EditGeometry.resized(start, corner: corner, by: CGSize(width: 0.9, height: -0.9),
                                               ratio: 1, imageSize: size)
            XCTAssertEqual(resized.width * size.width / (resized.height * size.height), 1, accuracy: 1e-6, "\(corner)")
            XCTAssertGreaterThanOrEqual(resized.minX, -1e-9)
            XCTAssertGreaterThanOrEqual(resized.minY, -1e-9)
            XCTAssertLessThanOrEqual(resized.maxX, 1 + 1e-9)
            XCTAssertLessThanOrEqual(resized.maxY, 1 + 1e-9)
        }
    }

    func testFreeResizeMovesOnlyTheDraggedCorner() {
        let start = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        let resized = EditGeometry.resized(start, corner: .bottomRight, by: CGSize(width: 0.1, height: -0.1),
                                           ratio: nil, imageSize: CGSize(width: 100, height: 100))
        XCTAssertEqual(resized.minX, 0.2, accuracy: 1e-9)
        XCTAssertEqual(resized.minY, 0.2, accuracy: 1e-9)
        XCTAssertEqual(resized.width, 0.6, accuracy: 1e-9)
        XCTAssertEqual(resized.height, 0.4, accuracy: 1e-9)
    }

    func testMoveIsClampedToTheImage() {
        let moved = EditGeometry.moved(CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.4), by: CGSize(width: 1, height: 1))
        XCTAssertEqual(moved.maxX, 1, accuracy: 1e-9)
        XCTAssertEqual(moved.maxY, 1, accuracy: 1e-9)
        XCTAssertEqual(moved.width, 0.4, accuracy: 1e-9)
    }

    func testOrientationInverseRoundTrips() {
        let all: [CGImagePropertyOrientation] = [.up, .upMirrored, .down, .downMirrored, .left, .leftMirrored, .right, .rightMirrored]
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 30, height: 20))
        for orientation in all {
            let back = image.oriented(orientation).oriented(EditGeometry.inverse(orientation))
            XCTAssertEqual(back.extent.size, image.extent.size, "\(orientation.rawValue)")
        }
    }

    // MARK: Recipe

    func testRecipeRoundTripsThroughAdjustmentData() throws {
        var recipe = EditRecipe()
        recipe.quarterTurns = 1
        recipe.straighten = -4.5
        recipe.crop = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        recipe.aspect = .square
        recipe.filter = .golden
        recipe.filterStrength = 0.5
        recipe.brightness = 0.3
        recipe.strokes = [MarkupStroke(points: [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.4, y: 0.5)],
                                       color: RGBAColor.palette[2], width: 0.01, highlighter: true)]
        let decoded = try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe))
        XCTAssertEqual(decoded, recipe)
        XCTAssertFalse(decoded.isIdentity)
        XCTAssertTrue(EditRecipe().isIdentity)
    }

    func testSuggestionsToggleOnAndOff() {
        var recipe = EditRecipe()
        EditSuggestion.warm.toggle(&recipe)
        XCTAssertTrue(EditSuggestion.warm.isActive(in: recipe))
        EditSuggestion.warm.toggle(&recipe)
        XCTAssertTrue(recipe.isIdentity)
        EditSuggestion.enhance.toggle(&recipe)
        XCTAssertTrue(recipe.autoEnhance)
    }

    // MARK: Rendering

    private func solid(_ width: CGFloat, _ height: CGFloat) -> CIImage {
        CIImage(color: CIColor(red: 0.5, green: 0.4, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    func testIdentityKeepsTheSize() {
        let out = EditRenderer().render(solid(400, 300), recipe: EditRecipe())
        XCTAssertEqual(out.extent.size, CGSize(width: 400, height: 300))
    }

    func testQuarterTurnSwapsTheSides() {
        var recipe = EditRecipe()
        recipe.quarterTurns = 1
        XCTAssertEqual(EditRenderer().render(solid(400, 300), recipe: recipe).extent.size, CGSize(width: 300, height: 400))
    }

    func testCropTakesTheUnitRect() {
        var recipe = EditRecipe()
        recipe.crop = CGRect(x: 0.25, y: 0, width: 0.5, height: 0.5)
        XCTAssertEqual(EditRenderer().render(solid(400, 300), recipe: recipe).extent.size, CGSize(width: 200, height: 150))
        XCTAssertEqual(EditRenderer().render(solid(400, 300), recipe: recipe, includeCrop: false).extent.size,
                       CGSize(width: 400, height: 300))
    }

    func testStraightenKeepsTheProportionsAndHasFiniteExtent() {
        var recipe = EditRecipe()
        recipe.straighten = 8
        recipe.vignette = 0.5
        recipe.pop = 0.4
        let out = EditRenderer().render(solid(400, 300), recipe: recipe)
        XCTAssertFalse(out.extent.isInfinite)
        XCTAssertEqual(out.extent.width / out.extent.height, 400.0 / 300.0, accuracy: 0.02)
        XCTAssertLessThan(out.extent.width, 400)
    }

    func testEveryAdjustmentAndFilterRendersAFiniteImage() {
        let renderer = EditRenderer()
        for adjustment in Adjustment.allCases {
            var recipe = EditRecipe()
            recipe[keyPath: adjustment.keyPath] = adjustment.range.upperBound
            let out = renderer.render(solid(64, 48), recipe: recipe)
            XCTAssertEqual(out.extent.size, CGSize(width: 64, height: 48), adjustment.title)
            XCTAssertNotNil(renderer.cgImage(out), adjustment.title)
        }
        for preset in FilterPreset.allCases {
            var recipe = EditRecipe()
            recipe.filter = preset
            recipe.filterStrength = 0.6
            XCTAssertEqual(renderer.render(solid(64, 48), recipe: recipe).extent.size, CGSize(width: 64, height: 48), preset.title)
        }
    }

    func testMarkupLeavesTheSizeAlone() {
        var recipe = EditRecipe()
        recipe.strokes = [MarkupStroke(points: [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)],
                                       color: RGBAColor.palette[0], width: 0.02, highlighter: false)]
        let out = EditRenderer().render(solid(200, 100), recipe: recipe)
        XCTAssertEqual(out.extent.size, CGSize(width: 200, height: 100))
    }

    // MARK: Gallery badges

    func testGalleryBadges() {
        let completed: Set<String> = [
            "asset:A", UploadQueue.editStateKey(assetIdentifier: "A", editMark: "n"),
            "asset:B", UploadQueue.editStateKey(assetIdentifier: "B", editMark: "t100"),
        ]
        var waiting = UploadItem(source: .asset(localIdentifier: "C"))
        waiting.state = .queued
        var failed = UploadItem(source: .asset(localIdentifier: "D"))
        failed.state = .failed(reason: "x", retryable: true)
        var working = UploadItem(source: .asset(localIdentifier: "E"))
        working.state = .uploading(fraction: 0.5)
        let index = GalleryBackupIndex(completedKeys: completed, items: [waiting, failed, working])

        XCTAssertEqual(index.badge(for: "A", editMark: "n"), .backedUp)
        XCTAssertEqual(index.badge(for: "B", editMark: "t200"), .editedSinceBackup)
        XCTAssertEqual(index.badge(for: "B", editMark: "t100"), .backedUp)
        XCTAssertEqual(index.badge(for: "C", editMark: "n"), .waiting)
        XCTAssertEqual(index.badge(for: "D", editMark: "n"), .failed)
        XCTAssertEqual(index.badge(for: "E", editMark: "n"), .inProgress)
        XCTAssertEqual(index.badge(for: "Z", editMark: "n"), .notBackedUp)
    }
}

final class EditReplacementTests: XCTestCase {
    private let old = Data(repeating: 1, count: 20)
    private let new = Data(repeating: 2, count: 20)
    private func pending(daysAgo: Double = 0) -> PendingEditReplacement {
        PendingEditReplacement(assetIdentifier: "A", previousHash: old,
                               editedAt: Date().addingTimeInterval(-daysAgo * 86_400))
    }

    func testTrashesOnlyWhenTheEditedVersionIsInGoogleAndTheOldOneStillIs() {
        XCTAssertEqual(EditReplacementPolicy.step(for: pending(), currentHash: new,
                                                  editedVersionOnGoogle: true, previousOnGoogle: true), .trashPrevious)
    }

    func testWaitsWhileTheEditedVersionIsNotBackedUp() {
        XCTAssertEqual(EditReplacementPolicy.step(for: pending(), currentHash: new,
                                                  editedVersionOnGoogle: false, previousOnGoogle: true), .wait)
    }

    func testNeverTrashesWhenThePhotoStillMatchesTheOldVersion() {
        // Unsaved or reverted edit: the old bytes are the only copy.
        XCTAssertEqual(EditReplacementPolicy.step(for: pending(), currentHash: old,
                                                  editedVersionOnGoogle: true, previousOnGoogle: true), .wait)
    }

    func testWaitsWhileThePhotoCannotBeRead() {
        XCTAssertEqual(EditReplacementPolicy.step(for: pending(), currentHash: nil,
                                                  editedVersionOnGoogle: false, previousOnGoogle: false), .wait)
    }

    func testDropsWhenTheOldVersionIsAlreadyGone() {
        guard case .drop = EditReplacementPolicy.step(for: pending(), currentHash: new,
                                                      editedVersionOnGoogle: true, previousOnGoogle: false) else {
            return XCTFail("expected drop")
        }
    }

    func testGivesUpAfterThirtyDays() {
        guard case .drop = EditReplacementPolicy.step(for: pending(daysAgo: 31), currentHash: new,
                                                      editedVersionOnGoogle: false, previousOnGoogle: true) else {
            return XCTFail("expected drop")
        }
    }

    @MainActor
    func testPendingReplacementsPersistAndAreNotDuplicated() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replacements-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = EditReplacementCoordinator(exporter: MediaExporter(), client: { nil }, fileURL: url)
        first.record(pending())
        first.record(pending())
        XCTAssertEqual(first.pending.count, 1)
        let reloaded = EditReplacementCoordinator(exporter: MediaExporter(), client: { nil }, fileURL: url)
        XCTAssertEqual(reloaded.pending.first?.previousHash, old)
    }

    func testTrashRequestCarriesTheDedupKeys() throws {
        let hash = Data((0..<20).map { UInt8($0 * 13 % 256) })
        let key = GPMCClient.dedupKey(sha1: hash)
        XCTAssertFalse(key.contains("+") || key.contains("/") || key.contains("="))
        XCTAssertEqual(key.count, 27)
        let body = GPMCClient.trashRequestBody(dedupKeys: [key, "second"])
        let fields = try Proto.fields(body)
        XCTAssertEqual(fields[3]?.compactMap { String(data: $0, encoding: .utf8) }, [key, "second"])
        XCTAssertEqual(try Proto.number(2, in: body), 1)
        XCTAssertEqual(try Proto.number(4, in: body), 1)
        let client = try XCTUnwrap(fields[9]?.first)
        XCTAssertEqual(try Proto.number(1, in: client), 5)
        let version = try XCTUnwrap(Proto.fields(client)[2]?.first)
        XCTAssertEqual(try Proto.number(1, in: version), GPMCClient.clientVersionCode)
        XCTAssertEqual(try Proto.string(at: [2], in: version), "28")
    }
}
