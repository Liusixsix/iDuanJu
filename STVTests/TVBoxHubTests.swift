import XCTest
@testable import STV

/// State of the TVBox page: identities, groups and late answers.
@MainActor
final class TVBoxHubTests: XCTestCase {
    private func item(_ id: String, _ title: String) -> VodItem { VodItem(uid: "u", vodId: id, title: title, cover: "", remark: "") }

    /// Puts one config into the app's engine and returns the uid of its first live list.
    private func useLive(_ text: String) async throws -> String {
        await TVBoxStore.shared.ready()
        guard case .config(let c) = try TVBoxConfig.parse(text, "https://h.example/c.json") else { throw TVBoxError("not a config") }
        let repo = RepoRuntime("hub-test", "测试", c, trusted: false, allowPrivate: false)
        TVBoxStore.engine.setRepos([repo], active: repo.id)
        return try XCTUnwrap(repo.lives.first?.uid)
    }

    override func tearDown() async throws {
        TVBoxStore.engine.setRepos([], active: "")
        try await super.tearDown()
    }

    func testSourceChoicesSurviveRelaunchPerSubscriptionWithoutGrantingAccess() throws {
        let config = TVBoxConfig(sites: [
            TVBoxSite(key: "jar", name: "脚本", type: 3, api: "csp_Demo"),
            TVBoxSite(key: "cms", name: "采集", type: 1, api: "https://cms.example/api")
        ], lives: [TVBoxLive(name: "频道", url: "https://live.example/list.m3u"), TVBoxLive(name: "脚本", api: "csp_Live")])
        let a = TVBoxRepo(RepoRecord(id: "a", name: "A", url: "", trust: .trusted), config)
        let b = TVBoxRepo(RepoRecord(id: "b", name: "B", url: "", trust: .trusted), config)
        var state = TVBoxState()
        state.lastSite = [a.id: a.sites[0].uid, b.id: b.sites[1].uid]
        state.lastLive = [a.id: a.lives[1].uid]
        let restored = TVBoxState.fromJSON(try XCTUnwrap(LenientJson.objectOrNull(state.toJSON().toString())))
        XCTAssertEqual(a.preferredSite(in: a.sites, state: restored), a.sites[0])
        XCTAssertNotNil(a.block(.jar))
        XCTAssertEqual(a.preferredLive(in: a.lives, state: restored), a.lives[1])
        XCTAssertEqual(b.preferredSite(in: b.sites, state: restored), b.sites[1])
        XCTAssertEqual(b.preferredLive(in: b.lives, state: restored), b.lives[0])
        XCTAssertEqual(a.preferredSite(in: [a.sites[1]], state: restored), a.sites[1])
        XCTAssertEqual(a.preferredLive(in: [a.lives[0]], state: restored), a.lives[0])
        XCTAssertNil(a.preferredSite(in: [], state: restored))
        XCTAssertEqual(a.preferredSite(in: a.sites, state: TVBoxState()), a.sites[1])
    }

    func testMigratedChoiceUsesOnlyVisibleAliases() {
        let config = TVBoxConfig(sites: [
            TVBoxSite(key: "a", name: "默认", type: 1, api: "https://a.example/api"),
            TVBoxSite(key: "b", name: "新名称", type: 1, api: "https://b.example/api")
        ])
        let repo = TVBoxRepo(RepoRecord(id: "m", name: "旧订阅", url: ""), config)
        var state = TVBoxState()
        state.lastSite[repo.id] = "legacy"
        XCTAssertEqual(repo.preferredSite(in: repo.sites, state: state), repo.sites[0])
        state.aliases["legacy"] = repo.sites[1].uid
        XCTAssertEqual(repo.preferredSite(in: repo.sites, state: state), repo.sites[1])
        XCTAssertEqual(repo.preferredSite(in: [repo.sites[0]], state: state), repo.sites[0])
    }

    func testCardsNeverShareAnIdentity() {
        var seen = Set<String>()
        let cells = VodCell.unique([item("1", "a"), item("1", "a"), item("1", "b"), item("2", "a")], &seen)
        XCTAssertEqual(cells.map(\.item.title), ["a", "b", "a"])
        XCTAssertEqual(Set(cells.map(\.id)).count, cells.count)
        XCTAssertTrue(VodCell.unique([item("2", "a")], &seen).isEmpty)
    }

