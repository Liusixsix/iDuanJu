import XCTest
@testable import STV

final class RestoredSourceTests: XCTestCase {
    private let source = DramaSource.cms("fixture")
    private func detail(_ urls: String, names: String = "A$$$B") throws -> HGSeriesDetail {
        let response = ["list": [["vod_play_from": names, "vod_play_url": urls]]]
        let item = HGSeries(source: source, seriesId: "1", title: "示例", cover: "")
        return try MacCMSProvider.parseDetail(response, series: item, source: source)
    }

    @MainActor func testMissingPluginCleanupAndRestoreKeepDisabledCMSAndTVBox() async throws {
        let library = LibraryStore.shared, gate = SourceGate.shared
        let defaults = UserDefaults.standard
        let oldCMS = gate.enableCMS, oldTVBox = gate.showTVBoxTab
        let keys = ["stv.progress", "stv.progressMeta", "stv.favorites", "stv.favoritesMeta", "stv.cms.sites"]
        library.flush()
        let saved = keys.map { defaults.data(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) }
            library.reloadFromDefaults()
            CMSStore.shared.reloadFromDefaults()
            gate.setEnableCMS(oldCMS)
            gate.setShowTVBoxTab(oldTVBox)
        }
        for key in keys { defaults.removeObject(forKey: key) }
        library.reloadFromDefaults()
        let site = CMSSite(key: "mixed-cms", name: "离线", api: "https://cms.example.invalid/api")
        defaults.set(try JSONEncoder().encode([site]), forKey: "stv.cms.sites")
        CMSStore.shared.reloadFromDefaults()
        gate.setEnableCMS(false)
        gate.setShowTVBoxTab(false)
        let plugin = HGSeries(source: .plugin("missing.fixture"), seriesId: "42", title: "旧插件", cover: "")
        let keep = [
            HGSeries(source: .cms(site.key), seriesId: "42", title: "采集", cover: ""),
            HGSeries(source: .tvbox("mixed-vod"), seriesId: "42", title: "点播", cover: ""),
            HGSeries(source: .tvboxLive("mixed-live"), seriesId: "mixed-live", title: "直播", cover: "")
        ]
        let records = [plugin] + keep
        for item in records { library.record(item, index: 0, ep: 1, seconds: 5, duration: 60) }
        _ = library.mergeCloudFavorites(records.map { ($0, 1234) })
        library.flush()
        let stale = try await AppBackup.createBackupData()
        let missing = try XCTUnwrap(library.missingPluginRecords.first)
        XCTAssertEqual(missing.favorites, [plugin.id])
        XCTAssertEqual(missing.history, [plugin.id])
        XCTAssertTrue(library.clearMissingPluginRecords(missing))
        let summary = try await AppBackup.restore(from: stale)
        XCTAssertEqual(summary.cmsSites, 1)
        XCTAssertEqual(summary.favorites, 0)
        XCTAssertEqual(summary.history, 0)
        XCTAssertEqual(Set(library.allFavorites.map(\.id)), Set(keep.map(\.id)))
        XCTAssertEqual(Set(library.progress.keys), Set(keep.map(\.id)))
        let current = try await AppBackup.createBackupData()
        let archive = try AppBackup.decodeArchive(current)
        let ids = Set(keep.map { LibraryStore.portableSid(for: $0) })
        XCTAssertEqual(Set(archive.portable?.favorites?.map(\.sid) ?? []), ids)
        XCTAssertEqual(Set(archive.portable?.progress?.map(\.sid) ?? []), ids)
    }

    func testSparseReversedAndMixedLabels() throws {
        let d = try detail("第1集$https://a.example/1.mp4#第2集$https://a.example/2.mp4#第3集$https://a.example/3.mp4$$$EP03$https://b.example/3.mp4#01$https://b.example/1.mp4")
        XCTAssertEqual(d.episodes.map(\.title), ["第1集", "第2集", "第3集"])
        XCTAssertEqual(MacCMSProvider.streams(for: d.episodes[1]).map(\.url), ["https://a.example/2.mp4"])
        XCTAssertEqual(MacCMSProvider.streams(for: d.episodes[2]).map(\.url), ["https://a.example/3.mp4", "https://b.example/3.mp4"])
        let other = [d.episodes[2], d.episodes[0]]
        XCTAssertNil(SourceEpisode.match(d.episodes, 1, in: other))
        XCTAssertEqual(SourceEpisode.match(d.episodes, 2, in: other), 0)
        XCTAssertEqual(SourceEpisode.match(d.episodes, 0, in: Array(d.episodes.reversed())), 2)
    }

    @MainActor func testTVBoxPlayerSkipsMissingEpisodesAndMapsAReversedLine() throws {
        let series = HGSeries(source: .tvbox("fixture"), seriesId: UUID().uuidString, title: "示例", cover: "")
        func line(_ id: String, _ nums: [Int]) -> HGPlayLine {
            HGPlayLine(id: id, name: id, episodes: nums.enumerated().map { index, n in
                HGEpisode(ep: index + 1, vid: "\(id)-\(n)", duration: 60, title: id == "a" ? "第\(n)集" : "EP\(n)")
            })
        }
        let lines = [line("a", [1, 2, 3]), line("b", [1, 2]), line("c", [3, 2, 1])]
        let co = PlaybackCoordinator(series: series, resolve: { _ in throw CancellationError() })
        defer { co.teardown() }
        co.detail = HGSeriesDetail(source: series.source, seriesId: series.seriesId, title: series.title,
                                   author: nil, actors: [], onlineTime: 0, totalEps: 3, episodes: lines[0].episodes, lines: lines)
        co.current = 2
        XCTAssertEqual(co.nextLine(2), 2)
        co.selectLine(1)
        XCTAssertEqual(co.lineIndex, 0)
        XCTAssertEqual(co.current, 2)
        co.selectLine(2, automatic: true)
        XCTAssertEqual(co.lineIndex, 2)
        XCTAssertEqual(co.current, 0)
        XCTAssertEqual(co.episodes[0].vid, "c-3")
    }

    func testMixedStreamsAndRefreshClock() async throws {
        let d = try detail("第1集$https://a.example/1.M3U8?token=a$b#第3集$https://a.example/3.MKV$$$01$https://b.example/v/1#EP02$https://b.example/v/2")
        XCTAssertEqual(d.episodes.count, 3)
        XCTAssertEqual(d.episodes[1].title, "EP02")
        let site = CMSSite(key: "fixture", name: "示例", api: "https://api.example/test")
        let item = HGSeries(source: site.source, seriesId: "1", title: "示例", cover: "")
        let r = try await MacCMSProvider(source: site.source, site: site).resolve(item, d.episodes[0])
        XCTAssertEqual(r.streams.map(\.url), ["https://a.example/1.M3U8?token=a$b", "https://b.example/v/1"])
        XCTAssertEqual(r.streams.first?.kind, .hls)
        XCTAssertEqual(MacCMSProvider.streams(for: d.episodes[2]).first?.format, "video/x-matroska")
        XCTAssertFalse(MacCMSProvider.stale(d.episodes[0]))
        XCTAssertTrue(MacCMSProvider.stale(d.episodes[0], now: Date().addingTimeInterval(310)))
    }

    func testCMSNetworkOptionsAndLineFiltering() throws {
        XCTAssertThrowsError(try CMSStore.normalize("http://localhost/source", allowHTTP: true, allowLAN: true))
        XCTAssertThrowsError(try CMSStore.normalize("http://127.0.0.1/source", allowHTTP: true, allowLAN: true))
        XCTAssertThrowsError(try CMSStore.normalize("https://192.168.1.9/api"))
        XCTAssertEqual(try CMSStore.normalize("http://192.168.1.9/api?ac=list&tag=abc", allowHTTP: true, allowLAN: true), "http://192.168.1.9/api?tag=abc")
        XCTAssertEqual(try CMSStore.normalize("http://192.0.2.1/api"), "https://192.0.2.1/api")
        XCTAssertThrowsError(try CMSConnection(agent: "A\nB").validate())
        XCTAssertThrowsError(try CMSConnection(referer: "https://user:pass@a.example").validate())
        XCTAssertThrowsError(try detail("1$token#2$https://192.168.0.1/2.mp4#3$https://example.com/a.html"))
        let d = try detail("1$https://192.0.2.3/1.mp4#2$opaqueID")
        XCTAssertEqual(d.episodes.count, 1)
        let stream = try XCTUnwrap(MacCMSProvider.streams(for: d.episodes[0]).first)
        XCTAssertEqual(stream.lan, false)
    }

    func testXMLAndHeaderSelection() async throws {
        let api = "https://cms-fixture.example/xml"
        let prev = PluginFixtures.responder
        defer { PluginFixtures.responder = prev; CMSConnection.remove(api) }
        let options = CMSConnection(seconds: 20, agent: "Fixture/1", referer: "https://fixture.example/")
        options.save(api)
        XCTAssertFalse(AppBackup.shouldBackupDefaultsKey(CMSConnection.key(api)))
        XCTAssertEqual(CMSConnection.read(api), options)
        XCTAssertEqual(CMSConnection.read(api + "/other"), CMSConnection())
        let xml = "<?xml version=\"1.0\" encoding=\"gbk\"?><rss><list><video><id>7</id><name>示例</name></video></list><class><ty id=\"5\">电影</ty></class></rss>"
        PluginFixtures.responder = { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "Fixture/1")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Referer"), "https://fixture.example/")
            let q = TVBoxStub.query(req)
            XCTAssertEqual(q["ac"], q["wd"] == nil ? "list" : "videolist")
            return .init(body: xml.data(using: TextDecode.gb18030)!)
        }
        let categories = try await MacCMSProvider.fetchCategories(api: api)
        XCTAssertEqual(categories.map(\.name), ["电影"])
        let site = CMSSite(key: "fixture", name: "示例", api: api)
        let page = try await MacCMSProvider(source: source, site: site).search("电影", page: 1)
        XCTAssertEqual(page.items.first?.title, "示例")
    }

    func testExpiredAddressRefreshMatchesTheLabelAndPreservesMediaHeaders() async throws {
        var ep = try detail("第1集$https://old.example/1.mp4").episodes[0]
        ep.media = #"[{"n":"A","u":"https://old.example/1.mp4","at":"1"}]"#
        let api = "https://refresh.example/api"
        let prev = PluginFixtures.responder
        defer { PluginFixtures.responder = prev; CMSConnection.remove(api) }
        let site = CMSSite(key: "fixture", name: "示例", api: api)
        let provider = MacCMSProvider(source: source, site: site)
        let item = HGSeries(source: source, seriesId: "1", title: "示例", cover: "")
        PluginFixtures.responder = { req in
            XCTAssertEqual(TVBoxStub.query(req)["ids"], "1")
            let json = #"{"list":[{"vod_play_url":"02$https://new.example/2.mp4#EP01$https://new.example/1.mp4|Referer=https%3A%2F%2Fref.example%2F&User-Agent=Movie&Cookie=ignored"}]}"#
            return .init(body: Data(json.utf8))
        }
        let result = try await provider.resolve(item, ep)
        let stream = try XCTUnwrap(result.streams.first)
        XCTAssertEqual(stream.url, "https://new.example/1.mp4")
        XCTAssertEqual(stream.headers["Referer"], "https://ref.example/")
        XCTAssertEqual(stream.headers["User-Agent"], "Movie")
        XCTAssertNil(stream.headers["Cookie"])
    }

    func testValidCodesAndMalformedBodies() throws {
        XCTAssertEqual(try CmsSpider.decode(#"{"code":200,"list":[]}"#).string("code"), "200")
        XCTAssertThrowsError(try CmsSpider.decode(#"{"code":403,"msg":"拒绝","list":[]}"#))
        XCTAssertThrowsError(try CmsSpider.decode("<html>错误页面</html>"))
        XCTAssertThrowsError(try CmsSpider.decode("<!DOCTYPE rss><rss><list/></rss>"))
    }

    func testScriptQueryFilesAndAmbiguity() {
        XCTAssertEqual(SiteKind.of(type: 3, api: "https://e.example/api?file=v%2Ejs&v=2"), .js)
        XCTAssertEqual(SiteKind.of(type: 3, api: "https://e.example/api?file=v.PY&v=2"), .py)
        XCTAssertEqual(SiteKind.of(type: 3, api: "https://e.example/api?file=v.PY&file=b.js"), .unsupported)
        XCTAssertEqual(SiteKind.of(type: 3, api: "https://e.example/api?file.js"), .js)
        XCTAssertEqual(SiteKind.of(type: 3, api: "csp_Name"), .jar)
        XCTAssertEqual(SiteKind.of(type: 4, api: "https://e.example/api?file=x.py"), .remote)
    }

    @MainActor func testSearchSkipsEmptyBatchesAndResumesOriginalPages() async throws {
        let plugins = (1...9).map { DramaSource.plugin(String($0)) }
        let sites = (1...7).map { DramaSource.cms(String($0)) }
        XCTAssertNil(RestoredSourceSearch.Batches(plugins, limit: 8))
        let batches = try XCTUnwrap(RestoredSourceSearch.Batches(plugins + sites, limit: 8))
        var calls: [Int] = []
        func load(_ sources: [DramaSource], _ page: Int) async -> HGPage {
            calls.append(sources.count)
            XCTAssertFalse(sources.contains(plugins[8]))
            if sources.count == 6 { return HGPage(items: [], hasMore: false) }
            return HGPage(items: [HGSeries(source: sources[0], seriesId: "\(page)", title: "示例", cover: "")],
                          hasMore: sources.count == 8 && page == 1)
        }
        let first = await batches.next(load)
        XCTAssertEqual(calls, [8])
        XCTAssertTrue(first.hasMore)
        let second = await batches.next(load)
        XCTAssertEqual(second.items.first?.source, sites.last)
        let third = await batches.next(load)
        XCTAssertEqual(third.items.first?.seriesId, "2")
        XCTAssertFalse(third.hasMore)
        XCTAssertEqual(calls, [8, 6, 1, 8])
    }

    func testOnlyRestoredSourcesExtendOfficialLimits() {
        let plugins = (1...14).map { DramaSource.plugin(String($0)) }
        let extra: [DramaSource] = [.cms("a"), .tvbox("b")]
        XCTAssertEqual(RestoredSourceSearch.targets(plugins, limit: 8), Array(plugins.prefix(8)))
        XCTAssertEqual(RestoredSourceSearch.targets(plugins + extra, limit: 12), Array(plugins.prefix(12)) + extra)
    }
}
