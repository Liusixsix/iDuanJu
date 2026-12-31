import XCTest
@testable import STV

/// The exact v1 defaults payload for one plain-ext site, with no headers or live sources.
struct LegacyJarGrantFixture {
    let id = UUID().uuidString
    let site = TVBoxSite(key: "legacy", name: "旧站点", type: 3, api: "csp_Legacy", ext: "plain")
    var config: TVBoxConfig { TVBoxConfig(spider: "https://site.example/legacy.jar", sites: [site]) }
    var key: String { "local.jar.v1." + LocalJarAuthorization.digest(id) }

    func install() throws {
        let fields = [[config.spider], ["site", site.key, site.api, site.jar, site.ext]]
        let bytes = try JSONEncoder().encode(fields)
        let fingerprint = LocalJarAuthorization.digest(String(decoding: bytes, as: UTF8.self))
        UserDefaults.standard.set(["config": fingerprint], forKey: key)
    }

    func remove() {
        UserDefaults.standard.removeObject(forKey: key)
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
    }
}

/// Offline permission checks. No fixture needs to execute code or fetch an archive.
final class LocalJarAuthorizationTests: XCTestCase {
    private func fixture() -> TVBoxConfig {
        var config = TVBoxConfig()
        config.spider = "https://test.example/main.jar"
        config.sites = [
            TVBoxSite(key: "local", name: "本机", type: 3, api: "csp_Sample",
                      ext: #"{"site":"a","options":{"one":1,"two":2}}"#, jar: "https://test.example/site.jar"),
            TVBoxSite(key: "cms", name: "采集", type: 1, api: "https://test.example/cms")
        ]
        config.lives = [
            TVBoxLive(name: "直播", type: 3, url: "https://test.example/channel",
                      api: "csp_Live", ext: "first", jar: "https://test.example/live.jar")
        ]
        return config
    }

    @MainActor func testMatchingV1GrantCannotRestorePermissionAfterRelaunch() throws {
        let old = LegacyJarGrantFixture()
        defer { old.remove() }
        try old.install()
        let record = RepoRecord(id: old.id, name: "已信任", url: "https://site.example/config", trust: .trusted)
        let runtime = RepoRuntime(old.id, record.name, old.config, trusted: true, allowPrivate: false)
        XCTAssertNotNil(UserDefaults.standard.dictionary(forKey: old.key)?["config"])
        XCTAssertFalse(TVBoxRepo(record, old.config).jarAllowed)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(old.id, config: old.config))
        XCTAssertThrowsError(try LocalJarAuthorization.verify(runtime, source: old.config.spider))

        LocalJarAuthorization.setAllowed(true, for: old.id, config: old.config)
        XCTAssertNoThrow(try LocalJarAuthorization.verify(runtime, source: old.config.spider))
        LocalJarAuthorization.setAllowed(false, for: old.id, config: old.config)
        XCTAssertThrowsError(try LocalJarAuthorization.verify(runtime, source: old.config.spider))
    }

    func testReusableVerifierRechecksPinAndRevocation() throws {
        let id = UUID().uuidString, config = fixture()
        let runtime = RepoRuntime(id, "test", config, trusted: true, allowPrivate: false)
        let check = LocalJarAuthorization.Verifier(runtime, source: config.spider)
        XCTAssertThrowsError(try check.check())
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        try check.check(file: URL(fileURLWithPath: "/a.jar"))
        XCTAssertThrowsError(try check.check(file: URL(fileURLWithPath: "/b.jar")))
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        XCTAssertThrowsError(try check.check(file: URL(fileURLWithPath: "/a.jar")))
    }

