import XCTest
@testable import STV

final class JarDetailRequestsTests: XCTestCase {
    private func waitFor(_ count: Int, in group: JarDetailRequests) async throws {
        for _ in 0..<200 where group.waiterCount != count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(group.waiterCount, count)
    }

    func testCancelledCallerLeavesOtherReadersAndNextOpenFetchesAgain() async throws {
        let group = JarDetailRequests()
        let reply = TVBoxOnce<String>()
        defer { reply.resolve(.failure(CancellationError())); group.invalidate() }
        let first = Task {
            try await group.load(site: "a", video: "x") {
                let text: String = try await withCheckedThrowingContinuation { c in reply.deliver { c.resume(with: $0) } }
                try Task.checkCancellation()
                return text
            }
        }
        try await waitFor(1, in: group)
        let others = (0..<2).map { _ in
            Task {
                try await group.load(site: "a", video: "x") {
                    XCTFail("Concurrent detail ran twice")
                    return "duplicate"
                }
            }
        }
        try await waitFor(3, in: group)
        first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled caller returned a detail") } catch is CancellationError {}
        XCTAssertEqual(group.waiterCount, 2)
        reply.resolve(.success("shared"))
        for other in others {
            let value = try await other.value
            XCTAssertEqual(value, "shared")
        }
        let next = try await group.load(site: "a", video: "x") { "after-login" }
        XCTAssertEqual(next, "after-login")
    }

    func testLastCancellationStopsWorkerAndFailuresAreNotCached() async throws {
        let group = JarDetailRequests()
        defer { group.invalidate() }
        let started = expectation(description: "worker started")
        let cancelled = expectation(description: "worker cancelled")
        let task = Task {
            try await group.load(site: "a", video: "x") {
                started.fulfill()
                do { try await Task.sleep(nanoseconds: 4_000_000_000) }
                catch { cancelled.fulfill(); throw error }
                return "late"
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        await fulfillment(of: [cancelled], timeout: 2)
        do {
            _ = try await group.load(site: "a", video: "x") { throw TVBoxError("offline") }
            XCTFail()
        } catch let error as TVBoxError { XCTAssertEqual(error.message, "offline") }
        let value = try await group.load(site: "a", video: "x") { "retry" }
        XCTAssertEqual(value, "retry")
        XCTAssertEqual(group.waiterCount, 0)
    }

    func testDifferentSitesAndEpisodesAreIndependentAndRestartCancelsOldGeneration() async throws {
        let group = JarDetailRequests()
        let old = Task {
            try await group.load(site: "a", video: "1") {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                return "stale"
            }
        }
        try await waitFor(1, in: group)
        let otherSite = try await group.load(site: "b", video: "1") { "site-b" }
        let otherVideo = try await group.load(site: "a", video: "2") { "video-2" }
        XCTAssertEqual(otherSite, "site-b")
        XCTAssertEqual(otherVideo, "video-2")
        group.invalidate()
        do { _ = try await old.value; XCTFail() } catch is CancellationError {}
        do {
            _ = try await group.load(site: "a", video: "1") { XCTFail("Restarted old worker"); return "stale" }
            XCTFail()
        } catch is CancellationError {}
        let fresh = try await JarDetailRequests().load(site: "a", video: "1") { "fresh" }
        XCTAssertEqual(fresh, "fresh")
    }
}
