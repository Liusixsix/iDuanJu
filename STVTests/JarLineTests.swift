import XCTest
@testable import STV

final class JarLineTests: XCTestCase {
    private func detail(_ names: [String], _ urls: [String], jar: Bool = true,
                        scores: JarLineStats.Scores = [:]) throws -> HGSeriesDetail {
        let item = JSONObject().put("vod_name", "离线样例").put("vod_play_from", names.joined(separator: "$$$"))
            .put("vod_play_url", urls.joined(separator: "$$$"))
        let site = TVBoxSite(key: "a", name: "站点", type: jar ? 3 : 1, api: jar ? "csp_Demo" : "https://cms.example/")
        return try VodMapper.detail(JSONObject().put("list", [item]), "site", "film#1", site, scores: scores) { $0 }
    }

    func testResolutionScoresUseRecentStableRoutesAndPreserveIDs() throws {
        let stats = JarLineStats()
        let labels = ["直连1", "直连2", "直连3", "夸克"]
        let media = ["01$x#02$y", "01$a#02$b", "01$c#02$d", "01$e#02$f"]
        func record(_ index: Int, _ duration: TimeInterval?) {
            stats.record(site: "s", parser: "p", revision: 1, index: index, flag: labels[index], duration: duration, now: 1)
        }
        func scores() -> JarLineStats.Scores { stats.scores(site: "s", parser: "p", revision: 1, now: 2) }
        for _ in 0..<2 { record(2, 0.4) }
        XCTAssertEqual(try detail(labels, media, scores: scores()).lines.map(\.name), labels)
        record(2, 0.4)
        for _ in 0..<3 { record(1, 2); record(3, 0.01) }
        let mapped = try detail(labels, media, scores: scores())
        XCTAssertEqual(mapped.lines.map(\.id), ["2", "1", "0", "3"])
        XCTAssertEqual(mapped.episodes.last?.vid, "film#1#2#1")
        XCTAssertEqual(mapped.lines[2].episodes.first?.vid, "film#1#0#0")
        XCTAssertEqual(try detail(labels, media, jar: false, scores: scores()).lines.map(\.name), labels)
        var reversed = media
        reversed[2] = "02$c#01$d"
        XCTAssertEqual(try detail(labels, reversed, scores: scores()).lines.first?.id, "1")
        record(2, nil)
        XCTAssertEqual(try detail(labels, media, scores: scores()).lines.first?.id, "1")
        XCTAssertTrue(stats.scores(site: "b", parser: "p", revision: 1, now: 2).isEmpty)
        XCTAssertTrue(stats.scores(site: "s", parser: "q", revision: 1, now: 2).isEmpty)
        XCTAssertTrue(stats.scores(site: "s", parser: "p", revision: 2, now: 2).isEmpty)
        XCTAssertTrue(stats.scores(site: "s", parser: "p", revision: 1, now: 1801).isEmpty)
        for _ in 0..<128 { record(0, nil) }
        XCTAssertEqual(scores().count, 1)
        XCTAssertEqual(scores().values.first?.attempts, 12)
        XCTAssertEqual(try detail(labels, media, scores: scores()).lines.map(\.id), ["1", "2", "0", "3"])
    }

    func testDirectFirstKeepsLineAndEpisodeIDsAndStableTies() throws {
        let names = ["夸父1", "线路A", "优汐-4K", "直连", "网盘扫码", "线路B", "高清"]
        let urls = ["x", "a", "y", "d", "login", "b", "高清$https://cdn.example/movie.M3U8?x=a$b"]
        let result = try detail(names, urls)
        XCTAssertEqual(result.lines.map(\.id), ["6", "3", "1", "5", "0", "2", "4"])
        XCTAssertEqual(result.episodes.first?.vid, "film#1#6#0")
        XCTAssertEqual(result.lines.last?.episodes.first?.vid, "film#1#4#0")
        XCTAssertEqual(result.lines.last?.name, "网盘扫码")
        XCTAssertEqual(try detail(names, urls, jar: false).lines.map(\.name), names)
    }

    func testProviderLabelsAreNotSubstringsOfUnrelatedNames() throws {
        let names = ["优汐", "优汐剧场", "夸父追日", "教育频道", "UCinema", "115", "线路2", "Quark-2", "阿里云盘"]
        let result = try detail(names, names.map { _ in "opaque" })
        XCTAssertEqual(result.lines.map(\.id), ["1", "2", "3", "4", "5", "6", "7", "0", "8"])
    }

