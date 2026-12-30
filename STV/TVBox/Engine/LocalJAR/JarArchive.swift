import Foundation
import CryptoKit
import zlib

/// The caller checks repository trust and passes config.jarOf(site) on the spider thread.
/// Only TVBoxHttp may open source addresses, including files in the TVBox import folder.
final class JarArchive {
    private let directory: URL
    private let condition = NSCondition()
    private var loading = Set<String>()
    private var jobs: [Job] = []
    // Only ZIP validation is reusable. This never grants access to a source or
    // substitutes for reading a new import through its own scoped transport.
    private var validatedImports: [String] = [] // protected by condition
    private static let maxBytes = NetRequest.defaultMaxBytes
    private static let freshness: TimeInterval = 30 * 60

    init(directory: URL) { self.directory = directory }

    var waiterCount: Int {
        condition.lock(); defer { condition.unlock() }
        return jobs.count - loading.count
    }

    private final class Job {
        let ref: SpiderRef
        let http: TVBoxHttp
        let tag: AnyObject
        let deadline: DispatchTime
        var cancelled = false // protected by condition
        var sharedMD5: String? // protected by condition

        init(_ ref: SpiderRef, _ http: TVBoxHttp, _ tag: AnyObject, _ timeoutMs: Int) {
            self.ref = ref
            self.http = http
            self.tag = tag
            deadline = .now() + .milliseconds(min(60_000, max(0, timeoutMs)))
        }

        // TVBoxEngine.http creates a separate immutable scope per subscription
        // and policy. Opaque URL bytes must also match, even for Unicode aliases.
        func matches(_ other: Job) -> Bool {
            http === other.http && ref.url.utf8.elementsEqual(other.ref.url.utf8)
                && ref.md5.utf8.elementsEqual(other.ref.md5.utf8)
        }
    }

    /// Also wakes a spider waiting for another site to finish the same download.
    func cancel(tag: AnyObject) {
        condition.lock()
        let active = jobs.filter { $0.tag === tag }
        for job in active { job.cancelled = true }
        condition.broadcast()
        condition.unlock()
        for job in active { job.http.cancel(tag) }
    }

