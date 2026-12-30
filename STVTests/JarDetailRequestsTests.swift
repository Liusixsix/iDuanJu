import XCTest
@testable import STV

private func sampleDetail(_ title: String, media: String = "opaque") -> HGSeriesDetail {
    let ep = HGEpisode(ep: 1, vid: "x#2#0", duration: 0, title: "正片", media: media)
    let lines = media.isEmpty ? [] : [HGPlayLine(id: "2", name: "手选", episodes: [ep])]
    return HGSeriesDetail(seriesId: "x", title: title, author: nil, actors: [], onlineTime: 0,
                          totalEps: lines.count, episodes: lines.first?.episodes ?? [], lines: lines)
}

final class JarDetailRequestsTests: XCTestCase {
    private func waitFor(_ count: Int, in group: JarDetailRequests) async throws {
        for _ in 0..<200 where group.waiterCount != count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(group.waiterCount, count)
    }

    func testCancelledCallerLeavesOtherReadersAndLoginRefreshesNextOpen() async throws {
        var revision: UInt64 = 0
        let group = JarDetailRequests(revision: { revision })
        let reply = TVBoxOnce<String>()
        defer { reply.resolve(.failure(CancellationError())); group.invalidate() }
        let first = Task {
            try await group.load(site: "a", video: "x") {
                let text: String = try await withCheckedThrowingContinuation { c in reply.deliver { c.resume(with: $0) } }
                try Task.checkCancellation()
                return sampleDetail(text)
            }
        }
        try await waitFor(1, in: group)
        let others = (0..<2).map { _ in
            Task {
                try await group.load(site: "a", video: "x") {
                    XCTFail("Concurrent detail ran twice")
                    return sampleDetail("duplicate")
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
            XCTAssertEqual(value.title, "shared")
        }
        let hit = try await group.load(site: "a", video: "x") { XCTFail("Cached detail ran twice"); return sampleDetail("duplicate") }
        XCTAssertEqual(hit.lines.first?.id, "2")
        XCTAssertEqual(hit.episodes.first?.vid, "x#2#0")
        revision += 1
        let next = try await group.load(site: "a", video: "x") { sampleDetail("after-login") }
        XCTAssertEqual(next.title, "after-login")
    }

    func testLastCancellationStopsWorkerAndFailuresAreNotCached() async throws {
        let group = JarDetailRequests(revision: { 0 })
        defer { group.invalidate() }
        let started = expectation(description: "worker started")
        let cancelled = expectation(description: "worker cancelled")
        let task = Task {
            try await group.load(site: "a", video: "x") {
                started.fulfill()
                do { try await Task.sleep(nanoseconds: 4_000_000_000) }
                catch { cancelled.fulfill(); throw error }
                return sampleDetail("late")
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
        let value = try await group.load(site: "a", video: "x") { sampleDetail("retry") }
        XCTAssertEqual(value.title, "retry")
        XCTAssertEqual(group.waiterCount, 0)
    }

    func testDifferentSitesAndEpisodesAreIndependentAndRestartCancelsOldGeneration() async throws {
        let group = JarDetailRequests(revision: { 0 })
        let old = Task {
            try await group.load(site: "a", video: "1") {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                return sampleDetail("stale")
            }
        }
        try await waitFor(1, in: group)
        let otherSite = try await group.load(site: "b", video: "1") { sampleDetail("site-b") }
        let otherVideo = try await group.load(site: "a", video: "2") { sampleDetail("video-2") }
        XCTAssertEqual(otherSite.title, "site-b")
        XCTAssertEqual(otherVideo.title, "video-2")
        group.invalidate()
        do { _ = try await old.value; XCTFail() } catch is CancellationError {}
        do {
            _ = try await group.load(site: "b", video: "1") { XCTFail("Restarted old worker"); return sampleDetail("stale") }
            XCTFail()
        } catch is CancellationError {}
        let fresh = try await JarDetailRequests(revision: { 0 }).load(site: "b", video: "1") { sampleDetail("fresh") }
        XCTAssertEqual(fresh.title, "fresh")
    }

    func testScanDuringDetailDoesNotDiscardCurrentResultOrSeedNewSession() async throws {
        var revision: UInt64 = 0
        let group = JarDetailRequests(revision: { revision })
        let current = try await group.load(site: "a", video: "x") {
            revision += 1
            return sampleDetail("scan")
        }
        XCTAssertEqual(current.title, "scan")
        let next = try await group.load(site: "a", video: "x") { sampleDetail("signed-in") }
        XCTAssertEqual(next.title, "signed-in")
        let otherRepo = JarDetailRequests(revision: { revision })
        let other = try await otherRepo.load(site: "a", video: "x") { sampleDetail("isolated") }
        XCTAssertEqual(other.title, "isolated")
    }

    func testLoginDoesNotJoinPreviousInFlightRequestOrReplaceNewerResult() async throws {
        var revision: UInt64 = 0
        let group = JarDetailRequests(revision: { revision })
        let reply = TVBoxOnce<HGSeriesDetail>()
        defer { reply.resolve(.failure(CancellationError())); group.invalidate() }
        let pending = Task {
            try await group.load(site: "a", video: "x") {
                try await withCheckedThrowingContinuation { c in reply.deliver { c.resume(with: $0) } }
            }
        }
        try await waitFor(1, in: group)
        revision += 1
        let fresh = Task { try await group.load(site: "a", video: "x") { sampleDetail("signed-in") } }
        let updated = expectation(description: "New login can request a fresh detail immediately")
        let reader = Task {
            let value = try await fresh.value
            XCTAssertEqual(value.title, "signed-in")
            updated.fulfill()
        }
        await fulfillment(of: [updated], timeout: 2)
        reply.resolve(.success(sampleDetail("previous")))
        _ = try await pending.value
        try await reader.value
        let cached = try await group.load(site: "a", video: "x") { sampleDetail("unnecessary") }
        XCTAssertEqual(cached.title, "signed-in")
    }

    func testConcurrentEmptyResponseFailsOnceAndRetryCanSucceed() async throws {
        let group = JarDetailRequests(revision: { 0 })
        let reply = TVBoxOnce<HGSeriesDetail>()
        defer { reply.resolve(.failure(CancellationError())); group.invalidate() }
        let pending = Task {
            try await group.load(site: "a", video: "x") {
                try await withCheckedThrowingContinuation { c in reply.deliver { c.resume(with: $0) } }
            }
        }
        try await waitFor(1, in: group)
        let duplicate = Task {
            try await group.load(site: "a", video: "x") {
                XCTFail("Concurrent requests must share a failed fetch too")
                return sampleDetail("duplicate")
            }
        }
        try await waitFor(2, in: group)
        reply.resolve(.failure(TVBoxError("站点没有给出播放列表")))
        for reader in [pending, duplicate] {
            do { _ = try await reader.value; XCTFail() }
            catch let error as TVBoxError { XCTAssertEqual(error.message, "站点没有给出播放列表") }
        }
        let retry = try await group.load(site: "a", video: "x") { sampleDetail("recovered") }
        XCTAssertEqual(retry.title, "recovered")
    }

    func testEmptyAndOversizedResultsAllowImmediateRetry() async throws {
        let group = JarDetailRequests(revision: { 0 })
        let empty = try await group.load(site: "a", video: "x") { sampleDetail("empty", media: "") }
        XCTAssertTrue(empty.episodes.isEmpty)
        let large = try await group.load(site: "a", video: "x") {
            sampleDetail("large", media: String(repeating: "a", count: 1_048_576))
        }
        XCTAssertEqual(large.episodes.first?.media?.count, 1_048_576)
        let recovered = try await group.load(site: "a", video: "x") { sampleDetail("recovered") }
        XCTAssertEqual(recovered.title, "recovered")
    }

    func testExpiryDoesNotSlideAndOldestEntryIsEvicted() async throws {
        var now: TimeInterval = 0
        let group = JarDetailRequests(revision: { 0 }, now: { now })
        for index in 0...8 {
            _ = try await group.load(site: "a", video: String(index)) { sampleDetail(String(index)) }
        }
        let first = try await group.load(site: "a", video: "0") { sampleDetail("evicted") }
        XCTAssertEqual(first.title, "evicted")
        now = 44
        let last = try await group.load(site: "a", video: "8") { sampleDetail("too soon") }
        XCTAssertEqual(last.title, "8")
        now = 45
        let expired = try await group.load(site: "a", video: "8") { sampleDetail("expired") }
        XCTAssertEqual(expired.title, "expired")
    }
}

extension JarDetailRequestsTests {
    func testRecentDetailSurvivesOneOffSelectionsWithoutExtendingExpiry() async throws {
        var now: TimeInterval = 0
        let group = JarDetailRequests(revision: { 0 }, now: { now })
        for index in 0..<8 {
            _ = try await group.load(site: "a", video: String(index)) { sampleDetail(String(index)) }
        }
        now = 20
        _ = try await group.load(site: "a", video: "0") { XCTFail("Missed before eviction"); return sampleDetail("miss") }
        _ = try await group.load(site: "a", video: "8") { sampleDetail("8") }
        let hot = try await group.load(site: "a", video: "0") { XCTFail("Repeated an active detail"); return sampleDetail("miss") }
        XCTAssertEqual(hot.title, "0")
        let cold = try await group.load(site: "a", video: "1") { sampleDetail("reloaded") }
        XCTAssertEqual(cold.title, "reloaded")
        now = 45
        let expired = try await group.load(site: "a", video: "0") { sampleDetail("expired") }
        XCTAssertEqual(expired.title, "expired")
    }

    func testJarMediaPreservesOriginalEpisodeBytesForSimpleAndEscapedIDs() throws {
        let ids = ["opaque", "a+b%2F=1&raw=%2b", "第1集/🎬e\u{301}", "a\"b\\c", "A\tB\nC\rD\u{00}E\u{1f}F",
                   "https://example.invalid/夸克?name=旅程&sig=t%2Bs+&x=1&x=2", "{\"id\":\"01\"}"]
        let flags = ["夸父原1", "网盘\"A\"\\线路"]
        let line = ids.enumerated().map { "第\($0.offset + 1)集$\($0.element)" }.joined(separator: "#")
        let item = JSONObject().put("vod_name", "离线样例").put("vod_play_from", flags.joined(separator: "$$$"))
            .put("vod_play_url", [line, line].joined(separator: "$$$"))
        let site = TVBoxSite(key: "a", name: "站点", type: 3, api: "csp_Demo")
        let detail = try VodMapper.detail(JSONObject().put("list", [item]), "site", "film", site) { $0 }
        XCTAssertEqual(detail.lines.count, flags.count)
        for list in detail.lines {
            let index = try XCTUnwrap(Int(list.id))
            XCTAssertEqual(list.name, flags[index])
            XCTAssertEqual(list.episodes.count, ids.count)
            for (i, pair) in zip(list.episodes, ids).enumerated() {
                let expected = JSONObject().put("f", list.name).put("id", pair.1).toString()
                let actual = try XCTUnwrap(pair.0.media)
                XCTAssertEqual(Array(actual.utf8), Array(expected.utf8))
                XCTAssertEqual(pair.0.vid, "film#\(index)#\(i)")
            }
        }
    }
}