    func testNumberedDriveAliasesRemainAvailableAfterRegularRoutes() throws {
        let names = ["优汐智1", "优汐无限1", "夸父原2", "夸父智2", "线路A"]
        let result = try detail(names, names.map { _ in "opaque" })
        XCTAssertEqual(result.lines.map(\.id), ["4", "3", "2", "0", "1"])
    }

    func testOtherDrivesPreferSmartWithoutMovingTheirSlotsOrChangingHistoryIDs() throws {
        let labels = ["优汐原1", "115网盘原", "百度原1", "优汐智2", "阿里云盘原", "115网盘智", "百度转码", "阿里云盘智能"]
        let urls = Array(repeating: "第一集$opaque", count: labels.count)
        let result = try detail(labels, urls)
        XCTAssertEqual(result.lines.map(\.id), ["3", "5", "6", "0", "7", "1", "2", "4"])
        XCTAssertEqual(result.episodes.first?.vid, "film#1#3#0")
        XCTAssertEqual(try detail(labels, urls, jar: false).lines.map(\.name), labels)
        var mismatch = Array(repeating: "上集$a#下集$b", count: labels.count)
        for i in [3, 5, 6, 7] { mismatch[i] = "下集$b#上集$a" }
        XCTAssertEqual(try detail(labels, mismatch).lines.first?.id, "0")
    }

    func testQuarkPrecedesOtherCloudsWithoutDroppingManualChoices() throws {
        let labels = ["嘟嘟无限3", "夸父原1", "夸父智1", "夸父原2", "优汐智1", "夸克网盘", "Quark-2"]
        let values = labels.indices.map { "第一集$id\($0)" }
        let d = try detail(labels, values)
        XCTAssertEqual(d.lines.map(\.id), ["2", "1", "3", "5", "6", "0", "4"])
        XCTAssertEqual(d.episodes.first?.vid, "film#1#2#0")
        let manual = try XCTUnwrap(d.lines.first { $0.id == "0" })
        XCTAssertEqual(manual.episodes.first?.vid, "film#1#0#0")
        XCTAssertEqual(try detail(labels, values, jar: false).lines.map(\.name), labels)
        XCTAssertEqual(try detail(labels, Array(values.dropLast()) + ["第一集$https://cdn.example/ok.m3u8"]).lines.first?.id, "6")
    }

    @MainActor func testReversedAndMissingEpisodesUseExistingPlayerFailoverWithoutLoops() throws {
        let d = try detail(["夸克", "直连1", "直连2", "常规"],
                           ["第1集$a#第2集$b", "01$c", "EP02$d#EP01$e", "01$f#02$g"])
        XCTAssertEqual(d.lines.map(\.id), ["3", "1", "2", "0"])
        XCTAssertEqual(d.episodes.map(\.vid), ["film#1#3#0", "film#1#3#1"])
        let series = HGSeries(source: d.source, seriesId: UUID().uuidString, title: "离线样例", cover: "")
        let player = PlaybackCoordinator(series: series, resolve: { _ in throw CancellationError() })
        defer { player.teardown() }
        player.detail = d
        player.current = 1
        // Only use the player's existing matching and attempts bookkeeping. No real engine is started.
        XCTAssertEqual(player.nextLine(1), 2)
        player.attempts[1, default: .init()].lines.insert(0)
        player.selectLine(2, automatic: true)
        XCTAssertEqual(player.current, 0)
        XCTAssertEqual(player.episodes.first?.vid, "film#1#2#0")
        XCTAssertEqual(player.nextLine(0), 3)
        player.attempts[0, default: .init()].lines.insert(2)
        player.selectLine(3, automatic: true)
        XCTAssertEqual(player.current, 1)
        XCTAssertNil(player.nextLine(1))
    }

    private final class Offline: Sniffer, ScriptHosting {
        let tag: AnyObject = NSObject()
        func call(_ name: String, _ argsJson: String) -> String { XCTFail("Unexpected script"); return "" }
        func endCall() {}
        func sniff(_ r: SniffRequest) async throws -> SniffResult { throw TVBoxError("Unexpected web request") }
    }

