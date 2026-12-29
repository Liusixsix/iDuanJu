import XCTest
@testable import STV

final class JarConversionCacheTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jar-conversion-" + UUID().uuidString)
    private let address = "https://offline.invalid/default.jar"
    private let first = TVBoxSite(key: "one", name: "一", type: 3, api: "csp_One", ext: "first-private")
    private let second = TVBoxSite(key: "two", name: "二", type: 3, api: "csp_Two", ext: "second-private")

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testSameBytesShareOnlyExistingRuntimeScopeAndKeepSessionsSeparate() throws {
        var alias = second
        alias.jar = "https://offline.invalid/alias.jar"
        let other = TVBoxSite(key: "three", name: "三", type: 3, api: "csp_Three", jar: "https://offline.invalid/other.jar")
        let config = TVBoxConfig(spider: address, sites: [first, alias, other])
        let a = RepoRuntime(UUID().uuidString, "A", config, trusted: true, allowPrivate: false)
        let b = RepoRuntime(UUID().uuidString, "B", config, trusted: true, allowPrivate: false)
        defer {
            for repo in [a, b] { LocalJarAuthorization.setAllowed(false, for: repo.id, config: config) }
        }
        var requests: [[String: Any]] = []
        let host = LocalJarHost(directory: directory) { raw in
            requests.append(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]))
            return #"{"result":{}}"#
        }
        let http = JarFixture.Stub { JarFixture.jar($0.url == other.jar ? "different.class" : "same.class") }
        func start(_ repo: RepoRuntime, _ site: TVBoxSite) throws {
            let spider = try host.spider(site: site, jar: config.jarOf(site), repo: repo, http: http,
                                         uid: TVBoxConfig.siteUid(repo.id, site.key), port: { 9978 })
            try spider.start(ext: site.ext)
        }
        LocalJarAuthorization.setAllowed(true, for: a.id, config: config)
        try start(a, first)
        try start(a, alias)
        try start(a, other)
        XCTAssertThrowsError(try start(b, first))
        LocalJarAuthorization.setAllowed(true, for: b.id, config: config)
        try start(b, first)
        guard requests.count == 4 else { return XCTFail("Only the four authorized warm requests may run") }
        for request in requests {
            XCTAssertNil(request["command"])
            let runtime = try XCTUnwrap(request["runtimeCache"] as? String)
            let converted = try XCTUnwrap(request["conversionCache"] as? String)
            XCTAssertTrue(converted.hasPrefix(runtime + "/converted"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: converted))
        }
        for key in ["runtime", "runtimeCache", "conversionCache"] {
            let values = try requests.map { try XCTUnwrap($0[key] as? String) }
            XCTAssertEqual(values[0], values[1])
            XCTAssertNotEqual(values[0], values[2])
            XCTAssertNotEqual(values[0], values[3])
        }
        for key in ["session", "cache"] {
            XCTAssertEqual(Set(requests.compactMap { $0[key] as? String }).count, 4)
        }
    }

    func testPinnedEngineKeepsItsOldDirectoryAndNewBuildsAreIsolated() {
        let old = JarConversionCache(runtime: directory, engineID: JarConversionCache.originalEngine)
        let next = JarConversionCache(runtime: directory, engineID: "next")
        XCTAssertEqual(old.directory.path, directory.appendingPathComponent("converted").path)
        XCTAssertNotEqual(old.directory, next.directory)
        XCTAssertEqual(next.directory, JarConversionCache(runtime: directory, engineID: "next").directory)
        XCTAssertNotEqual(next.directory, JarConversionCache(runtime: directory, engineID: "other").directory)
    }

    func testIdlePlanRequiresMappedAndUnchangedArchiveAndOnlyNamesSameJarSpiders() throws {
        let cache = JarConversionCache(runtime: directory)
        let skipped = TVBoxSite(key: "other", name: "三", type: 3, api: "csp_Other", jar: "https://offline.invalid/other.jar")
        let config = TVBoxConfig(spider: address, sites: [first, second, skipped])
        let http = JarFixture.Stub { _ in JarFixture.jar("classes.dex", payload: [100, 101, 120, 10, 48, 51, 53, 0]) }
        let jar = try JarArchive(directory: directory).resolve(address, http: http, tag: NSObject(), timeoutMs: 2000)
        func plan() -> [String: Any]? { cache.plan(jar: jar, api: second.api, source: address, config: config) }
        XCTAssertNil(plan())
        let dex = cache.directory.appendingPathComponent(jar.deletingPathExtension().lastPathComponent + ".host-v22-lazy1/classes.dex")
        try FileManager.default.createDirectory(at: dex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([100, 101, 120, 10]).write(to: dex)
        let payload = try XCTUnwrap(plan())
        XCTAssertEqual(payload["command"] as? String, "convertAhead")
        XCTAssertEqual(payload["batch"] as? Int, 1)
        XCTAssertEqual(payload["from"] as? Int, 0)
        XCTAssertEqual(payload["limit"] as? Int, 16)
        XCTAssertEqual(payload["spiders"] as? [String], ["Two", "One"])
        XCTAssertEqual(payload["conversionCache"] as? String, cache.directory.path)
        XCTAssertEqual(Set(payload.keys), ["command", "spiders", "jar", "conversionCache", "batch", "from", "limit"])
        let longList = (0..<12).map { TVBoxSite(key: "\($0)", name: "\($0)", type: 3, api: "csp_S\($0)") }
        var reordered = longList
        reordered.insert(skipped, at: 9)
        let nearby = cache.plan(jar: jar, api: "csp_S8", source: address,
                                config: TVBoxConfig(spider: address, sites: reordered))
        XCTAssertEqual(nearby?["spiders"] as? [String], ["S8", "S9", "S7", "S10", "S6", "S11"])
        try Data("changed".utf8).write(to: jar)
        XCTAssertNil(plan())
        XCTAssertEqual(http.requests.count, 1)
    }

    func testProgressUsesHostCursorAndStopsWhenDone() throws {
        var progress = JarConversionCache.Progress()
        // One of the five entries failed. next counts attempted classes too.
        let raw = #"{"result":{"host":"host-v22","converted":1,"reused":3,"planned":7,"next":5,"remaining":2,"done":false,"stopped":""}}"#
        let reply = try LocalJarHost.decode(raw)
        XCTAssertEqual(progress.delay(after: reply, duration: 0.2), 2)
        XCTAssertEqual(progress.next, 5)
        XCTAssertEqual(progress.converted, 1)
        let last = #"{"host":"host-v22","converted":0,"reused":2,"planned":7,"next":7,"remaining":0,"done":true,"stopped":""}"#
        XCTAssertNil(progress.delay(after: last, duration: 0.1))
        XCTAssertEqual(progress.next, 7)
        XCTAssertTrue(progress.finished)
    }

    func testBusyBeforePlanningAndMidBatchBackOffWithoutLosingProgress() {
        var progress = JarConversionCache.Progress()
        let busy = #"{"host":"host-v22","converted":0,"reused":0,"next":0,"done":false,"stopped":"busy"}"#
        let partial = #"{"host":"host-v22","converted":0,"reused":2,"planned":9,"next":2,"done":false,"stopped":"busy"}"#
        XCTAssertEqual(progress.delay(after: busy, duration: 0.01), 4)
        XCTAssertEqual(progress.delay(after: partial, duration: 0.01), 8)
        XCTAssertEqual(progress.next, 2)
        XCTAssertTrue(progress.begin("next"))
        XCTAssertEqual(progress.next, 0)
        XCTAssertEqual(progress.delay(after: busy, duration: 0.01), 16)
        XCTAssertNil(progress.delay(after: busy, duration: 0.01))
        XCTAssertTrue(progress.finished)
    }

    func testSlowClassStopsFurtherWorkAndSwitchingCannotResetBudget() {
        let one = #"{"host":"host-v22","converted":1,"reused":0,"planned":12,"next":1,"done":false,"stopped":""}"#
        var slow = JarConversionCache.Progress()
        XCTAssertNil(slow.delay(after: one, duration: 4.1))
        var fast = JarConversionCache.Progress()
        XCTAssertFalse(slow.begin("next"))
        for seed in 0..<3 {
            XCTAssertTrue(fast.begin("api\(seed)"))
            XCTAssertEqual(fast.delay(after: one, duration: 0.1), 2)
            let two = #"{"host":"host-v22","converted":1,"reused":0,"planned":12,"next":2,"done":false,"stopped":""}"#
            XCTAssertEqual(fast.delay(after: two, duration: 0.1), seed < 2 ? 2 : nil)
        }
        XCTAssertEqual(fast.converted, 6)
        XCTAssertFalse(fast.begin("other"))
        XCTAssertNil(fast.delay(after: one, duration: 0.1))
    }

    func testFullyCachedPlansCanMoveToAnotherNeighbourhoodWithinBudget() {
        var progress = JarConversionCache.Progress()
        let hit = #"{"host":"host-v22","converted":0,"reused":7,"planned":7,"next":7,"done":true,"stopped":""}"#
        for seed in ["a", "b", "c"] {
            XCTAssertTrue(progress.begin(seed))
            XCTAssertEqual(progress.next, 0)
            XCTAssertNil(progress.delay(after: hit, duration: 0.1))
            XCTAssertFalse(progress.begin(seed))
        }
        XCTAssertFalse(progress.begin("d"))
        XCTAssertEqual(progress.converted, 0)
    }

    func testMemoryPressureOrMalformedProgressTerminatesPlan() {
        for reply in [
            #"{"host":"host-v22","converted":0,"reused":1,"planned":9,"next":1,"done":false,"stopped":"memory"}"#,
            #"{"host":"host-v22","converted":0,"reused":0,"planned":9,"next":0,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":1,"reused":2,"planned":9,"next":2,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":1,"reused":0,"planned":17,"next":1,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":1,"reused":0,"planned":1,"next":1,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":0,"reused":0,"planned":9,"next":-1,"done":false,"stopped":"busy"}"#,
            "not JSON", "{}"
        ] {
            var progress = JarConversionCache.Progress()
            XCTAssertNil(progress.delay(after: reply, duration: 0.01), reply)
            XCTAssertTrue(progress.finished)
            XCTAssertFalse(progress.begin("another"))
        }
    }
}
