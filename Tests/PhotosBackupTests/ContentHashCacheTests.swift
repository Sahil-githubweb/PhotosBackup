import XCTest
@testable import PhotosBackup

final class ContentHashCacheTests: XCTestCase {
    private func temporaryURL() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("content-hashes-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let sha1 = Data((0..<20).map { UInt8($0) })
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func key(item: String = "asset:A", resourceType: Int = 1, filename: String = "IMG_1.HEIC",
                     editMark: String = "n", modified: Date? = nil) -> String {
        ContentHashCache.key(item: item, resourceType: resourceType, filename: filename,
                             editMark: editMark, modified: modified ?? date)
    }

    func testKeyIsStableForTheSameVersion() {
        XCTAssertEqual(key(), key())
    }

    func testKeyChangesWithAnythingThatChangesTheBytes() {
        let base = key()
        XCTAssertNotEqual(base, key(item: "asset:B"))
        XCTAssertNotEqual(base, key(item: "editBase:A"))
        XCTAssertNotEqual(base, key(resourceType: 2))
        XCTAssertNotEqual(base, key(filename: "FullSizeRender.heic"))
        XCTAssertNotEqual(base, key(editMark: "t1700000000000"))
        XCTAssertNotEqual(base, key(modified: date.addingTimeInterval(1)))
    }

    func testKeyHoldsNoIdentifierOrFilename() {
        let made = key(item: "asset:SECRET-ID", filename: "Holiday.HEIC")
        XCTAssertFalse(made.contains("SECRET"))
        XCTAssertFalse(made.contains("Holiday"))
    }

    func testStoresAndReturnsAHash() async {
        let cache = ContentHashCache(fileURL: temporaryURL())
        let missing = await cache.hash(for: key())
        XCTAssertNil(missing)
        await cache.store(sha1, for: key())
        let found = await cache.hash(for: key())
        XCTAssertEqual(found, sha1)
    }

    func testIgnoresAnythingThatIsNotASHA1() async {
        let cache = ContentHashCache(fileURL: temporaryURL())
        await cache.store(Data([1, 2, 3]), for: key())
        let found = await cache.hash(for: key())
        XCTAssertNil(found)
    }

    func testSurvivesARelaunch() async {
        let url = temporaryURL()
        let first = ContentHashCache(fileURL: url)
        await first.store(sha1, for: key())
        await first.save()
        let second = ContentHashCache(fileURL: url)
        let found = await second.hash(for: key())
        XCTAssertEqual(found, sha1)
    }

    func testStaysUnderItsCapacity() async {
        let cache = ContentHashCache(fileURL: temporaryURL(), capacity: 20)
        for index in 0..<100 {
            await cache.store(sha1, for: key(item: "asset:\(index)"))
        }
        let count = await cache.count
        XCTAssertLessThanOrEqual(count, 20)
        let newest = await cache.hash(for: key(item: "asset:99"))
        XCTAssertEqual(newest, sha1)
    }

    func testRemoveAllForgetsEverything() async {
        let url = temporaryURL()
        let cache = ContentHashCache(fileURL: url)
        await cache.store(sha1, for: key())
        await cache.save()
        await cache.removeAll()
        let found = await cache.hash(for: key())
        XCTAssertNil(found)
        let reloaded = ContentHashCache(fileURL: url)
        let afterRelaunch = await reloaded.hash(for: key())
        XCTAssertNil(afterRelaunch)
    }
}