    func testGrantIsBoundToRepoAndCanBeRevoked() {
        let id = UUID().uuidString, other = UUID().uuidString, config = fixture()
        defer { LocalJarAuthorization.setAllowed(false, for: id, config: config) }
        XCTAssertFalse(LocalJarAuthorization.isAllowed(id, config: config))
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        XCTAssertTrue(LocalJarAuthorization.isAllowed(id, config: config))
        XCTAssertFalse(LocalJarAuthorization.isAllowed(other, config: config))
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(id, config: config))
    }

    private func assertInvalidated(_ change: (inout TVBoxConfig) -> Void, file: StaticString = #filePath, line: UInt = #line) {
        let id = UUID().uuidString, config = fixture()
        defer { LocalJarAuthorization.setAllowed(false, for: id, config: config) }
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        XCTAssertTrue(LocalJarAuthorization.isAllowed(id, config: config), file: file, line: line)
        var updated = config
        change(&updated)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(id, config: updated), file: file, line: line)
    }

    func testDifferentJarSiteOrSpiderNeedsNewConsent() {
        assertInvalidated { $0.spider = "https://test.example/replacement.jar" }
        assertInvalidated { $0.sites[0].key = "new-key" }
        assertInvalidated { $0.sites[0].api = "csp_Replacement" }
        assertInvalidated { $0.sites[0].ext = #"{"site":"a","options":{"one":1,"two":3}}"# }
        assertInvalidated { $0.sites[0].jar = "https://test.example/other.jar" }
        assertInvalidated { $0.sites.append(TVBoxSite(key: "extra", name: "新增", type: 3, api: "csp_New")) }
    }

    func testDifferentJarLiveSourceNeedsNewConsent() {
        assertInvalidated { $0.lives[0].name = "其他频道" }
        assertInvalidated { $0.lives[0].url = "https://test.example/other" }
        assertInvalidated { $0.lives[0].api = "csp_NewLive" }
        assertInvalidated { $0.lives[0].ext = "second" }
        assertInvalidated { $0.lives[0].jar = "https://test.example/other-live.jar" }
        assertInvalidated { $0.lives.removeAll() }
    }

    func testReorderedJSONObjectAndCMSChangesPreserveConsent() {
        let id = UUID().uuidString, config = fixture()
        defer { LocalJarAuthorization.setAllowed(false, for: id, config: config) }
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var reordered = config
        reordered.sites[0].ext = #"{"options":{"two":2,"one":1},"site":"a"}"#
        XCTAssertTrue(LocalJarAuthorization.isAllowed(id, config: reordered))
        var otherCMS = config
        otherCMS.sites[1].api = "https://test.example/other-cms"
        otherCMS.sites[1].ext = "changed"
        otherCMS.sites.insert(TVBoxSite(key: "more", name: "新增采集", type: 0, api: "https://test.example/xml"), at: 0)
        XCTAssertTrue(LocalJarAuthorization.isAllowed(id, config: otherCMS))
    }

    @MainActor func testExistingConfigTrustAloneNeverGrantsExecution() {
        let record = RepoRecord(id: UUID().uuidString, name: "旧配置", url: "https://test.example/config", trust: .trusted)
        let config = fixture()
        let restored = TVBoxRepo(record, config)
        XCTAssertTrue(restored.hasJar)
        XCTAssertTrue(restored.trusted)
        XCTAssertFalse(restored.jarAllowed)
        XCTAssertEqual(restored.block(.jar), LocalJarHost.isAvailable ? .jarAuthorization : .jarUnavailable)
        XCTAssertNil(restored.block(.cmsJson))
        let parserOnly = TVBoxConfig(spider: config.spider, parses: [TVBoxParse(name: "扩展", type: 2, url: "Sample")])
        XCTAssertFalse(TVBoxRepo(record, parserOnly).hasJar)
        XCTAssertFalse(TVBoxRepo(record, TVBoxConfig(spider: config.spider, lives: config.lives)).hasJar)
        XCTAssertFalse(TVBoxRepo(record, TVBoxConfig(sites: [config.sites[1]])).hasJar)
    }

    @MainActor func testStoreRequiresCurrentTrustedConfigAndRevokesOnDistrustOrRemoval() async throws {
        let store = TVBoxStore.shared
        await store.ready()
        let original = store.activeRepo?.id
        let text = #"{"spider":"https://test.example/a.jar","sites":[{"key":"id","name":"示例","type":3,"api":"csp_Example"}]}"#
        guard case .imported(let repo) = try await store.importLocal(Data(text.utf8), fileName: "\(UUID().uuidString).json") else {
            return XCTFail("Expected a local config")
        }
        defer {
            if store.repos.contains(where: { $0.id == repo.id }) { store.remove(repo.id) }
            LocalJarAuthorization.setAllowed(false, for: repo.id, config: repo.config)
            if let original { store.select(original) }
        }
        store.setJarAllowed(repo, true)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: repo.config))
        store.setTrust(repo.id, .trusted)
        let trusted = try XCTUnwrap(store.activeRepo)
        XCTAssertEqual(trusted.id, repo.id)
        XCTAssertFalse(trusted.jarAllowed)
        var changed = trusted.config
        changed.spider = "https://test.example/stale.jar"
        store.setJarAllowed(TVBoxRepo(trusted.record, changed), true)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: changed))
        store.setJarAllowed(trusted, true)
        XCTAssertEqual(store.activeRepo?.jarAllowed, LocalJarHost.isAvailable)
        if LocalJarHost.isAvailable {
            XCTAssertNotEqual(TVBoxStore.stamp(trusted), TVBoxStore.stamp(store.activeRepo))
            XCTAssertNil(store.activeRepo?.block(.jar))
            store.setJarAllowed(trusted, false)
            XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: repo.config))
        }
        // Revocation must work even if this build lacks a usable runtime.
        LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config)
        store.setTrust(repo.id, .denied)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: repo.config))
        store.setTrust(repo.id, .trusted)
        XCTAssertEqual(store.activeRepo?.jarAllowed, false)
        LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config)
        store.remove(repo.id)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo.id, config: repo.config))
    }
}