    private func remaining(_ job: Job) throws -> Int {
        try Task.checkCancellation()
        condition.lock()
        let cancelled = job.cancelled
        condition.unlock()
        if cancelled { throw CancellationError() }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < job.deadline.uptimeNanoseconds else { throw URLError(.timedOut) }
        return Int((job.deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
    }

    func resolve(_ raw: String, http: TVBoxHttp, tag: AnyObject, timeoutMs: Int) throws -> URL {
        try resolvePlugin(raw, http: http, tag: tag, timeoutMs: timeoutMs).file
    }

    struct Plugin {
        let file: URL
        let sharedRuntime: Bool

        init(_ file: URL, verified bytes: Data) {
            self.file = file
            // Match InProcessHost.shareable using only the already-read ZIP directory.
            // A marker in a comment may conservatively count as a private session.
            sharedRuntime = bytes.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                guard let directory = JarArchive.zipDirectory(b) else { return false }
                let names = (bytes.startIndex + directory.start)..<(bytes.startIndex + directory.end)
                return ["assets/ftyguard_v8.so", "assets/ftyguard-v8.so"].allSatisfy {
                    bytes.range(of: Data($0.utf8), in: names) == nil
                }
            }
        }
    }

    func resolvePlugin(_ raw: String, http: TVBoxHttp, tag: AnyObject, timeoutMs: Int,
                       onResolve: () throws -> Void = {}) throws -> Plugin {
        let ref = SpiderRef.parse(raw)
        guard !ref.isEmpty else { throw TVBoxError("配置没有给出 JAR 地址") }
        guard !ref.image else { throw TVBoxError("本机只支持普通 JAR 文件") }
        try Self.checkAddress(ref.url, http)
        if TVBoxUrl.isHttp(ref.md5) { try Self.checkAddress(ref.md5, http) }
        let job = Job(ref, http, tag, timeoutMs)
        condition.lock()
        jobs.append(job)
        var owner = false
        var verifiedMD5: String?
        defer {
            condition.lock()
            jobs.removeAll { $0 === job }
            // Hand off only a successful, newly fetched remote digest to current
            // waiters. Never extend it to later requests via a second handoff.
            if let verifiedMD5, !job.cancelled, !Task.isCancelled {
                for waiting in jobs where waiting.matches(job) { waiting.sharedMD5 = verifiedMD5 }
            }
            if owner { loading.remove(ref.url); condition.broadcast() }
            condition.unlock()
        }
        while loading.contains(ref.url) && !job.cancelled && !Task.isCancelled && DispatchTime.now() < job.deadline {
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        owner = loading.insert(ref.url).inserted
        let sharedMD5 = job.sharedMD5
        condition.unlock()
        _ = try remaining(job)

        try onResolve()
        let expected = try sharedMD5 ?? fingerprint(ref, job)
        let plugin = try resolveFile(ref, expected, job)
        if sharedMD5 == nil, TVBoxUrl.isHttp(ref.url), TVBoxUrl.isHttp(ref.md5) {
            verifiedMD5 = expected
        }
        return plugin
    }

    private func resolveFile(_ ref: SpiderRef, _ expected: String, _ job: Job) throws -> Plugin {
        let http = job.http
        let local = TVBoxUrl.isLocal(ref.url)
        let index = local ? nil : try cacheIndex(ref.url, expected, http)
        var download: NetResponse?
        if let index, let entry = Entry(index) {
            if entry.fresh {
                if let hit = cached(entry.hash, expected) {
                    _ = try remaining(job)
                    return hit
                }
            } else if let tag = entry.etag, Self.canRevalidate(http) {
                let response = try fetch(ref.url, limit: Self.maxBytes, job, etag: tag)
                if response.code == 304, response.url == ref.url,
                   response.header("ETag").map({ $0 == tag }) ?? true,
                   let hit = cached(entry.hash, expected) {
                    // The server only confirmed the version. Trust the file only after
                    // rechecking its contents, even if the index was originally fresh.
                    _ = try remaining(job)
                    entry.write(to: index)
                    return hit
                }
                if response.ok { download = response }
            }
        }
        let response = try download ?? fetch(ref.url, limit: Self.maxBytes, job)
        let bytes = response.body
        if !expected.isEmpty && Self.md5(bytes) != expected { throw TVBoxError("JAR 的 MD5 与配置不符，请更新配置") }
        let hash = Self.digest(bytes)
        let file = directory.appendingPathComponent(hash + ".jar")
        _ = try remaining(job)
        if local, try matchesValidatedImport(hash, file, bytes, job) {
            _ = try remaining(job)
            return Plugin(file, verified: bytes)
        }
        try Self.validate(bytes) { _ = try self.remaining(job) }
        _ = try remaining(job)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
        } catch { throw TVBoxIOError("JAR 缓存写入失败，请检查剩余空间") }
        _ = try remaining(job)
        // Publish the index only after the immutable, validated archive is available.
        if let index {
            // Bind a validator to its original endpoint and policy, never a redirect target.
            let tag = response.code == 200 && response.url == ref.url ? response.header("ETag") : nil
            Entry(hash: hash, etag: tag).write(to: index)
        } else {
            condition.lock()
            validatedImports.removeAll { $0 == hash }
            validatedImports.append(hash)
            if validatedImports.count > 16 { validatedImports.removeFirst() }
            condition.unlock()
        }
        return Plugin(file, verified: bytes)
    }

    /// A trusted digest alone says nothing about the current cache file. Compare
    /// it in bounded chunks before skipping inflation, CRC checks and replacement.
    private func matchesValidatedImport(_ hash: String, _ file: URL, _ bytes: Data, _ job: Job) throws -> Bool {
        condition.lock()
        let known = validatedImports.contains(hash)
        condition.unlock()
        guard known else { return false }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var original = stat()
        guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
              original.st_size == bytes.count else { return false }
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            _ = try remaining(job)
            guard let part = try? handle.read(upToCount: min(256 * 1024, bytes.endIndex - offset)),
                  !part.isEmpty, bytes[offset..<(offset + part.count)] == part else { return false }
            offset += part.count
        }
        var current = stat()
        return lstat(file.path, &current) == 0 && current.st_dev == original.st_dev &&
            current.st_ino == original.st_ino && current.st_size == original.st_size
    }

    private static func checkAddress(_ address: String, _ http: TVBoxHttp) throws {
        if TVBoxUrl.isLocal(address) { return }
        guard let t = TVBoxUrl.target(address), t.user == nil, t.password == nil else {
            throw TVBoxError("请使用 HTTP(S) 地址或已导入的本地 JAR 文件")
        }
        if let scope = http as? TVBoxNet.Scope { try scope.check(address) }
    }

