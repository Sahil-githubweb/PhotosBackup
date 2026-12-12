import XCTest
@testable import PhotosBackup

final class RequestPacingTests: XCTestCase {
    func testCallsTakeTurnsAtTheInterval() async throws {
        let pacer = RequestPacer(startingInterval: 0.05, minimumInterval: 0.05, maximumInterval: 1)
        let start = Date()
        for _ in 0..<4 { try await pacer.waitForTurn() }
        // The first call goes at once; the next three wait one interval each.
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.14)
    }

    func testRateLimitWidensAndSuccessNarrowsTheInterval() async {
        let pacer = RequestPacer(startingInterval: 0.4, minimumInterval: 0.2, maximumInterval: 6)
        await pacer.recordRateLimited()
        var interval = await pacer.interval
        XCTAssertEqual(interval, 0.8, accuracy: 0.0001)
        for _ in 0..<10 { await pacer.recordRateLimited() }
        interval = await pacer.interval
        XCTAssertEqual(interval, 6, accuracy: 0.0001)
        for _ in 0..<40 { await pacer.recordSuccess() }
        interval = await pacer.interval
        XCTAssertEqual(interval, 4.8, accuracy: 0.0001)
        for _ in 0..<4000 { await pacer.recordSuccess() }
        interval = await pacer.interval
        XCTAssertEqual(interval, 0.2, accuracy: 0.0001)
    }

    func testOnlySessionLevelErrorsSwitchToNormalUploads() {
        XCTAssertTrue(BackgroundTransferAvailability.meansSessionUnusable(-995))
        XCTAssertTrue(BackgroundTransferAvailability.meansSessionUnusable(-996))
        XCTAssertFalse(BackgroundTransferAvailability.meansSessionUnusable(-997))
        XCTAssertFalse(BackgroundTransferAvailability.meansSessionUnusable(NSURLErrorTimedOut))
        XCTAssertFalse(BackgroundTransferAvailability.meansSessionUnusable(nil))
    }
}