extension LocalJarAuthorizationTests {
    private func grantFolder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRememberingRequiresExplicitChoiceAndPersistsOnlyDigests() throws {
        let root = grantFolder(), config = fixture(), id = "my-private-subscription"
        let signature = LocalJarAuthorization.fingerprint(config)
        let key = LocalJarAuthorization.digest(config.spider)
        let jar = String(repeating: "1", count: 64) + ".jar"
        let first = JarGrantStore(root: root)
        first.set(id, signature: signature, remember: false)
        XCTAssertTrue(first.allowed(id, signature: signature))
        XCTAssertFalse(JarGrantStore(root: root).allowed(id, signature: signature))
        first.set(id, signature: signature, remember: true)
        try first.verify(id, signature: signature, key: key, filename: jar)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        let saved = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(file.lastPathComponent.contains(id))
        XCTAssertFalse(saved.contains(id))
        XCTAssertFalse(saved.contains("test.example"))
        XCTAssertTrue(saved.contains(jar))
        let next = JarGrantStore(root: root)
        XCTAssertTrue(next.allowed(id, signature: signature, remembered: true))
        XCTAssertFalse(next.allowed("other", signature: signature))
        XCTAssertFalse(next.allowed(id, signature: "changed"))
        try next.verify(id, signature: signature, key: key, filename: jar)
        XCTAssertThrowsError(try next.verify(id, signature: signature, key: key, filename: "other.jar"))
        XCTAssertTrue(next.requiresConfirmation(id, signature: signature))
        XCTAssertFalse(JarGrantStore(root: root).allowed(id, signature: signature))
        next.set(id, signature: signature, remember: true)
        next.set(id, signature: nil, remember: false)
        XCTAssertFalse(JarGrantStore(root: root).allowed(id, signature: signature))
    }

    func testOverlappingCallsAndCrashMarkersAreScopedToOneGrant() throws {
        let root = grantFolder(), store = JarGrantStore(root: root)
        func restored(_ id: String = "a") -> Bool { JarGrantStore(root: root).allowed(id, signature: "sig") }
        for id in ["a", "b"] { store.set(id, signature: "sig", remember: true) }
        let end1 = try store.enter("a", signature: "sig")
        let end2 = try store.enter("a", signature: "sig")
        XCTAssertFalse(restored())
        XCTAssertTrue(restored("b"))
        XCTAssertTrue(JarGrantStore(root: root).requiresConfirmation("a", signature: "sig"))
        try store.verify("a", signature: "sig", key: "key", filename: "hash.jar")
        end2(false)
        XCTAssertFalse(restored())
        end1(false)
        XCTAssertTrue(restored())
        let old = try store.enter("a", signature: "sig")
        store.set("a", signature: "sig", remember: true)
        let current = try store.enter("a", signature: "sig")
        old(false)
        XCTAssertFalse(restored())
        current(true)
        XCTAssertFalse(restored())
        XCTAssertTrue(store.requiresConfirmation("a", signature: "sig"))
        XCTAssertTrue(restored("b"))
    }

    func testReconcileDropsChangedAndRemovedConfigurationsAndRejectsBrokenRecords() throws {
        let root = grantFolder(), first = JarGrantStore(root: root)
        for id in ["a", "b", "c"] { first.set(id, signature: "sig", remember: true) }
        let second = JarGrantStore(root: root)
        second.reconcile(["a": "new", "b": "sig"])
        let next = JarGrantStore(root: root)
        XCTAssertFalse(next.allowed("a", signature: "sig"))
        XCTAssertTrue(next.allowed("b", signature: "sig"))
        XCTAssertFalse(next.allowed("c", signature: "sig"))
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        try Data([0, 42]).write(to: XCTUnwrap(files.first))
        let broken = JarGrantStore(root: root)
        XCTAssertFalse(broken.allowed("b", signature: "sig"))
        XCTAssertTrue(broken.requiresConfirmation("b", signature: "sig"))
    }
}
