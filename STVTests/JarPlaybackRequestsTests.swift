import XCTest
@testable import STV

private func playKey(_ site: String = "a", revision: UInt64 = 0, parser: String = "",
                     vid: String = "movie#1#0", flag: String = "线路", id: String = "media") -> JarPlaybackRequests.Key {
    .init(site: site, revision: revision, parser: parser, vid: vid, flag: flag, id: id)
}

private func playbackResult(_ label: String) -> HGResolvedVideo {
    HGResolvedVideo(vid: "movie#1#0", url: "https://example.invalid/\(label)", key: nil,
                    duration: nil, expiresAt: nil, err: nil, streams: [])
}

final class JarPlaybackRequestsTests: XCTestCase {
    private func waitFor(_ count: Int, in group: JarPlaybackRequests) async throws {
        for _ in 0..<200 where group.waiterCount != count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(group.waiterCount, count)
    }

    private func hold(_ group: JarPlaybackRequests, _ reply: TVBoxOnce<HGResolvedVideo>,
                      key: JarPlaybackRequests.Key = playKey()) -> Task<HGResolvedVideo, Error> {
        Task {
            try await group.load(key) {
                try await withCheckedThrowingContinuation { c in reply.deliver { c.resume(with: $0) } }
            }
        }
    }

    func testOnlyExactInputsCanJoin() {
        let cases = [playKey(), playKey("b"), playKey(revision: 1), playKey(parser: "alternate"),
                     playKey(vid: "movie#1#1"), playKey(vid: "movie#0#0"), playKey(flag: "线路2"),
                     playKey(id: "other"), playKey(id: "\u{00e9}"), playKey(id: "e\u{301}")]
        XCTAssertEqual(Set(cases).count, cases.count)
    }

    func testConcurrentReadersShareOneCallButNextTapResolvesAgain() async throws {
        let group = JarPlaybackRequests()
        let reply = TVBoxOnce<HGResolvedVideo>()
        defer { reply.resolve(.failure(CancellationError())); group.invalidate() }
        let first = hold(group, reply)
        try await waitFor(1, in: group)
        let other = Task {
            try await group.load(playKey()) {
                XCTFail("Repeated the active playback call")
                return playbackResult("duplicate")
            }
        }
        try await waitFor(2, in: group)
        first.cancel()
        do { _ = try await first.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(group.waiterCount, 1)
        reply.resolve(.success(playbackResult("first")))
        let shared = try await other.value
        XCTAssertEqual(shared, playbackResult("first"))
        let fresh = try await group.load(playKey()) { playbackResult("second") }
        XCTAssertEqual(fresh, playbackResult("second"))
        XCTAssertEqual(group.waiterCount, 0)
    }

    func testLoginChangeAndOtherRepositoryCannotSubscribeToOldRequest() async throws {
        let firstRepo = JarPlaybackRequests(), otherRepo = JarPlaybackRequests()
        let reply = TVBoxOnce<HGResolvedVideo>()
        defer { reply.resolve(.failure(CancellationError())); firstRepo.invalidate(); otherRepo.invalidate() }
        let current = hold(firstRepo, reply)
        try await waitFor(1, in: firstRepo)
        let next = Task { try await firstRepo.load(playKey(revision: 1)) { playbackResult("new-login") } }
        let other = Task { try await otherRepo.load(playKey()) { playbackResult("other-repo") } }
        let ready = expectation(description: "Different sessions do not wait on the previous login")
        let check = Task {
            let a = try await next.value, b = try await other.value
            XCTAssertEqual(a, playbackResult("new-login"))
            XCTAssertEqual(b, playbackResult("other-repo"))
            ready.fulfill()
        }
        await fulfillment(of: [ready], timeout: 2)
        reply.resolve(.success(playbackResult("scan")))
        let original = try await current.value
        XCTAssertEqual(original, playbackResult("scan"))
        try await check.value
    }

    func testLateNativeResponseCannotCompleteTheReplacementRequest() async throws {
        let group = JarPlaybackRequests()
        let old = TVBoxOnce<HGResolvedVideo>(), fresh = TVBoxOnce<HGResolvedVideo>()
        defer { old.resolve(.failure(CancellationError())); fresh.resolve(.failure(CancellationError())); group.invalidate() }
        let started = expectation(description: "Native operation started")
        let cancelled = expectation(description: "Last reader cancelled worker")
        let task = Task {
            try await group.load(playKey()) {
                try await withTaskCancellationHandler {
                    started.fulfill()
                    return try await withCheckedThrowingContinuation { c in old.deliver { c.resume(with: $0) } }
                } onCancel: { cancelled.fulfill() }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        await fulfillment(of: [cancelled], timeout: 2)
        let next = hold(group, fresh)
        try await waitFor(1, in: group)
        old.resolve(.success(playbackResult("stale")))
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(group.waiterCount, 1)
        fresh.resolve(.success(playbackResult("retry")))
        let value = try await next.value
        XCTAssertEqual(value, playbackResult("retry"))
    }

    func testRestartCancelsAllReadersAndPreventsReentry() async throws {
        let group = JarPlaybackRequests()
        let reply = TVBoxOnce<HGResolvedVideo>()
        defer { reply.resolve(.failure(CancellationError())) }
        let first = hold(group, reply), second = hold(group, reply)
        try await waitFor(2, in: group)
        group.invalidate()
        reply.resolve(.success(playbackResult("stale")))
        for task in [first, second] {
            do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        }
        do {
            _ = try await group.load(playKey()) { XCTFail("Restarted stale worker"); return playbackResult("stale") }
            XCTFail()
        } catch is CancellationError {}
        XCTAssertEqual(group.waiterCount, 0)
    }

    func testPrecancelledCallerAndFailureNeverReplayOrBlockRetry() async throws {
        let group = JarPlaybackRequests()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await group.load(playKey()) { XCTFail("Already cancelled"); return playbackResult("invalid") }
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        var calls = 0
        do {
            _ = try await group.load(playKey()) { calls += 1; throw TVBoxError("offline") }
            XCTFail()
        } catch let error as TVBoxError { XCTAssertEqual(error.message, "offline") }
        XCTAssertEqual(calls, 1)
        let fresh = try await group.load(playKey()) { playbackResult("recovered") }
        XCTAssertEqual(fresh, playbackResult("recovered"))
    }
}
