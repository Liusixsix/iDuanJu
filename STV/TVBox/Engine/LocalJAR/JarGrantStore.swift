import Foundation
import Darwin

extension Notification.Name {
    static let localJarGrantInvalidated = Notification.Name("stv.tvbox.jar.grantInvalidated")
}

/// Only the explicit "remember" decision crosses launches. Outside the TVBox
/// backup tree, excluded from device backups. No URLs, titles or credentials.
final class JarGrantStore {
    private struct Record: Codable {
        var signature: String
        var pins: [String: String]
    }
    private final class Grant {
        var record: Record
        var file: FileHandle?
        var active = 0
        init(_ record: Record) { self.record = record }
    }

    private let lock = NSLock()
    private let root: URL
    private let invalidated: (String) -> Void
    private var grants = [String: Grant]()
    private var inspected = Set<String>()
    private var suspended = Set<String>()

    init(root: URL, invalidated: @escaping (String) -> Void = { _ in }) {
        self.root = root
        self.invalidated = invalidated
    }

    private func url(_ id: String) -> URL {
        root.appendingPathComponent(LocalJarAuthorization.digest(id) + ".grant")
    }

    // Byte zero is an in-flight flag. A single small positional write on the
    // first entry / last exit handles overlapping calls without rewriting JSON
    // on every segment. An interrupted operation leaves a nonzero byte.
    private func mark(_ grant: Grant, busy: Bool) throws {
        guard let file = grant.file else { return }
        var byte: UInt8 = busy ? 1 : 0
        guard pwrite(file.fileDescriptor, &byte, 1, 0) == 1 else {
            throw TVBoxError("无法记录 JAR 运行状态，请重新授权")
        }
    }

    private func save(_ grant: Grant, id: String) throws {
        var folder = root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        var bytes = Data([grant.active > 0 ? 1 : 0])
        bytes.append(try JSONEncoder().encode(grant.record))
        let target = url(id)
        try bytes.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        grant.file = try FileHandle(forUpdating: target)
    }

    // Read once per subscription, without touching the VM or any spider.
    private func lookup(_ id: String) -> Grant? {
        if inspected.insert(id).inserted {
            let file = url(id)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            guard let bytes = try? Data(contentsOf: file), bytes.first == 0,
                  let record = try? JSONDecoder().decode(Record.self, from: bytes.dropFirst()),
                  !record.signature.isEmpty, let handle = try? FileHandle(forUpdating: file) else {
                suspended.insert(id)
                return nil
            }
            let grant = Grant(record)
            grant.file = handle
            grants[id] = grant
        }
        return grants[id]
    }

    private func clear(_ id: String, pause: Bool) {
        inspected.insert(id)
        if let old = grants.removeValue(forKey: id) { try? mark(old, busy: true) }
        try? FileManager.default.removeItem(at: url(id))
        if pause { suspended.insert(id) } else { suspended.remove(id) }
    }

    func set(_ id: String, signature: String?, remember: Bool) {
        lock.lock(); defer { lock.unlock() }
        clear(id, pause: false)
        guard let signature, !signature.isEmpty else { return }
        let grant = Grant(Record(signature: signature, pins: [:]))
        if remember {
            do { try save(grant, id: id) }
            catch { clear(id, pause: true); invalidated(id); return }
        }
        grants[id] = grant
    }

    func allowed(_ id: String, signature: String, remembered: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let grant = lookup(id), grant.record.signature == signature else { return false }
        return !remembered || grant.file != nil
    }

    func requiresConfirmation(_ id: String, signature: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let grant = lookup(id) { return grant.record.signature != signature }
        return suspended.contains(id)
    }

    /// Call only after a complete read. A revoked/deleted or replaced
    /// subscription must not regain a previous grant by reverting its config.
    func reconcile(_ trusted: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        for (id, grant) in grants where trusted[id] != grant.record.signature { clear(id, pause: false) }
        var keep = Set<String>()
        for (id, signature) in trusted {
            if let grant = lookup(id), grant.record.signature != signature { clear(id, pause: false) }
            keep.insert(url(id).lastPathComponent)
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            where name.hasSuffix(".grant") && !keep.contains(name) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    private func require(_ id: String, _ signature: String) throws -> Grant {
        guard !signature.isEmpty, let grant = lookup(id), grant.record.signature == signature else {
            throw TVBoxError("请先信任当前配置并允许本机运行 JAR")
        }
        return grant
    }

    // JarArchive supplies the actual SHA-256 filename after validating bytes,
    // including local imports and cached downloads without a declared MD5.
    func verify(_ id: String, signature: String, key: String, filename: String?) throws {
        lock.lock(); defer { lock.unlock() }
        let grant = try require(id, signature)
        guard let filename else { return }
        if let pin = grant.record.pins[key] {
            guard pin == filename else {
                clear(id, pause: true)
                invalidated(id)
                throw TVBoxError("JAR 文件已变更，请核实来源后重新授权")
            }
        } else {
            grant.record.pins[key] = filename
            if grant.file != nil {
                do { try save(grant, id: id) }
                catch {
                    clear(id, pause: true)
                    invalidated(id)
                    throw TVBoxError("无法保存 JAR 文件校验信息，请重新授权")
                }
            }
        }
    }

    /// Returned closure is paired with defer at the native boundary, never
    /// around a download, queue wait or playback of an extracted HTTPS stream.
    func enter(_ id: String, signature: String) throws -> (Bool) -> Void {
        lock.lock(); defer { lock.unlock() }
        let grant = try require(id, signature)
        guard grant.file != nil else { return { _ in } }
        if grant.active == 0 {
            do { try mark(grant, busy: true) }
            catch { clear(id, pause: true); invalidated(id); throw error }
        }
        grant.active += 1
        return { [weak self] failedStartup in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.grants[id] === grant, grant.active > 0 else { return }
            grant.active -= 1
            if failedStartup || (grant.active == 0 && (try? self.mark(grant, busy: false)) == nil) {
                self.clear(id, pause: true)
                self.invalidated(id)
            }
        }
    }
}