    /// The archive is inert and every JavaHost response comes from the injected closure.
    private func withEngine(_ body: (TVBoxEngine, RepoRuntime, String) async throws -> Void) async throws {
        let id = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jar-lines-" + id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try JarFixture.jar().write(to: dir.appendingPathComponent("fixture.jar"))
        let site = TVBoxSite(key: "a", name: "站点", type: 3, api: "csp_Demo", headers: ["Host": "remote.example"])
        let config = TVBoxConfig(spider: "clan://localhost/fixture.jar", sites: [site])
        let repo = RepoRuntime(id, "离线", config, trusted: true, allowPrivate: false, local: true)
        let net = TVBoxNet(dir, protocolClasses: [TVBoxStub.self])
        let host = LocalJarHost(directory: dir.appendingPathComponent("jar")) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let params = try XCTUnwrap(input["params"] as? [String: Any])
            if params["_warm"] != nil { return #"{"result":{}}"# }
            if let film = params["ids"] as? String, film.hasPrefix("ranking") {
                return #"{"result":{"list":[{"vod_name":"样例","vod_play_from":"直连1$$$直连2","vod_play_url":"1$https://cdn.example/a.mp4$$$1$https://cdn.example/b.mp4"}]}}"#
            }
            if params["ids"] != nil {
                return #"{"result":{"list":[{"vod_name":"样例","vod_play_from":"网盘$$$直连","vod_play_url":"1$cloud$$$1$direct"}]}}"#
            }
            let play = try XCTUnwrap(params["play"] as? String)
            if play.hasPrefix("notice-") {
                let notices: [String: Any] = ["msg": "请先登录", "message": "请扫码", "errorCode": "AUTH",
                                              "error": "源异常", "code": 403, "status": 500, "success": false]
                let field = String(play.dropFirst("notice-".count))
                let value = try XCTUnwrap(notices[field])
                let url = params["flag"] as? String == "直连1" ? "" : "https://cdn.example/notice.mp4"
                return RT.json(["result": ["parse": 0, "url": url, field: value]])
            }
            if play == "cloud" || play == "direct" {
                XCTAssertEqual(params["flag"] as? String, play == "cloud" ? "网盘" : "直连")
                XCTAssertEqual(params["detailID"] as? String, "film#1")
                return RT.json(["result": ["parse": 0, "url": "https://cdn.example/\(play).mp4", "header": ["Origin": "https://remote.example"]]])
            }
            return RT.json(["result": ["url": play, "header": ["origin": "https://remote.example"]]])
        }
        let offline = Offline()
        let engine = TVBoxEngine(net, platform: {
            TVBoxPlatform(js: nil, python: nil, jar: host, sniffer: offline, jsAsset: { _ in nil }, makeHost: { _, _, _ in offline })
        }, cache: TVBoxCache(dir.appendingPathComponent("cache")), scripts: dir.appendingPathComponent("scripts"),
           epgDir: dir.appendingPathComponent("epg"), startProxy: { _ in 9982 })
        defer {
            engine.shutdown()
            net.close()
            LocalJarAuthorization.setAllowed(false, for: id, config: config)
        }
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        engine.setRepos([repo], active: id)
        try await body(engine, repo, TVBoxConfig.siteUid(id, site.key))
    }

    func testLoginAndErrorNoticesNeverPromoteOrPenalizeLines() async throws {
        try await withEngine { engine, _, uid in
            for field in ["msg", "message", "errorCode", "error", "code", "status", "success"] {
                func episode(_ index: Int) -> HGEpisode {
                    let media = RT.json(["f": "直连\(index + 1)", "id": "notice-" + field])
                    return HGEpisode(ep: 1, vid: "rankingA#\(index)#0", duration: 0, title: "", media: media)
                }
                // A message with no URL remains an error. A placeholder URL still resolves.
                do {
                    _ = try await engine.resolve(uid, episode(0))
                    XCTFail("Empty address must still fail")
                } catch { XCTAssertFalse(error is CancellationError) }
                let placeholder = try await engine.resolve(uid, episode(1))
                XCTAssertEqual(placeholder.url, "https://cdn.example/notice.mp4")
            }
            let before = try await engine.detail(uid, "rankingA")
            XCTAssertEqual(before.lines.first?.id, "0")
            let second = try XCTUnwrap(before.lines.last?.episodes.first)
            for _ in 0..<2 { _ = try await engine.resolve(uid, second) }
            let afterTwo = try await engine.detail(uid, "rankingB")
            XCTAssertEqual(afterTwo.lines.first?.id, "0")
            _ = try await engine.resolve(uid, second)
            let afterThree = try await engine.detail(uid, "rankingC")
            XCTAssertEqual(afterThree.lines.first?.id, "1")
        }
    }

