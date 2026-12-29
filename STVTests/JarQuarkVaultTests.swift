import XCTest
@testable import STV

final class JarQuarkVaultTests: XCTestCase {
    private typealias Scope = JarQuarkVault.Scope
    private let repo = UUID().uuidString
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let login = JarQuarkLogin("offline=fixture", "test-ticket")!
    private let memory = Memory()
    private lazy var prefs = UserDefaults(suiteName: repo)!
    private lazy var vault = JarQuarkVault(storage: memory, defaults: prefs)
    private lazy var scope = Scope(repoID: repo, jar: LocalJarAuthorization.digest("test"))

    private final class Memory: JarQuarkVault.Storage {
        var records = [Scope: Data]()
        var fail = false
        var locked = false
        func write(_ data: Data, to scope: Scope) throws {
            if fail { throw TVBoxError("offline") }
            records[scope] = data
        }
        func read(_ scope: Scope) throws -> Data? {
            if locked { throw TVBoxError("locked") }
            return records[scope]
        }
        func remove(_ scope: Scope) { records[scope] = nil }
        func jars(_ service: String) -> [String] {
            records.keys.filter { $0.service == service }.map(\.jar)
        }
    }

    override func tearDown() {
        prefs.removePersistentDomain(forName: repo)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testScopedKeychainRoundTripWithNewVaultAndDelete() throws {
        // A random subscription and synthetic fields only, on the test device.
        let initial = JarQuarkVault(defaults: prefs)
        defer { try? initial.logout(scope) }
        do { try initial.save(login, for: scope, expected: initial.version(scope)) }
        catch is JarQuarkVault.Device.MissingEntitlement {
            throw XCTSkip("此测试需要 Xcode 的模拟器本地签名或已签名的真机测试包")
        }
        let restarted = JarQuarkVault(defaults: prefs)
        XCTAssertEqual(try restarted.entries(repo).map(\.id), [scope.jar])
        try restarted.withAccount(scope, version: restarted.version(scope)) { path in
            let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(path)))
            XCTAssertTrue(try JSONDecoder().decode(JarQuarkLogin.self, from: data) == login)
        }
        try restarted.logout(scope)
        XCTAssertTrue(try initial.entries(repo).isEmpty)
    }

    func testLockedDeviceDoesNotOpenAnAnonymousSession() throws {
        try vault.save(login, for: scope, expected: vault.version(scope))
        let version = vault.version(scope)
        memory.locked = true
        XCTAssertThrowsError(try vault.withAccount(scope, version: version) { _ in XCTFail() })
        memory.locked = false
        try vault.withAccount(scope, version: version) { XCTAssertNotNil($0) }
    }

    func testForeignSubscriptionsAndOtherJarsCannotReceiveAccount() throws {
        let other = Scope(repoID: UUID().uuidString, jar: scope.jar)
        let changed = Scope(repoID: repo, jar: LocalJarAuthorization.digest("changed"))
        try vault.save(login, for: scope, expected: vault.version(scope))
        for untrusted in [other, changed] {
            try vault.withAccount(untrusted, version: vault.version(untrusted)) { XCTAssertNil($0) }
        }
        XCTAssertTrue(try vault.entries(other.repoID).isEmpty)
        XCTAssertEqual(try vault.entries(repo).map(\.id), [scope.jar])
        let version = vault.version(scope)
        vault.challenge(scope, expected: version)
        XCTAssertTrue(try XCTUnwrap(vault.entries(repo).first).expired)
        try vault.save(login, for: scope, expected: version)
        XCTAssertFalse(try XCTUnwrap(vault.entries(repo).first).expired)
        try vault.save(login, for: changed, expected: vault.version(changed))
        try vault.logout(scope)
        XCTAssertEqual(try vault.entries(repo).map(\.id), [changed.jar])
        XCTAssertThrowsError(try vault.save(login, for: scope, expected: version))
        XCTAssertThrowsError(try vault.withAccount(scope, version: version) { _ in XCTFail() })
    }

    func testRemovedSubscriptionCannotRestoreOrCompletePendingLogin() throws {
        let other = Scope(repoID: UUID().uuidString, jar: scope.jar)
        let pending = Scope(repoID: repo, jar: LocalJarAuthorization.digest("pending"))
        let before = vault.version(pending)
        try vault.save(login, for: other, expected: vault.version(other))
        try vault.save(login, for: scope, expected: vault.version(scope))
        vault.forget(repo)
        XCTAssertThrowsError(try vault.save(login, for: pending, expected: before))
        let restarted = JarQuarkVault(storage: memory, defaults: prefs)
        XCTAssertTrue(try restarted.entries(repo).isEmpty)
        XCTAssertEqual(try restarted.entries(other.repoID).map(\.id), [other.jar])
        XCTAssertFalse(restarted.version(scope).profile.isEmpty)
    }

    func testNoAccountFileSurvivesFailedHostCall() throws {
        try vault.save(login, for: scope, expected: vault.version(scope))
        var temporary: String?
        XCTAssertThrowsError(try vault.withAccount(scope, version: vault.version(scope)) { path -> Void in
            temporary = try XCTUnwrap(path)
            let data = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(path)))
            let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String]).keys
            XCTAssertEqual(Set(keys), ["quarkCookie", "quarkServiceTicket"])
            throw CancellationError()
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(temporary)))
    }

    func testOnlyBoundCompleteQuarkReceiptsCanBeSaved() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("login-prompt.json")
        func write(_ fields: [String: Any]) throws {
            let record = ["drive": "quark", "time": Int64(Date().timeIntervalSince1970 * 1000)] as [String: Any]
            try JSONSerialization.data(withJSONObject: record.merging(fields) { $1 }).write(to: file, options: .atomic)
        }
        for mode in ["unpaired", "partial", "other", "cancel", "denied", "valid"] {
            var events = [JarLoginWatch.Event]()
            let before = vault.version(scope)
            let watch = JarLoginWatch(folder: folder, since: Date().addingTimeInterval(-1), save: { account in
                try self.vault.save(account, for: self.scope, expected: before)
            }, observe: { events.append($0) }, cancel: { _ in })
            if mode != "unpaired" {
                try write(["content": "https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532"])
                watch.poll()
            }
            memory.fail = mode == "denied"
            if mode == "cancel" { watch.abandon() }
            try write(["drive": mode == "other" ? "uc" : "quark", "signedIn": true,
                       "quarkCookie": "offline", "quarkServiceTicket": mode == "partial" ? "  " : "ticket"])
            watch.requestFinished()
            XCTAssertEqual(watch.saved, mode == "valid")
            XCTAssertEqual(events.contains(.quarkSaved), mode == "valid")
            XCTAssertEqual(events.contains(.quarkUnsaved), mode == "denied")
            XCTAssertEqual(memory.records.isEmpty, mode != "valid")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testPreopenedSiblingReloadAndLogoutKeepConvertedCodeSeparateFromProfiles() throws {
        let first = TVBoxSite(key: "one", name: "甲", type: 3, api: "csp_First")
        let sibling = TVBoxSite(key: "two", name: "乙", type: 3, api: "csp_Second")
        let config = TVBoxConfig(spider: "https://example.invalid/test.jar", sites: [first, sibling])
        let runtime = RepoRuntime(repo, "offline", config, trusted: true, allowPrivate: false)
        LocalJarAuthorization.setAllowed(true, for: repo, config: config)
        defer { LocalJarAuthorization.setAllowed(false, for: repo, config: config) }
        var requests = [[String: Any]]()
        let host = LocalJarHost(directory: folder, vault: vault) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            requests.append(input)
            XCTAssertFalse(raw.contains("offline=fixture"))
            if let path = input["cloudAccounts"] as? String {
                XCTAssertTrue(FileManager.default.fileExists(atPath: path))
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                XCTAssertTrue(try JSONDecoder().decode(JarQuarkLogin.self, from: data) == self.login)
            }
            return #"{"result":{"list":[]}}"#
        }
        func open(_ site: TVBoxSite) throws -> Spider {
            let s = try host.spider(site: site, jar: config.spider, repo: runtime,
                                    http: JarFixture.Stub { _ in JarFixture.jar() }, uid: site.key, port: { 9978 })
            try s.start(ext: "")
            return s
        }
        _ = try open(first)
        let old = try open(sibling)
        let jar = URL(fileURLWithPath: try XCTUnwrap(requests[0]["jar"] as? String)).deletingPathExtension().lastPathComponent
        let group = Scope(repoID: repo, jar: jar)
        try vault.save(login, for: group, expected: vault.version(group))
        _ = try old.homeContent(filter: true)
        XCTAssertNil(requests[1]["cloudAccounts"])
        let path = try XCTUnwrap(requests[2]["cloudAccounts"] as? String)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertNotEqual(requests[1]["session"] as? String, requests[2]["session"] as? String)
        XCTAssertEqual(requests[1]["runtime"] as? String, requests[2]["runtime"] as? String)
        let local = try XCTUnwrap(old as? LocalJarSpider)
        _ = try local.window(["kind": "poll"])
        XCTAssertNil(requests[3]["cloudAccounts"])
        XCTAssertEqual(requests[2]["session"] as? String, requests[3]["session"] as? String)
        LocalJarAuthorization.setAllowed(false, for: repo, config: config)
        XCTAssertThrowsError(try old.homeContent(filter: true))
        XCTAssertEqual(requests.count, 4)
        LocalJarAuthorization.setAllowed(true, for: repo, config: config)
        try vault.logout(group)
        XCTAssertThrowsError(try old.homeContent(filter: true))
        _ = try open(sibling)
        let fresh = try XCTUnwrap(requests.last)
        XCTAssertNil(fresh["cloudAccounts"])
        for key in ["session", "runtime", "runtimeCache", "cache"] {
            XCTAssertNotEqual(requests[2][key] as? String, fresh[key] as? String)
        }
        XCTAssertEqual(requests[2]["conversionCache"] as? String, fresh["conversionCache"] as? String)
        XCTAssertEqual(JarQuarkVault(storage: memory, defaults: prefs).version(group), vault.version(group))
    }
}