    func testLiveGroupsNamedLikeTheBuiltInOnes() async throws {
        let uid = try await useLive(#"{"lives":[{"name":"L","groups":[{"name":"全部","channel":[{"name":"A","urls":["http://h.example/1"]}]},{"name":"收藏","channel":[{"name":"B","urls":["http://h.example/2"]},{"name":"A","urls":["http://h.example/3"]}]},{"name":"锁","pass":"1","channel":[{"name":"C","urls":["http://h.example/4"]}]}]}]}"#)
        let pane = LivePane(uid)
        await pane.reload()
        XCTAssertNil(pane.error)
        XCTAssertEqual(pane.tabs, [.all, .favorites, .group("全部"), .group("收藏"), .group("锁")])
        XCTAssertEqual(pane.shown.map(\.number), [1, 2, 3], "channels of a locked group are not numbered")
        XCTAssertEqual(Array(pane.locked.keys), ["锁"])
        XCTAssertEqual(Set(pane.shown.map(\.id)).count, 3)
        pane.select(.group("收藏"))
        XCTAssertEqual(pane.shown.map(\.channel.name), ["B", "A"])
        pane.query = "a"
        XCTAssertEqual(pane.shown.map(\.number), [1, 3], "a search looks at every open group")
    }

    /// A tap leaves the channel's identity for the player, which finds it again in a list that changed meanwhile.
    func testChannelsOpenByTheirKey() async throws {
        let uid = try await useLive(#"{"lives":[{"name":"L","groups":[{"name":"g","channel":[{"name":"B","urls":["http://h.example/1"]},{"name":"A","urls":["http://h.example/2"]},{"name":"A","urls":["http://h.example/3"]}]}]}]}"#)
        let pane = LivePane(uid)
        await pane.reload()
        // Identical names in a group merge into a single channel with multiple lines.
        XCTAssertEqual(pane.shown.map(\.channel.name), ["B", "A"])
        let second = try XCTUnwrap(pane.shown.last)
        XCTAssertEqual(second.channel.urls, ["http://h.example/2", "http://h.example/3"])
        let ref = try XCTUnwrap(TVBoxStore.engine.live(uid))
        let series = TVBoxStore.shared.liveSeries(TVBoxLiveRef(uid: uid, live: ref.live))
        pane.open(second, in: series)
        let key = try XCTUnwrap(LiveHooks.lastChannel(series))
        XCTAssertEqual(key, ChannelKey(group: "g", name: "A", url: "http://h.example/2"))
        let reordered = [HGEpisode(ep: 1, vid: "x#0", duration: 0, title: "A", page: "g", media: #"{"urls":["http://h.example/2"]}"#),
                         HGEpisode(ep: 2, vid: "x#1", duration: 0, title: "A", page: "g", media: #"{"urls":["http://h.example/1"]}"#)]
        XCTAssertEqual(key.index(in: reordered), 0)
    }

    func testListsOfSitesThatAreGoneReportIt() async {
        await TVBoxStore.shared.ready()
        let feed = VodFeed("no-such-site", FeedKey(tid: "1"))
        XCTAssertTrue(feed.loading, "a new page opens on its skeleton")
        await feed.reload()
        XCTAssertFalse(feed.loading)
        XCTAssertNotNil(feed.error)
        XCTAssertTrue(feed.cells.isEmpty)
        feed.more()
        XCTAssertFalse(feed.loading, "a failed list waits for the user")
    }

    func testCachedJarCategoryAppearsWhileHomeIsStalledAndLeavesOneSlotFree() async throws {
        struct NoAccounts: JarQuarkVault.Storage {
            func read(_ scope: JarQuarkVault.Scope) -> Data? { nil }
            func write(_ data: Data, to scope: JarQuarkVault.Scope) { XCTFail("Unexpected login") }
            func remove(_ scope: JarQuarkVault.Scope) {}
            func jars(_ service: String) -> [String] { [] }
        }
        let id = UUID().uuidString, uid = TVBoxConfig.siteUid(id, "a")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let cacheDir = root.appendingPathComponent("cache")
        let prefs = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: id)
        }
        let raw = #"{"spider":"clan://localhost/local.jar","sites":[{"key":"a","type":3,"api":"csp_Offline","filterable":1}]}"#
        guard case .config(let config) = try TVBoxConfig.parse(raw, "clan://localhost/c.json") else { return XCTFail() }
        let home = #"{"class":[{"type_id":"1","type_name":"分类"}],"filters":{"1":[{"key":"year","init":"2024","value":[{"n":"2024","v":"2024"}]}]}}"#
        let old = TVBoxCache(cacheDir)
        old.put(uid, "home", home)
        old.put(uid, "cat|1|year=2024", #"{"list":[{"vod_id":"a","vod_name":"缓存"}]}"#)
        // Reopen the cache with two stale files, as after relaunch.
        for file in try FileManager.default.contentsOfDirectory(at: cacheDir.appendingPathComponent(uid), includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        }
        try JarFixture.jar().write(to: root.appendingPathComponent("local.jar"))
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "Home entered the offline adapter")
        let vault = JarQuarkVault(storage: NoAccounts(), defaults: prefs)
        let host = LocalJarHost(directory: root.appendingPathComponent("runtime"), vault: vault) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            if input["command"] as? String == "cancel" { release.signal(); return #"{"result":{}}"# }
            let params = try XCTUnwrap(input["params"] as? [String: Any])
            if params["_warm"] != nil { return #"{"result":{}}"# }
            if params["t"] != nil { return #"{"result":{"list":[{"vod_id":"b","vod_name":"刷新"}]}}"# }
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            return #"{"result":\#(home)}"#
        }
        let net = TVBoxNet(root)
        let engine = TVBoxEngine(net, platform: {
            TVBoxPlatform(js: nil, python: nil, jar: host, sniffer: WebSniffer(ownPort: { 9978 }),
                          jsAsset: { _ in nil }, makeHost: { key, http, port in
                ScriptHost(siteKey: key, http: http, storage: FileScriptStorage(dir: root), proxyPort: port)
            })
        }, cache: TVBoxCache(cacheDir), scripts: root, epgDir: root, startProxy: { _ in 9978 })
        defer {
            release.signal()
            engine.shutdown()
            net.close()
            LocalJarAuthorization.setAllowed(false, for: id, config: config)
        }
        engine.setRepos([RepoRuntime(id, "离线", config, trusted: true, allowPrivate: false, local: true)], active: id)
        let denied = await engine.cachedJarCategory(uid, "1", ["year": "2024"])
        XCTAssertNil(denied)
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let miss = await engine.cachedJarCategory(uid, "1", ["year": "2023"])
        XCTAssertNil(miss)
        let hub = TVBoxHubModel(engine: engine)
        let pane = hub.site(uid, "stamp")
        hub.activateSite(pane)
        await fulfillment(of: [started], timeout: 3)
        for _ in 0..<100 where pane.category.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(pane.category, "1")
        let feed = pane.feed(FeedKey(tid: "1", extend: pane.picked("1")))
        XCTAssertEqual(feed.cells.map(\.item.title), ["缓存"])
        feed.ensure()
        feed.more()
        try await Task.sleep(nanoseconds: 50_000_000)
        try await host.operations.run(interactive: true) {}
        XCTAssertTrue(pane.loading, "The second native slot was free before home completed")
        release.signal()
        for _ in 0..<200 where feed.loading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(feed.error)
        XCTAssertEqual(feed.cells.map(\.item.title), ["刷新"])
    }

    func testSearchScopesAndClears() {
        let s = VodSearch()
        s.scope(true, query: "", current: "a", searchable: [])
        XCTAssertTrue(s.all)
        XCTAssertFalse(s.active)
        s.submit(" 山 ", current: "a", searchable: [])
        XCTAssertEqual(s.submitted, "山")
        XCTAssertFalse(s.loading, "nothing to ask")
        let before = s.clears
        s.clear()
        XCTAssertFalse(s.active)
        XCTAssertEqual(s.clears, before + 1)
    }
}

extension TVBoxHubTests {
    func testExplicitJarGrantPicksCurrentSiteAndSurvivesGrantStampChange() async throws {
        let store = TVBoxStore.shared
        await store.ready()
        let original = store.activeRepo?.id
        let text = #"{"spider":"https://test.invalid/test.jar","sites":[{"key":"demo","name":"测试","type":3,"api":"csp_Demo"}]}"#
        guard case .imported(let repo) = try await store.importLocal(Data(text.utf8), fileName: UUID().uuidString + ".json") else {
            return XCTFail("Expected a local fixture")
        }
        defer {
            store.remove(repo.id)
            if let original { store.select(original) }
        }
        store.setTrust(repo.id, .trusted)
        let shown = try XCTUnwrap(store.activeRepo)
        let target = try XCTUnwrap(shown.sites.first)
        let hub = TVBoxHubModel()
        XCTAssertEqual(hub.jarTarget(target), target)
        XCTAssertNil(hub.pickedSite)
        // Simulators have no VM. Supply just the verified process-local grant.
        hub.authorizeAndPick(target, shown: shown, current: shown, selected: target) {
            LocalJarAuthorization.setAllowed(true, for: shown.id, config: shown.config)
            return TVBoxRepo(shown.record, shown.config)
        }
        let granted = TVBoxRepo(shown.record, shown.config)
        XCTAssertTrue(granted.jarAllowed)
        hub.configChanged(to: TVBoxStore.stamp(granted))
        XCTAssertEqual(hub.pickedSite, target.uid)
        XCTAssertEqual(hub.pickedJarStamp, TVBoxStore.stamp(granted))
        XCTAssertEqual(store.state.lastSite[shown.id], target.uid)
        hub.configChanged(to: TVBoxStore.stamp(shown))
        XCTAssertNil(hub.pickedJarStamp)
        hub.configChanged(to: TVBoxStore.stamp(granted))
        XCTAssertNil(hub.pickedJarStamp, "Permission alone must not reactivate an old selection")
    }

    func testRememberedGrantReloadDoesNotPickSiteAndIgnoresLateInvalidation() async throws {
        let store = TVBoxStore.shared
        await store.ready()
        let original = store.activeRepo?.id
        let file = UUID().uuidString + ".json"
        let text = #"{"spider":"https://test.invalid/a.jar","sites":[{"key":"demo","name":"测试","type":3,"api":"csp_Demo"}]}"#
        guard case .imported(let repo) = try await store.importLocal(Data(text.utf8), fileName: file) else {
            return XCTFail("Expected a local fixture")
        }
        defer {
            store.remove(repo.id)
            if let original { store.select(original) }
        }
        store.setTrust(repo.id, .trusted)
        let uid = try XCTUnwrap(repo.sites.first).uid
        store.setLastSite(repo.id, uid)
        // Supply the grant directly so this test also covers simulators without the VM.
        LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config, remember: true)
        await store.flushForBackup()
        await store.reloadFromDisk()
        let restored = try XCTUnwrap(store.activeRepo)
        XCTAssertEqual(restored.id, repo.id)
        XCTAssertTrue(restored.jarAllowed)
        XCTAssertTrue(LocalJarAuthorization.isRemembered(repo.id, config: repo.config))
        XCTAssertEqual(store.state.lastSite[repo.id], uid)
        let hub = TVBoxHubModel()
        hub.configChanged(to: TVBoxStore.stamp(restored))
        XCTAssertNil(hub.pickedSite)
        XCTAssertEqual(TVBoxStore.engine.status(uid), .idle)

        let current = JarQuarkSession.revision(for: repo.id)
        NotificationCenter.default.post(name: .localJarGrantInvalidated, object: repo.id)
        XCTAssertEqual(store.activeRepo?.jarAllowed, true)
        XCTAssertEqual(JarQuarkSession.revision(for: repo.id), current)
        LocalJarAuthorization.setAllowed(false, for: repo.id, config: repo.config)
        let revoked = JarQuarkSession.revision(for: repo.id)
        NotificationCenter.default.post(name: .localJarGrantInvalidated, object: repo.id)
        XCTAssertEqual(store.activeRepo?.jarAllowed, false)
        XCTAssertGreaterThan(JarQuarkSession.revision(for: repo.id), revoked)

        LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config, remember: true)
        let replacement = text.replacingOccurrences(of: "a.jar", with: "b.jar")
        _ = try await store.importLocal(Data(replacement.utf8), fileName: file)
        XCTAssertEqual(store.activeRepo?.jarAllowed, false)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: repo.config))
    }

    func testJarPromptRejectsChangedSiteConfigModeAndFailedGrant() {
        let config = TVBoxConfig(spider: "https://test.invalid/test.jar", sites: [
            TVBoxSite(key: "a", name: "A", type: 3, api: "csp_A"),
            TVBoxSite(key: "b", name: "B", type: 3, api: "csp_B"),
            TVBoxSite(key: "cms", name: "C", type: 1, api: "https://test.invalid/cms")
        ])
        let repo = TVBoxRepo(RepoRecord(id: UUID().uuidString, name: "测试", url: "", trust: .trusted), config)
        let target = repo.sites[0], hub = TVBoxHubModel()
        XCTAssertNil(hub.jarTarget(repo.sites[2]))
        func stale(_ current: TVBoxRepo?, _ selected: TVBoxSiteRef?) {
            hub.authorizeAndPick(target, shown: repo, current: current, selected: selected) {
                XCTFail("Grant should not be attempted"); return nil
            }
        }
        stale(nil, target)
        stale(repo, nil)
        stale(repo, repo.sites[1])
        var refreshed = config
        refreshed.spider = "https://test.invalid/different.jar"
        stale(TVBoxRepo(repo.record, refreshed), target)
        var disabled = repo.record
        disabled.disabled.insert(target.uid)
        stale(repo.with(disabled), target)
        hub.mode = .live
        stale(repo, target)
        hub.mode = .vod
        hub.search.submit("test", current: target.uid, searchable: [])
        stale(repo, target)
        hub.search.clear()
        hub.authorizeAndPick(target, shown: repo, current: repo, selected: target) { repo }
        XCTAssertNil(hub.pickedSite)
        XCTAssertNil(hub.pickedJarStamp)
    }
}