    func testResolutionLearnsOncePerCallAndRevisionResetsDefault() async throws {
        try await withEngine { engine, repo, uid in
            let before = try await engine.detail(uid, "rankingA")
            XCTAssertEqual(before.lines.first?.id, "0")
            let manual = try XCTUnwrap(before.lines.last?.episodes.first)
            for _ in 0..<3 { _ = try await engine.resolve(uid, manual) }
            let next = try await engine.detail(uid, "rankingB")
            XCTAssertEqual(next.lines.first?.id, "1")
            let history = HGEpisode(ep: 1, vid: "rankingB#0#0", duration: 0, title: "")
            let resolved = try await engine.resolve(uid, history)
            XCTAssertEqual(resolved.url, "https://cdn.example/a.mp4")
            JarQuarkSession.invalidate(repo.id)
            let after = try await engine.detail(uid, "rankingB")
            XCTAssertEqual(after.lines.first?.id, "0")
        }
    }

    func testRestoredAndManualChoiceUseOriginalLineAndRequireGrant() async throws {
        try await withEngine { engine, repo, uid in
            let d = try await engine.detail(uid, "film#1")
            let manual = try XCTUnwrap(d.lines.first { $0.id == "0" }?.episodes.first)
            let chosen = try await engine.resolve(uid, manual)
            XCTAssertEqual(chosen.url, "https://cdn.example/cloud.mp4")
            XCTAssertEqual(chosen.streams.first?.headers["Origin"], "https://remote.example")
            XCTAssertEqual(chosen.streams.first?.headers["Host"], "remote.example")
            for (line, name) in [(0, "cloud"), (1, "direct")] {
                let history = HGEpisode(ep: 1, vid: "film#1#\(line)#0", duration: 0, title: "")
                let resolved = try await engine.resolve(uid, history)
                XCTAssertEqual(resolved.url, "https://cdn.example/\(name).mp4")
            }
            LocalJarAuthorization.setAllowed(false, for: repo.id, config: repo.config)
            do {
                _ = try await engine.resolve(uid, try XCTUnwrap(d.episodes.first))
                XCTFail("A cached episode must not start a revoked JAR")
            } catch { XCTAssertTrue(error.localizedDescription.contains("JAR")) }
        }
    }

    func testImplicitLocalProxyKeepsQueryAndSeparatesRemoteHeaders() async throws {
        try await withEngine { engine, _, uid in
            for prefix in ["?", "proxy?", "/proxy?", "proxy://?", "proxy://", "http://localhost:9978/proxy?"] {
                let raw = prefix + "do=csp&siteKey=plugin&token=a%2Bb%26c%3Dd|User-Agent=test&Origin=https%3A%2F%2Fremote.example"
                let media = RT.json(["f": "本机", "id": raw])
                let ep = HGEpisode(ep: 1, vid: "film#1#0#0", duration: 0, title: "", media: media)
                let resolved = try await engine.resolve(uid, ep)
                let stream = try XCTUnwrap(resolved.streams.first)
                XCTAssertTrue(stream.url.hasPrefix("http://127.0.0.1:9982/proxy?"))
                XCTAssertEqual(stream.headers, ["User-Agent": "test"])
                let query = RT.query(stream.url.substringAfter("?"))
                XCTAssertEqual(query["siteKey"], uid)
                XCTAssertEqual(query["jarLocal"], "1")
                let request = try JarProxy.request(query)
                XCTAssertEqual(RT.query(try XCTUnwrap(request["proxy"])), ["do": "csp", "siteKey": "plugin", "token": "a+b&c=d"])
            }
            for raw in ["?do=file&path=x", "proxy://?do=js", "/proxy?jarLocal=1&siteKey=other&do=csp", "http://localhost:1234/proxy?do=csp"] {
                XCTAssertThrowsError(try JarProxy.playback(raw, port: 9982, siteKey: uid))
            }
        }
    }
}
