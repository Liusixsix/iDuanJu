import XCTest
@testable import STV

final class JarQuarkVaultTests: XCTestCase {
    private typealias Scope = JarQuarkVault.Scope
    private typealias Drive = JarLoginPrompt.Drive
    private let repo = UUID().uuidString
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let login = JarQuarkLogin("offline=fixture", "test-ticket")!
    private let memory = Memory()
    private lazy var prefs = UserDefaults(suiteName: repo)!
    private lazy var vault = JarQuarkVault(storage: memory, defaults: prefs)
    private lazy var scope = Scope(repoID: repo, jar: LocalJarAuthorization.digest("test"))

    private final class Memory: JarQuarkVault.Storage {
        var records = [Scope: Data]()
        var reads = [Scope]()
        var fail = false
        var locked = false
        func write(_ data: Data, to scope: Scope) throws {
            if fail { throw TVBoxError("offline") }
            records[scope] = data
        }
        func read(_ scope: Scope) throws -> Data? {
            reads.append(scope)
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

    private let fixture: [Drive: [String: String]] = [
        .quark: ["quarkCookie": "offline=fixture", "quarkServiceTicket": "test-ticket"],
        .uc: ["ucCookie": "__pus=fixtureUC"],
        .baidu: ["baiduCookie": "BDUSS=fixtureBD"],
        .aliyun: ["token": "fixtureAli1234"],
        .pan115: ["pan115Cookie": "UID=10001; CID=fixtureCID; SEID=fixtureSEID"]
    ]

    private func account(_ drive: Drive) throws -> JarDriveLogin {
        try XCTUnwrap(JarDriveLogin(drive: drive, fields: XCTUnwrap(fixture[drive])))
    }

    private func transferred(_ source: JarQuarkVault, _ group: Scope) throws -> [String: String] {
        try source.withAccount(group, version: source.version(group)) { path in
            guard let path else { return [:] }
            return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }

    func testScopedKeychainRoundTripWithNewVaultAndDelete() throws {
        // A random subscription and synthetic fields only, on the test device.
        let initial = JarQuarkVault(defaults: prefs)
        defer { initial.forget(repo) }
        do {
            for drive in Drive.allCases {
                try initial.save(account(drive), for: scope, expected: initial.version(scope))
            }
        } catch is JarQuarkVault.Device.MissingEntitlement {
            throw XCTSkip("此测试需要 Xcode 的模拟器本地签名或已签名的真机测试包")
        }
        let restarted = JarQuarkVault(defaults: prefs)
        let entries = try restarted.entries(repo)
        XCTAssertEqual(Set(entries.map(\.id)).count, fixture.count)
        XCTAssertEqual(Set(entries.map(\.jar)), [scope.jar])
        var expected = fixture.values.reduce(into: [String: String]()) { $0.merge($1) { _, value in value } }
        XCTAssertEqual(try transferred(restarted, scope), expected)
        for drive in Drive.allCases {
            try restarted.logout(scope, drive: drive)
            for key in try account(drive).fields.keys { expected[key] = nil }
            XCTAssertEqual(try transferred(restarted, scope), expected)
        }
        XCTAssertTrue(try initial.entries(repo).isEmpty)
    }

    func testLegacyItemAndOtherDrivesRemainScopedAndListedWithoutReadingSecrets() throws {
        XCTAssertEqual(scope.service, "tvbox.quark.v1." + LocalJarAuthorization.digest(repo))
        memory.records[scope] = try JSONEncoder().encode(login)
        for drive in Drive.allCases where drive != .quark {
            try vault.save(account(drive), for: scope, expected: vault.version(scope))
        }
        XCTAssertEqual(Set(memory.records.keys.map(\.service)).count, fixture.count)
        let restarted = JarQuarkVault(storage: memory, defaults: prefs)
        memory.reads.removeAll()
        let entries = try restarted.entries(repo)
        XCTAssertTrue(memory.reads.isEmpty)
        XCTAssertEqual(Set(entries.map(\.drive)), Set(fixture.keys))
        let fields = try transferred(restarted, scope)
        XCTAssertEqual(fields.count, 6)
        for drive in Drive.allCases {
            for (key, value) in try account(drive).fields { XCTAssertEqual(fields[key], value) }
        }
        let other = Scope(repoID: UUID().uuidString, jar: scope.jar)
        let changed = Scope(repoID: repo, jar: LocalJarAuthorization.digest("another"))
        XCTAssertTrue(try transferred(restarted, other).isEmpty)
        XCTAssertTrue(try transferred(restarted, changed).isEmpty)
        restarted.forget(repo)
        XCTAssertTrue(memory.records.isEmpty)
        XCTAssertTrue(try transferred(JarQuarkVault(storage: memory, defaults: prefs), scope).isEmpty)
    }

    func testOnlySavedServicesAreReadAgainAndWrongDriveDataCannotBeInjected() throws {
        XCTAssertTrue(try transferred(vault, scope).isEmpty)
        memory.reads.removeAll()
        XCTAssertTrue(try transferred(vault, scope).isEmpty)
        XCTAssertTrue(memory.reads.isEmpty)
        try vault.save(account(.uc), for: scope, expected: vault.version(scope))
        memory.reads.removeAll()
        XCTAssertEqual(try transferred(vault, scope), fixture[.uc])
        XCTAssertEqual(memory.reads.map(\.drive), [.uc])
        let key = try XCTUnwrap(memory.records.keys.first)
        memory.records[key] = try JSONEncoder().encode(["token": "foreign", "quarkCookie": "foreign"])
        try vault.save(login, for: scope, expected: vault.version(scope))
        XCTAssertEqual(try transferred(vault, scope), fixture[.quark])
        XCTAssertEqual(try vault.entries(repo).filter(\.expired).map(\.drive), [.uc])
    }

    func testChallengesAndLogoutArePerDriveWhileStaleWritesAreRejectedGlobally() throws {
        let first = vault.version(scope)
        try vault.save(account(.uc), for: scope, expected: first)
        XCTAssertThrowsError(try vault.save(account(.baidu), for: scope, expected: first))
        try vault.save(account(.baidu), for: scope, expected: vault.version(scope))
        let both = vault.version(scope)
        XCTAssertEqual(both.profile, first.profile)
        vault.challenge(scope, expected: first, drive: .baidu)
        vault.challenge(scope, expected: both, drive: .uc)
        XCTAssertEqual(try vault.entries(repo).filter(\.expired).map(\.drive), [.uc])
        try vault.logout(scope, drive: .baidu, expected: both)
        XCTAssertNotEqual(vault.version(scope).profile, first.profile)
        XCTAssertThrowsError(try vault.save(account(.baidu), for: scope, expected: both))
        XCTAssertEqual(try transferred(vault, scope), fixture[.uc])
        XCTAssertEqual(try vault.entries(repo).filter(\.expired).map(\.drive), [.uc])
        try vault.save(account(.uc), for: scope, expected: vault.version(scope))
        XCTAssertFalse(try XCTUnwrap(vault.entries(repo).first).expired)
    }

    func testSimultaneousRepliesFromOneVersionSaveOnlyOneAccount() throws {
        let group = scope, store = vault
        let before = store.version(group)
        let candidates = try Drive.allCases.map(account)
        DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
            try? store.save(candidates[index], for: group, expected: before)
        }
        XCTAssertEqual(store.version(group).revision, before.revision + 1)
        let entries = try store.entries(repo)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(try transferred(store, group), fixture[try XCTUnwrap(entries.first).drive])
    }

    func testReplacingCredentialsRotatesProfileWithoutLosingOtherDrive() throws {
        try vault.save(account(.baidu), for: scope, expected: vault.version(scope))
        try vault.save(account(.aliyun), for: scope, expected: vault.version(scope))
        let before = vault.version(scope)
        try vault.save(account(.baidu), for: scope, expected: before)
        let unchanged = vault.version(scope)
        XCTAssertEqual(unchanged.profile, before.profile)
        let second = try XCTUnwrap(JarDriveLogin(drive: .baidu, fields: ["baiduCookie": "BDUSS=replaced"]))
        try vault.save(second, for: scope, expected: unchanged)
        let current = vault.version(scope)
        XCTAssertNotEqual(current.profile, before.profile)
        XCTAssertThrowsError(try vault.logout(scope, drive: .baidu, expected: unchanged))
        XCTAssertThrowsError(try vault.withAccount(scope, version: unchanged) { _ in XCTFail() })
        let restarted = JarQuarkVault(storage: memory, defaults: prefs)
        XCTAssertEqual(restarted.version(scope), current)
        XCTAssertEqual(try transferred(restarted, scope), ["baiduCookie": "BDUSS=replaced", "token": "fixtureAli1234"])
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
        XCTAssertEqual(try vault.entries(repo).map(\.jar), [scope.jar])
        let version = vault.version(scope)
        vault.challenge(scope, expected: version)
        XCTAssertTrue(try XCTUnwrap(vault.entries(repo).first).expired)
        try vault.save(login, for: scope, expected: version)
        XCTAssertFalse(try XCTUnwrap(vault.entries(repo).first).expired)
        try vault.save(login, for: changed, expected: vault.version(changed))
        try vault.logout(scope)
        XCTAssertEqual(try vault.entries(repo).map(\.jar), [changed.jar])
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
        XCTAssertEqual(try restarted.entries(other.repoID).map(\.jar), [other.jar])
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
            XCTAssertEqual(events.contains(.saved(.quark)), mode == "valid")
            XCTAssertEqual(events.contains(.unsaved(.quark)), mode == "denied")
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

extension JarQuarkVaultTests {
    func testAccountReplacementRebuildsSiblingWithoutReusingOldWindowsOrPluginFiles() throws {
        let site = TVBoxSite(key: "sibling", name: "测试", type: 3, api: "csp_Local")
        let config = TVBoxConfig(spider: "https://example.invalid/test.jar", sites: [site])
        let runtime = RepoRuntime(repo, "offline", config, trusted: true, allowPrivate: false)
        LocalJarAuthorization.setAllowed(true, for: repo, config: config)
        defer { LocalJarAuthorization.setAllowed(false, for: repo, config: config) }
        var requests = [[String: Any]]()
        var last = [String: String]()
        let host = LocalJarHost(directory: folder, vault: vault) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            requests.append(input)
            if let path = input["cloudAccounts"] as? String {
                last = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            }
            return #"{"result":{"list":[]}}"#
        }
        let spider = try XCTUnwrap(try host.spider(site: site, jar: config.spider, repo: runtime,
                                    http: JarFixture.Stub { _ in JarFixture.jar() }, uid: site.key, port: { 9978 }) as? LocalJarSpider)
        try spider.start(ext: "offline")
        let archive = try XCTUnwrap(requests.first?["jar"] as? String)
        let group = Scope(repoID: repo, jar: URL(fileURLWithPath: archive).deletingPathExtension().lastPathComponent)
        for drive in [Drive.uc, .baidu] {
            try vault.save(account(drive), for: group, expected: vault.version(group))
        }
        _ = try spider.homeContent(filter: true)
        let before = try XCTUnwrap(requests.last)
        let changed = try XCTUnwrap(JarDriveLogin(drive: .uc, fields: ["ucCookie": "__pus=replaced"]))
        try vault.save(changed, for: group, expected: vault.version(group))
        XCTAssertThrowsError(try spider.window(["kind": "poll"]))
        _ = try spider.homeContent(filter: true)
        let after = try XCTUnwrap(requests.last)
        for key in ["runtime", "session", "cache", "runtimeCache"] {
            XCTAssertNotEqual(before[key] as? String, after[key] as? String)
        }
        XCTAssertEqual(before["conversionCache"] as? String, after["conversionCache"] as? String)
        XCTAssertEqual(last, ["ucCookie": "__pus=replaced", "baiduCookie": "BDUSS=fixtureBD"])
        try vault.logout(group, drive: .uc)
        XCTAssertThrowsError(try spider.homeContent(filter: true))
    }
}