    private static func canRevalidate(_ http: TVBoxHttp) -> Bool {
        // Subscription headers override request headers. Never treat a 304
        // produced by someone else's condition as proof for our cached file.
        guard let rules = (http as? TVBoxNet.Scope)?.rules else { return true }
        return !rules.headers.contains { rule in
            rule.headers.keys.contains { $0.trimmed.lowercased().hasPrefix("if-") }
        }
    }

    private func fetch(_ address: String, limit: Int, _ job: Job, etag: String? = nil) throws -> NetResponse {
        var request = NetRequest(url: address, timeoutMs: try remaining(job), maxBytes: limit, tag: job.tag, loopback: false)
        if let etag {
            request.headers["If-None-Match"] = etag
            request.redirect = false
        }
        let reply: NetResponse
        do { reply = try job.http.execute(request) }
        catch let e as URLError where e.code == .cancelled { throw CancellationError() }
        _ = try remaining(job)
        // If the endpoint moved or rejects the condition, retry without the tag
        // under the same deadline and redirect policy as a normal download.
        guard reply.ok || (etag != nil && [301, 302, 303, 304, 307, 308, 400, 412].contains(reply.code)) else {
            throw TVBoxIOError("获取 JAR 或校验值失败，HTTP \(reply.code)")
        }
        guard reply.body.count <= limit else { throw TVBoxError("JAR 或校验文件过大，超过 \(limit / 1024) KB") }
        return reply
    }

