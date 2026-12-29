import Foundation
import Security

/// The only fields that the embedded host can export and import for Quark.
/// Neither the QR token nor plugin preferences are part of this record.
struct JarQuarkLogin: Codable, Equatable {
    let quarkCookie: String
    let quarkServiceTicket: String

    init?(_ cookie: String?, _ ticket: String?) {
        func valid(_ value: String?) -> Bool {
            guard let value, !value.trimmed.isEmpty, value.utf8.count <= 32 * 1024,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            return true
        }
        guard let cookie, let ticket, valid(cookie), valid(ticket) else { return nil }
        quarkCookie = cookie
        quarkServiceTicket = ticket
    }
}

/// One item per subscription and verified archive. The worker reads credentials
/// only after checking the process-local JAR grant. UI queries use attributes only.
final class JarQuarkVault {
    struct Scope: Hashable {
        let repoID: String
        let jar: String
        var runtime: String { LocalJarAuthorization.digest(repoID + ":" + jar + ".jar") }
        static func service(_ repoID: String) -> String { "tvbox.quark.v1." + LocalJarAuthorization.digest(repoID) }
        var service: String { Self.service(repoID) }
        var resetKey: String { "tvbox.quark.profile." + runtime }
    }

    struct Version: Equatable {
        let profile: String
        var revision = 0
    }

    struct Entry: Identifiable {
        let id: String
        let expired: Bool
    }

    protocol Storage {
        func read(_ scope: Scope) throws -> Data?
        func write(_ data: Data, to scope: Scope) throws
        func remove(_ scope: Scope) throws
        func jars(_ service: String) throws -> [String]
    }

    struct Device: Storage {
        struct MissingEntitlement: Error {}

        private func query(_ service: String, jar: String? = nil) -> [String: Any] {
            var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
            q[kSecAttrAccount as String] = jar
            return q
        }

        private func check(_ status: OSStatus) throws {
            if status == errSecMissingEntitlement { throw MissingEntitlement() }
            guard status == errSecSuccess else { throw TVBoxError("暂时无法访问夸克登录凭证，请解锁后重试") }
        }

        func jars(_ service: String) throws -> [String] {
            var q = query(service)
            q[kSecMatchLimit as String] = kSecMatchLimitAll
            q[kSecReturnAttributes as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            if status == errSecItemNotFound { return [] }
            try check(status)
            return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        }

        func read(_ scope: Scope) throws -> Data? {
            var q = query(scope.service, jar: scope.jar)
            q[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            try check(status)
            return result as? Data
        }

        func write(_ data: Data, to scope: Scope) throws {
            var q = query(scope.service, jar: scope.jar)
            let update = [kSecValueData as String: data]
            let status = SecItemUpdate(q as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                q[kSecValueData as String] = data
                q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                try check(SecItemAdd(q as CFDictionary, nil))
            } else {
                try check(status)
            }
        }

        func remove(_ scope: Scope) throws {
            let status = SecItemDelete(query(scope.service, jar: scope.jar) as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    static let shared = JarQuarkVault()
    private let storage: Storage
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var versions = [Scope: Version]()
    private var challenged = Set<Scope>()
    private var missing = Set<Scope>()

    init(storage: Storage = Device(), defaults: UserDefaults = .standard) {
        self.storage = storage
        self.defaults = defaults
        _ = Self.transfers
    }

    private func current(_ scope: Scope) -> Version {
        if let version = versions[scope] { return version }
        let reset = defaults.string(forKey: scope.resetKey).flatMap { UUID(uuidString: $0) }
        let version = Version(profile: reset?.uuidString ?? "")
        versions[scope] = version
        return version
    }

    func version(_ scope: Scope) -> Version {
        lock.lock(); defer { lock.unlock() }
        return current(scope)
    }

    func entries(_ repoID: String) throws -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return try storage.jars(Scope.service(repoID)).sorted().map {
            Entry(id: $0, expired: challenged.contains(Scope(repoID: repoID, jar: $0)))
        }
    }

    /// Another login or an explicit logout wins over late QR replies.
    func save(_ login: JarQuarkLogin, for scope: Scope, expected: Version) throws {
        lock.lock(); defer { lock.unlock() }
        guard current(scope) == expected else { throw CancellationError() }
        let data = try JSONEncoder().encode(login)
        try storage.write(data, to: scope)
        missing.remove(scope)
        guard try storage.read(scope) == data else { throw TVBoxError("无法确认夸克登录凭证已保存") }
        challenged.remove(scope)
        versions[scope]?.revision += 1
    }

    /// One incompatible spider asking for a new scan must not erase an account
    /// that is still working in the other sites. Do not infer expiry from a timeout.
    func challenge(_ scope: Scope, expected: Version) {
        lock.lock(); defer { lock.unlock() }
        if current(scope) == expected { challenged.insert(scope) }
    }

    func logout(_ scope: Scope) throws {
        lock.lock(); defer { lock.unlock() }
        try reset(scope)
    }

    /// Removing a subscription must not silently restore an account when
    /// the same URL is imported again. This runs on the TVBox disk queue.
    func forget(_ repoID: String) {
        lock.lock(); defer { lock.unlock() }
        let saved = (try? storage.jars(Scope.service(repoID))) ?? []
        var scopes = Set(saved.map { Scope(repoID: repoID, jar: $0) })
        scopes.formUnion(versions.keys.filter { $0.repoID == repoID && !missing.contains($0) })
        for scope in scopes { try? reset(scope) }
        // Expire the token of an in-flight first login, even with no saved item.
        for scope in versions.keys.filter({ $0.repoID == repoID }) { versions[scope]?.revision += 1 }
    }

    private func reset(_ scope: Scope) throws {
        try storage.remove(scope)
        let version = Version(profile: UUID().uuidString)
        // Native sessions can hold credentials independently of Keychain. Rotate
        // their identity and profile even if an old JNI call finishes after logout.
        defaults.set(version.profile, forKey: scope.resetKey)
        versions[scope] = version
        missing.insert(scope)
        challenged.remove(scope)
    }

    private func payload(_ scope: Scope, expected: Version) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard current(scope) == expected else { throw CancellationError() }
        if missing.contains(scope) { return nil }
        guard let data = try storage.read(scope) else {
            missing.insert(scope)
            return nil
        }
        return data
    }

    /// JavaHost accepts a path, not inline JSON, and may recreate a session
    /// during any call. Keep the protected transfer file only for that call.
    private static let transfers: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tvbox-quark-v1", isDirectory: true)
        // A previous process might have been killed while the host was reading.
        try? FileManager.default.removeItem(at: root)
        return root
    }()

    func withAccount<T>(_ scope: Scope, version: Version, _ run: (String?) throws -> T) throws -> T {
        let data: Data?
        do { data = try payload(scope, expected: version) }
        // Unsigned simulator builds have no account access. Other failures
        // (including a locked device) must not open a new anonymous session.
        catch is Device.MissingEntitlement { data = nil }
        guard let data else { return try run(nil) }
        let directory = Self.transfers.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = directory.appendingPathComponent("account.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            throw TVBoxError("无法向站点提供夸克登录信息，请解锁后重试")
        }
        return try run(file.path)
    }
}
