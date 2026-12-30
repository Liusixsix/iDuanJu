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
        XCTAssertEqual(payload["limit"] as? Int, 32)
        XCTAssertEqual(payload["spiders"] as? [String], ["Two", "One"])
        XCTAssertEqual(payload["conversionCache"] as? String, cache.directory.path)
        XCTAssertEqual(Set(payload.keys), ["command", "spiders", "jar", "conversionCache", "batch", "from", "limit"])
        let longList = (0..<12).map { TVBoxSite(key: "\($0)", name: "\($0)", type: 3, api: "csp_S\($0)") }
        var reordered = longList
        reordered.insert(skipped, at: 9)
        let nearby = cache.plan(jar: jar, api: "csp_S8", source: address,
                                config: TVBoxConfig(spider: address, sites: reordered))
        XCTAssertEqual(nearby?["spiders"] as? [String], ["S8", "S9", "S7", "S10", "S6", "S11"])
        let stamp = try XCTUnwrap(JarConversionCache.ArchiveStamp(jar))
        XCTAssertEqual(JarConversionCache.ArchiveStamp(jar), stamp)
        let bytes = try Data(contentsOf: jar)
        try Data(repeating: 0, count: bytes.count).write(to: jar, options: .atomic)
        XCTAssertNotEqual(JarConversionCache.ArchiveStamp(jar), stamp)
        XCTAssertNil(plan())
        let target = directory.appendingPathComponent("redirect")
        try bytes.write(to: target)
        try FileManager.default.removeItem(at: jar)
        try FileManager.default.createSymbolicLink(at: jar, withDestinationURL: target)
        XCTAssertNil(JarConversionCache.ArchiveStamp(jar))
        XCTAssertNil(plan())
        XCTAssertEqual(http.requests.count, 1)
    }

    func testOnlyExplicitPicksRankCurrentRecentFrequentThenNeighbours() throws {
        let repo = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: repo))
        defer { defaults.removePersistentDomain(forName: repo) }
        let sites = (0..<12).map { TVBoxSite(key: "\($0)", name: "\($0)", type: 3, api: "csp_S\($0)") }
        let config = TVBoxConfig(spider: address, sites: sites + [sites[4]])
        func names() -> [String] {
            JarConversionCache.candidates(repoID: repo, source: address, api: "csp_S4", config: config, defaults: defaults)
        }
        XCTAssertEqual(names(), ["S4", "S5", "S3", "S6", "S2", "S7"])
        XCTAssertNil(defaults.object(forKey: JarConversionCache.historyKey))
        for api in ["S0", "S0", "S0", "S1", "S1", "S9", "S4", "Deleted"] {
            JarConversionCache.recordSelection(repoID: repo, source: address, api: "csp_" + api, defaults: defaults)
        }
        for _ in 0..<5 {
            JarConversionCache.recordSelection(repoID: repo, source: address + "?other", api: "csp_S8", defaults: defaults)
            JarConversionCache.recordSelection(repoID: "other", source: address, api: "csp_S11", defaults: defaults)
        }
        let records = try XCTUnwrap(defaults.stringArray(forKey: JarConversionCache.historyKey))
        XCTAssertTrue(records.allSatisfy { $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) })
        XCTAssertEqual(names(), ["S4", "S9", "S0", "S1", "S5", "S3"])
        XCTAssertEqual(defaults.stringArray(forKey: JarConversionCache.historyKey), records)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(repo, config: config))
        for _ in 0..<JarConversionCache.historyLimit {
            JarConversionCache.recordSelection(repoID: repo, source: address, api: "csp_S4", defaults: defaults)
        }
        XCTAssertEqual(defaults.stringArray(forKey: JarConversionCache.historyKey)?.count, JarConversionCache.historyLimit)
        XCTAssertEqual(names(), ["S4", "S5", "S3", "S6", "S2", "S7"])
    }

    @MainActor
    func testOnlyManualPickCanScheduleAndBackgroundStartsDoNotCancelIt() async throws {
        typealias Pick = JarConversionCache.Pick
        let scheduler = JarConversionCache.Scheduler()
        let pick = try XCTUnwrap(Pick(repoID: "r", source: address, api: first.api))
        let other = try XCTUnwrap(Pick(repoID: "r", source: address, api: second.api))
        let alias = try XCTUnwrap(Pick(repoID: "r", source: address + "?alias", api: first.api))
        let remote = try XCTUnwrap(Pick(repoID: "other", source: address, api: first.api))
        XCTAssertNil(Pick(repoID: "r", source: address, api: "js"))
        XCTAssertFalse(String(describing: pick).contains(address))
        XCTAssertFalse(String(describing: pick).contains(first.api))
        scheduler.submit(pick, directory: directory) { XCTFail("No manual selection") }
        XCTAssertNil(scheduler.current)
        var calls = 0
        scheduler.select(pick)
        scheduler.submit(pick, directory: directory) { calls += 1 }
        for background in [other, alias, remote] {
            scheduler.submit(background, directory: directory.appendingPathComponent("other")) { XCTFail("Background request") }
        }
        scheduler.submit(pick, directory: directory) { XCTFail("Duplicate entry") }
        scheduler.select(alias)
        scheduler.submit(alias, directory: directory) { XCTFail("Same bytes and entry") }
        await scheduler.current?.value
        await scheduler.current?.value
        XCTAssertEqual(calls, 1)
        XCTAssertNil(scheduler.current)
    }

    @MainActor
    func testSwitchKeepsOneReplacementAndWaitsForNativeRelease() async throws {
        typealias Pick = JarConversionCache.Pick
        let scheduler = JarConversionCache.Scheduler()
        let a = try XCTUnwrap(Pick(repoID: "r", source: address, api: first.api))
        let b = try XCTUnwrap(Pick(repoID: "r", source: address, api: second.api))
        let c = try XCTUnwrap(Pick(repoID: "r", source: address + "?other", api: first.api))
        var events = [String]()
        let dir = directory
        scheduler.select(a)
        scheduler.submit(a, directory: dir) {
            events.append("start")
            scheduler.select(b)
            scheduler.submit(b, directory: dir) { XCTFail("Stale pending job") }
            XCTAssertFalse(Task.isCancelled)
            scheduler.select(c)
            scheduler.submit(c, directory: dir.appendingPathComponent("other")) {
                XCTAssertFalse(Task.isCancelled)
                events.append("latest")
            }
            XCTAssertTrue(Task.isCancelled)
            await Task.yield()
            events.append("release")
        }
        await scheduler.current?.value
        await scheduler.current?.value
        XCTAssertEqual(events, ["start", "release", "latest"])
        XCTAssertNil(scheduler.current)
    }

    @MainActor
    func testRevocationAndPressureDropQueuedAndLateStarts() async throws {
        let a = try XCTUnwrap(JarConversionCache.Pick(repoID: "r", source: address, api: first.api))
        let b = try XCTUnwrap(JarConversionCache.Pick(repoID: "r", source: address, api: second.api))
        for pressure in [false, true] {
            let scheduler = JarConversionCache.Scheduler()
            scheduler.select(a)
            scheduler.submit(a, directory: directory) { XCTFail("Cancelled before start") }
            scheduler.select(b)
            scheduler.submit(b, directory: directory) { XCTFail("Cancelled pending job") }
            scheduler.retainOnly("r")
            XCTAssertEqual(scheduler.current?.isCancelled, false)
            if pressure { scheduler.select(nil) } else { scheduler.retainOnly(nil) }
            XCTAssertEqual(scheduler.current?.isCancelled, true)
            await scheduler.current?.value
            scheduler.submit(b, directory: directory) { XCTFail("Late start") }
            XCTAssertNil(scheduler.current)
        }
    }

    func testCompletedNeighbourhoodSkipsRebuildingButPartialPlanDoesNot() {
        var progress = JarConversionCache.Progress()
        XCTAssertTrue(progress.begin(first.api))
        var partial = progress
        partial.rememberCompletedRoots(["One", "Two"])
        XCTAssertTrue(partial.begin(second.api))
        let hit = #"{"host":"host-v22","converted":0,"reused":7,"planned":7,"next":7,"done":true,"stopped":""}"#
        XCTAssertNil(progress.delayMs(after: hit, duration: 0.1))
        progress.rememberCompletedRoots(["One", "Two"])
        XCTAssertFalse(progress.begin(second.api))
        XCTAssertTrue(progress.begin("csp_Far"))
    }

    func testBackgroundPressureHeatAndPowerPreventOrReduceBatches() {
        typealias Budget = JarConversionCache.Budget
        func select(active: Bool = true, low: Bool = false, thermal: ProcessInfo.ThermalState = .nominal,
                    mb: Int = 800, warning: Bool = false) -> Budget? {
            Budget.select(active: active, lowPower: low, thermal: thermal, availableMB: mb, memoryWarning: warning)
        }
        XCTAssertEqual(select(), .normal)
        XCTAssertEqual(select(thermal: .fair), .reduced)
        XCTAssertEqual(select(mb: 300), .reduced)
        XCTAssertNil(select(mb: 191))
        XCTAssertNil(select(low: true))
        XCTAssertNil(select(active: false))
        XCTAssertNil(select(thermal: .serious))
        XCTAssertNil(select(thermal: .critical))
        XCTAssertNil(select(warning: true))
        XCTAssertLessThan(Budget.normal.initialMs, 1_000)
        XCTAssertGreaterThan(Budget.reduced.initialMs, Budget.normal.initialMs)
        XCTAssertEqual((0...8).compactMap { Budget.normal.retryMs($0) }, [450, 900, 1800, 3600, 4000, 4000, 4000, 4000])
        XCTAssertNil(Budget.normal.retryMs(8))
    }

    func testProgressUsesHostCursorAndStopsWhenDone() throws {
        var progress = JarConversionCache.Progress()
        // One of the five entries failed. next counts attempted classes too.
        let raw = #"{"result":{"host":"host-v22","converted":1,"reused":3,"planned":7,"next":5,"remaining":2,"done":false,"stopped":""}}"#
        let reply = try LocalJarHost.decode(raw)
        XCTAssertEqual(progress.delayMs(after: reply, duration: 0.2), 400)
        XCTAssertEqual(progress.next, 5)
        XCTAssertEqual(progress.converted, 1)
        let last = #"{"host":"host-v22","converted":0,"reused":2,"planned":7,"next":7,"remaining":0,"done":true,"stopped":""}"#
        XCTAssertNil(progress.delayMs(after: last, duration: 0.1))
        XCTAssertEqual(progress.next, 7)
        XCTAssertTrue(progress.finished)
    }

    func testBusyBeforePlanningAndMidBatchBackOffWithoutLosingProgress() {
        var progress = JarConversionCache.Progress()
        let busy = #"{"host":"host-v22","converted":0,"reused":0,"next":0,"done":false,"stopped":"busy"}"#
        let partial = #"{"host":"host-v22","converted":0,"reused":2,"planned":9,"next":2,"done":false,"stopped":"busy"}"#
        XCTAssertEqual(progress.delayMs(after: busy, duration: 0.01), 1_000)
        XCTAssertEqual(progress.delayMs(after: partial, duration: 0.01), 2_000)
        XCTAssertEqual(progress.next, 2)
        XCTAssertTrue(progress.begin("next"))
        XCTAssertEqual(progress.next, 0)
        XCTAssertEqual(progress.delayMs(after: busy, duration: 0.01), 4_000)
        XCTAssertEqual(progress.delayMs(after: busy, duration: 0.01), 8_000)
        XCTAssertNil(progress.delayMs(after: busy, duration: 0.01))
        XCTAssertTrue(progress.finished)
    }

    func testSlowClassStopsFurtherWorkAndSwitchingCannotResetBudget() {
        let one = #"{"host":"host-v22","converted":1,"reused":0,"planned":12,"next":1,"done":false,"stopped":""}"#
        var slow = JarConversionCache.Progress()
        XCTAssertNil(slow.delayMs(after: one, duration: 4.1))
        var fast = JarConversionCache.Progress()
        XCTAssertFalse(slow.begin("next"))
        for seed in 0..<3 {
            XCTAssertTrue(fast.begin("api\(seed)"))
            XCTAssertEqual(fast.batch(for: .normal), 1)
            XCTAssertEqual(fast.delayMs(after: one, duration: 0.1), 400)
            let two = #"{"host":"host-v22","converted":1,"reused":0,"planned":12,"next":2,"done":false,"stopped":""}"#
            XCTAssertEqual(fast.delayMs(after: two, duration: 0.1), 400)
            XCTAssertEqual(fast.batch(for: .normal), 2)
            let pair = #"{"host":"host-v22","converted":2,"reused":0,"planned":12,"next":4,"done":false,"stopped":""}"#
            XCTAssertEqual(fast.delayMs(after: pair, duration: 0.2), seed < 2 ? 400 : nil)
        }
        XCTAssertEqual(fast.converted, 12)
        XCTAssertFalse(fast.begin("other"))
        XCTAssertNil(fast.delayMs(after: one, duration: 0.1))
    }

    func testBatchShrinksWhenWorkSlowsOrThermalStateChanges() {
        var progress = JarConversionCache.Progress()
        func reply(_ next: Int) -> String {
            #"{"host":"host-v22","converted":1,"reused":0,"planned":10,"next":\#(next),"done":false,"stopped":""}"#
        }
        XCTAssertEqual(progress.delayMs(after: reply(1), duration: 0.1), 400)
        XCTAssertEqual(progress.delayMs(after: reply(2), duration: 0.1), 400)
        XCTAssertEqual(progress.batch(for: .normal), 2)
        XCTAssertEqual(progress.batch(for: .reduced), 1)
        XCTAssertEqual(progress.delayMs(after: reply(3), duration: 1.1), 3_000)
        XCTAssertEqual(progress.batch(for: .normal), 1)
        XCTAssertEqual(progress.batch(for: .reduced), 0)
        var constrained = JarConversionCache.Progress()
        XCTAssertEqual(constrained.delayMs(after: reply(1), duration: 0.9, budget: .reduced), 2_000)
        XCTAssertNil(constrained.delayMs(after: reply(2), duration: 1.2, budget: .reduced))
        XCTAssertTrue(constrained.finished)
        XCTAssertFalse(constrained.begin("another"))
    }

    func testFullyCachedPlansCanMoveToAnotherNeighbourhoodWithinBudget() {
        var progress = JarConversionCache.Progress()
        let hit = #"{"host":"host-v22","converted":0,"reused":7,"planned":7,"next":7,"done":true,"stopped":""}"#
        for seed in ["a", "b", "c"] {
            XCTAssertTrue(progress.begin(seed))
            XCTAssertEqual(progress.next, 0)
            XCTAssertNil(progress.delayMs(after: hit, duration: 0.1))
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
            #"{"host":"host-v22","converted":1,"reused":0,"planned":33,"next":1,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":2,"reused":0,"planned":12,"next":2,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":1,"reused":0,"planned":1,"next":1,"done":false,"stopped":""}"#,
            #"{"host":"host-v22","converted":0,"reused":0,"planned":9,"next":-1,"done":false,"stopped":"busy"}"#,
            "not JSON", "{}"
        ] {
            var progress = JarConversionCache.Progress()
            XCTAssertNil(progress.delayMs(after: reply, duration: 0.01), reply)
            XCTAssertEqual(progress.memoryPressure, reply.contains("memory"))
            XCTAssertTrue(progress.finished)
            XCTAssertFalse(progress.begin("another"))
        }
    }
}