    /// MD5 is the legacy TVBox integrity check, never a substitute for trust.
    private func fingerprint(_ ref: SpiderRef, _ job: Job) throws -> String {
        var value = ref.md5
        if value.isEmpty { return "" }
        if TVBoxUrl.isHttp(value) {
            let body = try fetch(value, limit: 4096, job).body
            let text = String(decoding: body, as: UTF8.self).withoutBOM
            value = text.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
        }
        guard value.utf8.count == 32, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TVBoxError("JAR 的 MD5 格式无效")
        }
        return value
    }

    private static func md5(_ data: Data) -> String { Bytes.hex(Array(Insecure.MD5.hash(data: data))) }
    private static func digest(_ data: Data) -> String { Bytes.hex(Array(SHA256.hash(data: data))) }

    /// Never share a URL index across scopes with different host, header or LAN policies.
    private func cacheIndex(_ url: String, _ expected: String, _ http: TVBoxHttp) throws -> URL {
        let rules = (http as? TVBoxNet.Scope)?.rules ?? NetRules()
        let headers: [[Any]] = rules.headers.map { [$0.host, $0.headers] }
        let fields: [Any] = [url, expected, rules.allowPrivate, rules.httpsOnly, rules.hosts, headers]
        let key = Self.digest(try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
        return directory.appendingPathComponent(key + ".index")
    }

    /// First line stays compatible with existing hash-only indexes. Accept one
    /// bounded HTTP entity tag, never a wildcard, a list or a header delimiter.
    private struct Entry {
        let hash: String
        let etag: String?
        let fresh: Bool

        init(hash: String, etag: String?, fresh: Bool = true) {
            self.hash = hash
            self.fresh = fresh
            self.etag = etag.flatMap { value in
                let text = value.hasPrefix("W/") ? value.dropFirst(2) : value[...]
                guard value.utf8.count <= 256, text.utf8.count > 2, text.first == "\"", text.last == "\"",
                      text.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) }) else { return nil }
                return value
            }
        }

        init?(_ index: URL) {
            guard let info = try? index.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  info.isRegularFile == true, (64...321).contains(info.fileSize ?? 0), let date = info.contentModificationDate,
                  let text = try? String(contentsOf: index, encoding: .ascii) else { return nil }
            let parts = text.components(separatedBy: "\n")
            guard parts.count <= 2, let hash = parts.first, hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit) else { return nil }
            self.init(hash: hash, etag: parts.count == 2 ? parts[1] : nil, fresh: (0..<JarArchive.freshness).contains(-date.timeIntervalSinceNow))
        }

        func write(to index: URL) {
            let text = hash + (etag.map { "\n" + $0 } ?? "")
            try? Data(text.utf8).write(to: index, options: .atomic)
        }
    }

    private func cached(_ hash: String, _ expected: String) -> Plugin? {
        let file = directory.appendingPathComponent(hash + ".jar")
        guard let attrs = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              attrs.isRegularFile == true, let size = attrs.fileSize, size <= Self.maxBytes,
              let bytes = try? Data(contentsOf: file), Self.digest(bytes) == hash,
              expected.isEmpty || Self.md5(bytes) == expected else { return nil }
        return Plugin(file, verified: bytes)
    }

    private static func zipDirectory(_ b: UnsafeRawBufferPointer) -> (start: Int, end: Int, count: Int)? {
        guard b.count >= 22 else { return nil }
        func u16(_ offset: Int) -> Int { Int(b[offset]) | (Int(b[offset + 1]) << 8) }
        func u32(_ offset: Int) -> Int { u16(offset) | (u16(offset + 2) << 16) }
        let range = stride(from: b.count - 22, through: max(0, b.count - 65_557), by: -1)
        guard let end = range.first(where: { u32($0) == 0x06054b50 && $0 + 22 + u16($0 + 20) == b.count }) else { return nil }
        let count = u16(end + 10), start = u32(end + 16)
        guard u32(end + 4) == 0, count == u16(end + 8), (1...32_768).contains(count),
              start + u32(end + 12) == end else { return nil }
        return (start, end, count)
    }

    /// Read an ordinary, single-disk ZIP in memory. Never unpack entries onto the filesystem.
    /// Bound both advertised and actual output and check entry CRCs before passing a file to a runtime.
    private static func validate(_ data: Data, check: () throws -> Void) throws {
        let bad = TVBoxError("JAR 文件格式无效或内容不完整")
        guard data.starts(with: [0x50, 0x4b, 3, 4]), data.count >= 22 else { throw bad }
        try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            func u16(_ offset: Int) -> Int { Int(b[offset]) | (Int(b[offset + 1]) << 8) }
            func u32(_ offset: Int) -> Int { u16(offset) | (u16(offset + 2) << 16) }
            guard let (start, end, count) = zipDirectory(b) else { throw bad }
            var offset = start, expanded = 0, found = false
            var seen = Set<String>()
            for _ in 0..<count {
                try check()
                guard offset + 46 <= end, u32(offset) == 0x02014b50 else { throw bad }
                let flags = u16(offset + 8), method = u16(offset + 10), crc = u32(offset + 16)
                let packed = u32(offset + 20), size = u32(offset + 24), length = u16(offset + 28)
                let next = offset + 46 + length + u16(offset + 30) + u16(offset + 32)
                let local = u32(offset + 42)
                expanded += size
                guard size <= 32 << 20, expanded <= 80 << 20 else { throw TVBoxError("JAR 展开后超过大小限制") }
                guard next <= end, length > 0, flags & 1 == 0, method == 0 || method == 8, u16(offset + 34) == 0,
                      local + 30 <= start, u32(local) == 0x04034b50, u16(local + 6) == flags,
                      u16(local + 8) == method, u16(local + 26) == length else { throw bad }
                let payload = local + 30 + length + u16(local + 28)
                let filename = b[(offset + 46)..<(offset + 46 + length)]
                guard payload + packed <= start, filename.elementsEqual(b[(local + 30)..<(local + 30 + length)]),
                      let name = String(bytes: filename, encoding: .utf8), !name.hasPrefix("/"),
                      !name.contains("\\"), !name.contains("\0"), !name.split(separator: "/").contains(".."),
                      seen.insert(name).inserted else { throw bad }
                if flags & 8 == 0 {
                    guard u32(local + 14) == crc, u32(local + 18) == packed, u32(local + 22) == size else { throw bad }
                }
                let bytes = Data(b[payload..<(payload + packed)])
                let body = method == 8 ? try HostCrypto.inflate(bytes, "raw", limit: size) : bytes
                guard body.count == size, body.withUnsafeBytes({ (p: UnsafeRawBufferPointer) in
                    Int(zlib.crc32(0, p.bindMemory(to: Bytef.self).baseAddress, uInt(p.count))) == crc
                }) else { throw bad }
                if name.hasSuffix(".class") && body.starts(with: [0xca, 0xfe, 0xba, 0xbe]) { found = true }
                if name == "classes.dex" && body.starts(with: [0x64, 0x65, 0x78, 0x0a]) { found = true }
                offset = next
            }
            guard offset == end else { throw bad }
            guard found else { throw TVBoxError("JAR 内没有找到 Java 类或 classes.dex") }
        }
    }
}
