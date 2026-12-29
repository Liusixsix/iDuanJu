import XCTest
import zlib
@testable import STV

final class JarArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("jar-test-" + UUID().uuidString)
    private let address = "https://jar.example/tv.jar"
    private let tag = NSObject()
    private var cache: URL { root.appendingPathComponent("cache") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testSiteJarWinsAndPinnedCacheIsRechecked() throws {
        let data = JarFixture.jar()
        let md5 = Bytes.hex(Bytes.md5(Array(data))).uppercased()
        let text = #"{"spider":"./fallback.jar","sites":[{"key":"a","type":3,"api":"csp_A","jar":"./tv.jar;md5;\#(md5)"},{"key":"b","type":3,"api":"csp_B"}]}"#
        guard case .config(let c) = try TVBoxConfig.parse(text, "https://jar.example/c.json") else { return XCTFail() }
        let raw = c.jarOf(c.sites[0])
        XCTAssertEqual(c.jarOf(c.sites[1]), "https://jar.example/fallback.jar")
        let http = JarFixture.Stub { _ in data }
        let archive = JarArchive(directory: cache)
        let file = try archive.resolve(raw, http: http, tag: tag, timeoutMs: 1200)
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(file.pathExtension, "jar")
        XCTAssertEqual(try JarArchive(directory: cache).resolve(raw, http: http, tag: tag, timeoutMs: 1200), file)
        XCTAssertEqual(http.requests.map(\.url), [address])
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertTrue(request.tag === tag)
        XCTAssertFalse(request.loopback)
        XCTAssertTrue((1...1200).contains(request.timeoutMs))
        XCTAssertEqual(request.maxBytes, NetRequest.defaultMaxBytes)
        try Data("changed".utf8).write(to: file)
        _ = try archive.resolve(raw, http: http, tag: tag, timeoutMs: 1200)
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testRemoteFingerprintAndMismatchFailClosed() throws {
        let data = JarFixture.jar("classes.dex", payload: [100, 101, 120, 10, 48, 51, 53, 0])
        let sum = Bytes.hex(Bytes.md5(Array(data)))
        let check = "https://jar.example/Md5.txt"
        let http = JarFixture.Stub { r in r.url == check ? Data((sum + "  tv.jar\n").utf8) : data }
        let archive = JarArchive(directory: cache)
        _ = try archive.resolve(address + ";md5;" + check, http: http, tag: tag, timeoutMs: 2000)
        XCTAssertEqual(http.requests.map(\.url), [check, address])
        XCTAssertEqual(http.requests.first?.maxBytes, 4096)
        _ = try archive.resolve(address + ";md5;" + check, http: http, tag: tag, timeoutMs: 2000)
        XCTAssertEqual(http.requests.map(\.url), [check, address, check], "The remote fingerprint must still be fetched on a cache hit")
        for wrong in ["bad", String(repeating: "0", count: 32)] {
            XCTAssertThrowsError(try archive.resolve(address + ";md5;" + wrong, http: http, tag: tag, timeoutMs: 2000)) {
                XCTAssertTrue($0.localizedDescription.contains("MD5"))
            }
        }
    }

    func testImportedFilesUseScopedTransportAndRefreshAfterReimport() throws {
        let directory = root.appendingPathComponent("imports")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let net = TVBoxNet(directory)
        defer { net.close() }
        let scope = TVBoxNet.Scope(net, NetRules())
        let archive = JarArchive(directory: cache)
        let input = directory.appendingPathComponent("test.jar")
        try JarFixture.jar().write(to: input)
        let first = try archive.resolve("clan://localhost/test.jar", http: scope, tag: tag, timeoutMs: 2000)
        try JarFixture.jar("b.class").write(to: input)
        let second = try archive.resolve("clan://localhost/test.jar", http: scope, tag: tag, timeoutMs: 2000)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), JarFixture.jar())
        XCTAssertEqual(try Data(contentsOf: second), JarFixture.jar("b.class"))
        XCTAssertThrowsError(try archive.resolve("file:///missing.jar", http: scope, tag: tag, timeoutMs: 2000))
    }

    func testIdenticalImportAvoidsRewriteButRepairsSameSizeCacheDamage() throws {
        let source = "clan://localhost/tv.jar"
        let bytes = JarFixture.jar(payload: [0xca, 0xfe, 0xba, 0xbe] + Array(repeating: 0, count: 300_000))
        let http = JarFixture.Stub { _ in bytes }
        let archive = JarArchive(directory: cache)
        let file = try archive.resolve(source, http: http, tag: tag, timeoutMs: 2000)
        let marker = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: file.path)
        let second = try archive.resolve(source, http: http, tag: NSObject(), timeoutMs: 2000)
        XCTAssertEqual(second, file)
        XCTAssertEqual(http.requests.map(\.url), [source, source], "Each source must read its own import")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, marker)

        // Change a byte past the first comparison chunk and restore the timestamp.
        var damaged = bytes
        damaged[280_000] ^= 1
        try damaged.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: file.path)
        _ = try archive.resolve(source, http: http, tag: tag, timeoutMs: 2000)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try FileManager.default.removeItem(at: file)
        _ = try archive.resolve(source, http: http, tag: tag, timeoutMs: 2000)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testExistingImportCacheCannotProveZipWasValidated() throws {
        let source = "clan://localhost/tv.jar"
        let archive = JarArchive(directory: cache)
        let invalid = "not an archive"
        let file = cache.appendingPathComponent(LocalJarAuthorization.digest(invalid) + ".jar")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(invalid.utf8).write(to: file)
        let http = JarFixture.Stub { _ in Data(invalid.utf8) }
        for _ in 0..<2 {
            XCTAssertThrowsError(try archive.resolve(source, http: http, tag: tag, timeoutMs: 2000)) {
                XCTAssertTrue($0.localizedDescription.contains("格式无效"))
            }
        }
    }

    func testRepeatedImportStillChecksFingerprintAndCancellation() throws {
        let source = "clan://localhost/tv.jar"
        let check = "https://jar.example/Md5.txt"
        let archive = JarArchive(directory: cache)
        let bytes = JarFixture.jar()
        var expected = Bytes.hex(Bytes.md5(Array(bytes)))
        let http = JarFixture.Stub { $0.url == check ? Data(expected.utf8) : bytes }
        _ = try archive.resolve(source + ";md5;" + check, http: http, tag: tag, timeoutMs: 2000)
        expected = String(repeating: "0", count: 32)
        XCTAssertThrowsError(try archive.resolve(source + ";md5;" + check, http: http, tag: tag, timeoutMs: 2000)) {
            XCTAssertTrue($0.localizedDescription.contains("MD5"))
        }
        XCTAssertEqual(http.requests.map(\.url), [check, source, check, source])
        let owner = NSObject()
        let cancelled = JarFixture.Stub { _ in archive.cancel(tag: owner); return bytes }
        XCTAssertThrowsError(try archive.resolve(source, http: cancelled, tag: owner, timeoutMs: 2000)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testRejectedSourcesAndBadArchivesAreNeverCached() {
        let archive = JarArchive(directory: cache)
        let http = JarFixture.Stub { _ in XCTFail("Unexpected request"); return Data() }
        for invalid in ["", "img+" + address, "ftp://jar.example/test", "https://u:p@jar.example/t.jar"] {
            XCTAssertThrowsError(try archive.resolve(invalid, http: http, tag: tag, timeoutMs: 1000))
        }
        var damaged = JarFixture.jar()
        damaged[30 + "demo/Main.class".utf8.count] ^= 1
        for invalid in [Data("<html/>".utf8), Data(JarFixture.jar().dropLast()), JarFixture.jar("../test.class"), JarFixture.jar("x.txt"),
                        damaged, Data(count: NetRequest.defaultMaxBytes + 1)] {
            XCTAssertThrowsError(try archive.resolve(address, http: JarFixture.Stub { _ in invalid }, tag: tag, timeoutMs: 1000))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertThrowsError(try archive.resolve(address, http: http, tag: tag, timeoutMs: 0)) {
            XCTAssertEqual(($0 as? URLError)?.code, .timedOut)
        }
    }

    func testConcurrentWaitAndCancellation() throws {
        let archive = JarArchive(directory: cache)
        let url = address, data = JarFixture.jar()
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        let http = JarFixture.Stub { _ in
            started.signal()
            guard finish.wait(timeout: .now() + 3) == .success else { throw URLError(.timedOut) }
            return data
        }
        http.onCancel = { _ in finish.signal() }
        let ownerTag = tag
        let ended = expectation(description: "Cancelled download exits without publishing")
        DispatchQueue.global().async {
            defer { ended.fulfill() }
            do {
                _ = try archive.resolve(url, http: http, tag: ownerTag, timeoutMs: 4000)
                XCTFail("Should have been cancelled")
            } catch { XCTAssertTrue(error is CancellationError) }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertThrowsError(try archive.resolve(url, http: http, tag: NSObject(), timeoutMs: 20)) {
            XCTAssertEqual(($0 as? URLError)?.code, .timedOut)
        }
        archive.cancel(tag: ownerTag)
        wait(for: [ended], timeout: 2)
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }
}

enum JarFixture {
    /// A one-entry ZIP made of inert format markers. No VM or external fixture is involved.
    static func jar(_ name: String = "demo/Main.class", payload: [UInt8] = [0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 52]) -> Data {
        func le16(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8)] }
        func le32(_ n: Int) -> [UInt8] { le16(n & 65535) + le16(n >> 16) }
        let file = Array(name.utf8), n = payload.count
        let crc = payload.withUnsafeBufferPointer { Int(zlib.crc32(0, $0.baseAddress, uInt(n))) }
        var fields = le16(20) + [UInt8](repeating: 0, count: 8)
        fields += le32(crc) + le32(n) + le32(n) + le16(file.count) + le16(0)
        let local = le32(0x04034b50) + fields + file + payload
        var central = le32(0x02014b50) + le16(20) + fields
        central += [UInt8](repeating: 0, count: 14) + file
        var end = le32(0x06054b50) + le32(0) + le16(1) + le16(1)
        end += le32(central.count) + le32(local.count) + le16(0)
        return Data(local + central + end)
    }

    final class Stub: TVBoxHttp, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [NetRequest] = []
        private let reply: (NetRequest) throws -> Data
        var requests: [NetRequest] { lock.lock(); defer { lock.unlock() }; return calls }
        var onCancel: (AnyObject) -> Void = { _ in }
        init(_ reply: @escaping (NetRequest) throws -> Data) { self.reply = reply }
        func cancel(_ tag: AnyObject) { onCancel(tag) }
        func execute(_ r: NetRequest) throws -> NetResponse {
            lock.lock(); calls.append(r); lock.unlock()
            return NetResponse(code: 200, url: r.url, headers: [:], body: try reply(r))
        }
    }
}
