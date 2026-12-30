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

/// One item per drive, subscription and verified archive. The worker reads credentials
/// only after checking the process-local JAR grant. UI queries use attributes only.
final class JarQuarkVault {
    typealias Drive = JarLoginPrompt.Drive

    struct Scope: Hashable {
        let repoID: String
        let jar: String
        // Only storage keys vary by drive. The host imports all drives into a
        // single native session, so version and profile remain shared.
        private(set) var drive: Drive = .quark

        init(repoID: String, jar: String) {
            self.repoID = repoID
            self.jar = jar
        }

        fileprivate func item(_ drive: Drive) -> Scope {
            var key = self
            key.drive = drive
            return key
        }

        var runtime: String { LocalJarAuthorization.digest(repoID + ":" + jar + ".jar") }
        static func service(_ repoID: String, drive: Drive = .quark) -> String {
            // Keep the original tvbox.quark.v1 service and account unchanged.
            "tvbox.\(drive.rawValue).v1." + LocalJarAuthorization.digest(repoID)
        }
        var service: String { Self.service(repoID, drive: drive) }
        var resetKey: String { "tvbox.quark.profile." + runtime }
    }

    struct Version: Equatable {
        let profile: String
        var revision = 0
    }

    struct Entry: Identifiable {
        let jar: String
        let drive: Drive
        let expired: Bool
        let version: Version
        var id: String { drive.rawValue + ":" + jar }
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
            guard status == errSecSuccess else { throw TVBoxError("暂时无法访问网盘登录凭证，请解锁后重试") }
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
    private var revocations = [Scope: UUID]()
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

    // A credential refresh may recreate a site. Explicit logout/removal must
    // permanently retire all the spiders opened before that action.
    func revocation(_ scope: Scope) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return revocations[scope]
    }

    func entries(_ repoID: String) throws -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return try Drive.allCases.flatMap { drive in
            try storage.jars(Scope.service(repoID, drive: drive)).sorted().map { jar in
                let scope = Scope(repoID: repoID, jar: jar)
                let item = scope.item(drive)
                missing.remove(item)
                return Entry(jar: jar, drive: drive, expired: challenged.contains(item), version: current(scope))
            }
        }
    }

    func save(_ login: JarQuarkLogin, for scope: Scope, expected: Version) throws {
        let fields = ["quarkCookie": login.quarkCookie, "quarkServiceTicket": login.quarkServiceTicket]
        guard let account = JarDriveLogin(drive: .quark, fields: fields) else {
            throw TVBoxError("夸克登录凭证不完整")
        }
        try save(account, for: scope, expected: expected)
    }

    /// Another login or an explicit logout wins over late QR replies.
    func save(_ login: JarDriveLogin, for scope: Scope, expected: Version) throws {
        lock.lock(); defer { lock.unlock() }
        guard current(scope) == expected else { throw CancellationError() }
        let item = scope.item(login.drive)
        let previous = try read(item)
        let replacing = previous.map { decode($0, drive: login.drive) != login } ?? false
        let data = try JSONEncoder().encode(login.fields)
        try storage.write(data, to: item)
        missing.remove(item)
        // Invalidate old sessions even if the device locks during read-back.
        // Without a stable account ID, changed credentials may be a new user.
        if replacing { rotate(scope) }
        else { versions[scope]?.revision += 1 }
        guard try storage.read(item) == data else { throw TVBoxError("无法确认\(login.drive.title)登录凭证已保存") }
        challenged.remove(item)
    }

    /// An incompatible spider asking for a new scan must not erase an account
    /// that is still working in the other sites. Do not infer expiry from a timeout.
    func challenge(_ scope: Scope, expected: Version, drive: Drive = .quark) {
        lock.lock(); defer { lock.unlock() }
        if current(scope) == expected { challenged.insert(scope.item(drive)) }
    }

    func logout(_ scope: Scope, drive: Drive = .quark, expected: Version? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        if let expected, current(scope) != expected { throw CancellationError() }
        try remove(scope.item(drive))
        revocations[scope] = UUID()
        rotate(scope)
    }

    /// Invalidate pending logins, including ones without a saved item, and
    /// remove all drives before the same subscription can be imported again.
    func forget(_ repoID: String) {
        lock.lock(); defer { lock.unlock() }
        let known = versions.keys.filter { $0.repoID == repoID }
        var affected = Set<Scope>()
        for drive in Drive.allCases {
            let saved = (try? storage.jars(Scope.service(repoID, drive: drive))) ?? []
            var scopes = Set(saved.map { Scope(repoID: repoID, jar: $0) })
            scopes.formUnion(known.filter { !missing.contains($0.item(drive)) })
            for scope in scopes { try? remove(scope.item(drive)) }
            affected.formUnion(scopes)
        }
        for scope in known { revocations[scope] = UUID() }
        for scope in affected { rotate(scope) }
        for scope in known where !affected.contains(scope) { versions[scope]?.revision += 1 }
    }

    private func remove(_ item: Scope) throws {
        try storage.remove(item)
        missing.insert(item)
        challenged.remove(item)
    }

    private func rotate(_ scope: Scope) {
        let version = Version(profile: UUID().uuidString)
        // Native sessions can hold credentials independently of Keychain.
        defaults.set(version.profile, forKey: scope.resetKey)
        versions[scope] = version
    }

    // Cache misses only. A hot request reads just the saved services without
    // retaining decrypted cookies or tokens between calls.
    private func read(_ item: Scope) throws -> Data? {
        if missing.contains(item) { return nil }
        guard let data = try storage.read(item) else {
            missing.insert(item)
            return nil
        }
        return data
    }

    private func decode(_ data: Data, drive: Drive) -> JarDriveLogin? {
        guard let fields = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return JarDriveLogin(drive: drive, fields: fields)
    }

    private func payload(_ scope: Scope, expected: Version) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard current(scope) == expected else { throw CancellationError() }
        var fields = [String: String]()
        for drive in Drive.allCases {
            let item = scope.item(drive)
            guard let data = try read(item) else { continue }
            guard let login = decode(data, drive: drive) else {
                challenged.insert(item)
                continue
            }
            fields.merge(login.fields) { original, _ in original }
        }
        return fields.isEmpty ? nil : try JSONEncoder().encode(fields)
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
            throw TVBoxError("无法向站点提供网盘登录信息，请解锁后重试")
        }
        guard self.version(scope) == version else { throw CancellationError() }
        return try run(file.path)
    }
}
