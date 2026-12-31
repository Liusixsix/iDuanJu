import Foundation
import CryptoKit
#if STV_LOCAL_JAR
import TVAppleRuntime
import UIKit
import os
#endif

/// JavaHost already verifies and locks individual converted classes. Give its shared
/// and standalone loaders the same *code* cache inside this repo + archive runtime.
/// Never import anything from a site's private cache or pass it to another site.
struct JarConversionCache {
    let directory: URL

    // Existing installs of the pinned AppleRuntime v1.0.0 use runtimeCache/converted.
    // Keep that location for this exact build. Hash these small bundled files once,
    // on first authorized use, so even a vendor rebuild under the same tag is isolated.
    static let originalEngine = "46ba25bba24471d23002c5cb30050842e5b2122a847f453be4b8a9b530ab6909"
    // The pinned overlays run after conversion and leave cached classes intact.
    // Reuse the old conversion directory only for that exact signed build.
    static func converterHostID(_ digest: String, splitMarker: String?) -> String {
        guard digest == splitMarker, digest.utf8.count == 64 else { return digest }
        return "59a4a1406fddcc9d8d46a48af52bf4105f8160ae300d4249f63261688f30f087"
    }
    private static let engine: String = {
        guard let root = Bundle.main.resourceURL else { return UUID().uuidString }
        var ids = ""
        for name in ["LocalJAR/runtime-version", "JavaHost/host.jar", "JavaHost/apple-bindings.jar"] {
            guard let bytes = try? Data(contentsOf: root.appendingPathComponent(name), options: .mappedIfSafe),
                  !bytes.isEmpty else { return UUID().uuidString }
            let digest = Bytes.hex(Array(SHA256.hash(data: bytes)))
            if name == "JavaHost/host.jar" {
                let marker = try? String(contentsOf: root.appendingPathComponent("LocalJAR/split-home-v1"), encoding: .ascii)
                ids += converterHostID(digest, splitMarker: marker?.trimmed)
            } else {
                ids += digest
            }
        }
        return LocalJarAuthorization.digest(ids)
    }()

    init(runtime: URL, engineID: String = Self.engine) {
        let name = engineID == Self.originalEngine ? "converted" : "converted-" + LocalJarAuthorization.digest(engineID)
        directory = runtime.appendingPathComponent(name, isDirectory: true)
    }

    // Each explicit pick contributes one opaque vote. A rolling window counts
    // recent favourites without retaining URLs, class names, accounts or grants.
    static let historyLimit = 128
    static let historyKey = "tvbox.jar.selection.v1"
    private static let historyLock = NSLock()

    private static func scope(_ repoID: String, _ source: String) -> String {
        LocalJarAuthorization.digest("\(repoID.utf8.count):" + repoID + source)
    }

    private static func valid(_ api: String) -> Bool {
        api.hasPrefix("csp_") && (5...256).contains(api.utf8.count)
    }

    /// A manual pick is transient. Neither saved votes nor a restored last site
    /// can nominate a search or speed test for conversion.
    struct Pick: Equatable {
        let repo, source, entry: String

        init?(repoID: String, source: String, api: String) {
            guard !repoID.isEmpty, !source.isEmpty, JarConversionCache.valid(api) else { return nil }
            repo = LocalJarAuthorization.digest(repoID)
            self.source = JarConversionCache.scope(repoID, source)
            entry = LocalJarAuthorization.digest(api)
        }
    }

    /// The host owns one plan. Keep at most one replacement, started only
    /// after the old worker has released it, even when cancellation is slow.
    @MainActor final class Scheduler {
        private struct Job {
            let directory: URL
            let entry: String
            let run: @MainActor () async -> Void
        }
        private var selected: Pick?
        private var active: Job?
        private var next: Job?
        private(set) var current: Task<Void, Never>?

        func select(_ pick: Pick?) {
            guard selected != pick else { return }
            if selected?.repo != pick?.repo { current?.cancel() }
            selected = pick
            next = nil
        }

        func retainOnly(_ repoID: String?) {
            if selected?.repo != repoID.map(LocalJarAuthorization.digest) { select(nil) }
        }

        func submit(_ pick: Pick, directory: URL, run: @escaping @MainActor () async -> Void) {
            guard selected == pick else { return }
            let job = Job(directory: directory, entry: pick.entry, run: run)
            if let current, let active {
                // The directory identifies repo + archive bytes + converter.
                // A neighbouring entry may already be in this plan.
                if active.directory != directory { current.cancel() }
                if !current.isCancelled, active.entry == pick.entry { return }
                next = job
            } else {
                start(job)
            }
        }

        private func start(_ job: Job) {
            active = job
            current = Task { @MainActor in
                if !Task.isCancelled { await job.run() }
                self.current = nil
                self.active = nil
                if let pending = self.next {
                    self.next = nil
                    self.start(pending)
                }
            }
        }
    }

    @MainActor static let scheduler = Scheduler()

    /// Only the manual site picker calls this. Opening a spider for a search,
    /// measurement or an automatic page request must never train the ranking.
    static func recordSelection(repoID: String, source: String, api: String, defaults: UserDefaults = .standard) {
        guard !repoID.isEmpty, !source.isEmpty, valid(api) else { return }
        let vote = LocalJarAuthorization.digest(scope(repoID, source) + api)
        historyLock.lock(); defer { historyLock.unlock() }
        let prior = defaults.stringArray(forKey: historyKey) ?? []
        defaults.set([vote] + Array(prior.prefix(historyLimit - 1)), forKey: historyKey)
    }

    static func candidates(repoID: String, source: String, api: String, config: TVBoxConfig,
                           defaults: UserDefaults = .standard) -> [String] {
        let sites = config.sites.filter { $0.kind == .jar && config.jarOf($0) == source && valid($0.api) }
        var names = [String]()
        func add(_ name: String) {
            guard names.count < 6, valid(name), !names.contains(name) else { return }
            names.append(name)
        }
        add(api)
        if !repoID.isEmpty, !source.isEmpty {
            historyLock.lock()
            let votes = (defaults.stringArray(forKey: historyKey) ?? []).prefix(historyLimit)
            historyLock.unlock()
            if !votes.isEmpty {
                let scopeID = scope(repoID, source)
                var eligible = [String: String]()
                for site in sites where site.api != api {
                    eligible[LocalJarAuthorization.digest(scopeID + site.api)] = site.api
                }
                // Reserve one slot for the most recent different entry. Break
                // frequency ties by last use. Removed sites cannot be selected.
                let recent = votes.compactMap { eligible[$0] }
                if let last = recent.first { add(last) }
                let counts = Dictionary(grouping: recent, by: { $0 }).mapValues(\.count)
                for name in recent.sorted(by: { counts[$0, default: 0] > counts[$1, default: 0] })
                    where counts[name, default: 0] > 1 { add(name) }
            }
        }
        let center = sites.firstIndex { $0.api == api } ?? 0
        for offset in sites.indices {
            if center + offset < sites.count { add(sites[center + offset].api) }
            if offset > 0, center >= offset { add(sites[center - offset].api) }
            if names.count >= 6 { break }
        }
        return names.map { String($0.dropFirst(4)) }
    }

    /// Bind the digest check to this file generation. Abort on replacement,
    /// in-place changes or cleanup between batches without hashing the entire
    /// package for each class.
    struct ArchiveStamp: Equatable {
        private let device: dev_t
        private let inode: ino_t
        private let length: off_t
        private let seconds: Int
        private let nanos: Int

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= NetRequest.defaultMaxBytes else { return nil }
            device = info.st_dev
            inode = info.st_ino
            length = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    /// Only warm a DEX already mapped by this build's LazyDexArchive. Plain class
    /// archives and protected plugins using a different loader may never produce it.
    /// Do not open the ZIP or attempt a conversion just to find out.
    func plan(jar: URL, api: String, source: String, config: TVBoxConfig, repoID: String = "") -> [String: Any]? {
        let hash = jar.deletingPathExtension().lastPathComponent
        let dex = directory.appendingPathComponent(hash + ".host-v22-lazy1/classes.dex")
        guard let marker = try? dex.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              marker.isRegularFile == true, marker.isSymbolicLink == false, (marker.fileSize ?? 0) > 0,
              ArchiveStamp(jar) != nil,
              let bytes = try? Data(contentsOf: jar, options: .mappedIfSafe),
              Bytes.hex(Array(SHA256.hash(data: bytes))) == hash else { return nil }
        let names = Self.candidates(repoID: repoID, source: source, api: api, config: config)
        guard !names.isEmpty else { return nil }
        return ["command": "convertAhead", "jar": jar.path, "conversionCache": directory.path,
                "spiders": names, "from": 0, "batch": 1, "limit": Progress.limit]
    }

    enum Budget: Equatable {
        case normal, reduced

        static func select(active: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState,
                           availableMB: Int, memoryWarning: Bool) -> Self? {
            guard active, !lowPower, !memoryWarning, availableMB >= 192,
                  thermal == .nominal || thermal == .fair else { return nil }
            return thermal == .fair || availableMB < 512 ? .reduced : .normal
        }

        var initialMs: Int { self == .normal ? 450 : 1_400 }
        var processSeconds: TimeInterval { self == .normal ? 18 : 6 }
        var archiveSeconds: TimeInterval { self == .normal ? 7 : 2 }
        var classLimit: Int { self == .normal ? 12 : 3 }

        /// Wait for a quiet gap without acquiring a slot or joining the queue.
        func retryMs(_ conflicts: Int) -> Int? {
            guard (0..<8).contains(conflicts) else { return nil }
            return min(4_000, initialMs << conflicts)
        }
    }

    /// `next` is an absolute index. The host skips reusable and failed entries
    /// without charging the batch, so it can advance considerably in one call.
    struct Progress {
        static let limit = 32 // host plan size, not a budget for actual conversions
        private(set) var next = 0
        private(set) var converted = 0
        private(set) var finished = false
        private(set) var memoryPressure = false
        private var visited = Set<String>()
        private var covered = Set<String>()
        private var completed = false
        private var planned: Int?
        private var retries = 0
        private var fastBatches = 0
        private var elapsed: TimeInterval = 0

        private struct Reply: Decodable {
            let host: String
            let next, converted, reused: Int
            let planned: Int?
            let done: Bool
            let stopped: String
        }

        /// A new source may reorder the candidate list. Revisit the disk cache
        /// from the beginning, retaining the archive's work and retry budgets.
        mutating func begin(_ api: String) -> Bool {
            // Finishing a fully cached plan should not exhaust the archive.
            // Never retry failed plans, revisit a seed or reset the time budget.
            let entry = LocalJarAuthorization.digest(api)
            guard !finished || completed, visited.count < 3, !covered.contains(entry), visited.insert(entry).inserted else { return false }
            completed = false
            finished = false
            next = 0
            planned = nil
            fastBatches = 0
            return true
        }

        /// Do not rebuild a completed plan for another of its input roots.
        /// A partial plan gives no such assurance. Keep the distinct-plan cap.
        mutating func rememberCompletedRoots(_ names: [String]) {
            guard completed else { return }
            for name in names.prefix(6) { covered.insert(LocalJarAuthorization.digest("csp_" + name)) }
        }

        func batch(for budget: Budget) -> Int {
            guard !finished, elapsed < budget.archiveSeconds, converted < budget.classLimit else { return 0 }
            let count = budget == .normal && fastBatches >= 2 ? 2 : 1
            return min(count, budget.classLimit - converted)
        }

        /// Milliseconds until the next batch, or nil to stop. A single class cannot be
        /// preempted. Charge wall time spent inside the host, excluding sleeps.
        mutating func delayMs(after text: String, duration: TimeInterval, budget: Budget = .normal) -> Int? {
            guard !finished else { return nil }
            let delay = consume(text, duration: duration, budget: budget)
            finished = delay == nil
            return delay
        }

        private mutating func consume(_ text: String, duration: TimeInterval, budget: Budget) -> Int? {
            let requested = batch(for: budget)
            guard requested > 0, duration.isFinite, duration >= 0 else { return nil }
            elapsed += duration
            guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(text.utf8)),
                  reply.host == "host-v22", (next...Self.limit).contains(reply.next),
                  (0...requested).contains(reply.converted), reply.reused >= 0,
                  reply.reused <= reply.next - next - reply.converted else { return nil }
            if reply.stopped == "memory" { memoryPressure = true; return nil }
            if let total = reply.planned {
                guard (reply.next...Self.limit).contains(total), planned == nil || planned == total,
                      reply.done == (total == reply.next) else { return nil }
                planned = total
            } else {
                // Busy before JavaHost has built the plan.
                guard reply.stopped == "busy", !reply.done, reply.next == next else { return nil }
            }
            let advanced = reply.next > next
            next = reply.next
            converted += reply.converted
            guard duration < 3, batch(for: budget) > 0 else { return nil }
            if reply.done {
                completed = reply.stopped.isEmpty
                return nil
            }
            switch reply.stopped {
            case "busy" where retries < 4:
                fastBatches = 0
                retries += 1
                return 1_000 << (retries - 1)
            case "" where advanced:
                fastBatches = duration < 0.25 && reply.converted > 0 && budget == .normal ? fastBatches + 1 : 0
                if duration >= 1 { return 3_000 }
                if budget == .reduced { return 2_000 }
                return duration < 0.25 ? 400 : 1_000
            default: return nil  // Includes heap pressure and unknown host states.
            }
        }
    }

    #if STV_LOCAL_JAR
    // One process-wide Java plan, keyed by archive path alone. A replacement
    // must wait for the previous worker to release even across repositories.
    @MainActor private static var budgets = [URL: Progress]()
    @MainActor private static var totalTime: TimeInterval = 0
    @MainActor private static var pressureUntil: TimeInterval = 0

    @MainActor private static var budget: Budget? {
        let info = ProcessInfo.processInfo
        guard !Task.isCancelled, TVAppleRuntimeIsStarted(), !TVAppleRuntimeHasFailed(),
              let value = Budget.select(active: UIApplication.shared.applicationState == .active,
                                        lowPower: info.isLowPowerModeEnabled, thermal: info.thermalState,
                                        availableMB: Int(os_proc_available_memory() >> 20),
                                        memoryWarning: info.systemUptime < pressureUntil),
              totalTime < value.processSeconds else { return nil }
        return value
    }

    /// The Swift gate also sees requests still downloading or waiting for a
    /// worker. JavaHost checks native activity and playback between classes.
    @MainActor private static func idle(_ host: LocalJarHost, after ms: Int) async throws -> Budget? {
        var wait = ms, conflicts = 0
        while true {
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000) }
            guard let available = budget else { return nil }
            if await host.operations.isIdle { return budget }
            guard let next = available.retryMs(conflicts) else { return nil }
            wait = next
            conflicts += 1
        }
    }

    private static func worker<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try body() }) }
            thread.name = "tvbox-jar-conversion"
            thread.stackSize = 8 << 20
            thread.qualityOfService = .background
            thread.start()
        }
    }

    @MainActor private func prepare(host: LocalJarHost, jar: URL, api: String, source: String, config: TVBoxConfig, repoID: String,
                                    authorization: LocalJarAuthorization.Verifier, check: @escaping () throws -> Void) async {
        guard let initial = Self.budget, Self.budgets[directory] != nil || Self.budgets.count < 64 else { return }
        var progress = Self.budgets[directory] ?? Progress()
        guard progress.begin(api) else { return }
        let center = NotificationCenter.default
        let observers = [UIApplication.didReceiveMemoryWarningNotification, UIApplication.willResignActiveNotification].map {
            center.addObserver(forName: $0, object: nil, queue: .main) { notification in
                MainActor.assumeIsolated {
                    if notification.name == UIApplication.didReceiveMemoryWarningNotification {
                        Self.pressureUntil = ProcessInfo.processInfo.systemUptime + 60
                    }
                    Self.scheduler.select(nil)
                }
            }
        }
        defer { for observer in observers { center.removeObserver(observer) } }
        var started = false
        do {
            guard let first = try await Self.idle(host, after: initial.initialMs), progress.batch(for: first) > 0 else { return }
            guard let (input, stamp) = try await Self.worker({ () throws -> ([String: Any], ArchiveStamp)? in
                try check()
                guard let stamp = ArchiveStamp(jar),
                      let input = self.plan(jar: jar, api: api, source: source, config: config, repoID: repoID) else { return nil }
                return (input, stamp)
            }) else { return }
            var wait = 0
            while let budget = try await Self.idle(host, after: wait) {
                let offset = progress.next, batch = progress.batch(for: budget)
                guard batch > 0 else { break }
                started = true
                let start = ProcessInfo.processInfo.systemUptime
                let reply = try await Self.worker {
                    try check()
                    guard ArchiveStamp(jar) == stamp else { throw CancellationError() }
                    var request = input
                    request["from"] = offset
                    request["batch"] = batch
                    return try authorization.run { try LocalJarHost.convertAhead(request) }
                }
                let duration = ProcessInfo.processInfo.systemUptime - start
                Self.totalTime += duration
                let delay = progress.delayMs(after: reply, duration: duration, budget: budget)
                if delay == nil, let names = input["spiders"] as? [String] { progress.rememberCompletedRoots(names) }
                Self.budgets[directory] = progress
                if progress.memoryPressure {
                    Self.pressureUntil = ProcessInfo.processInfo.systemUptime + 60
                    Self.scheduler.select(nil)
                }
                guard let delay, Self.budget != nil else { break }
                wait = delay
            }
        } catch {
            // Foreground loading still converts on demand.
        }
        if started {
            _ = try? await Self.worker {
                try LocalJarHost.convertAhead(["command": "convertAhead", "action": "release"])
            }
        }
    }
    #endif

    func schedule(host: LocalJarHost, jar: URL, api: String, source: String, config: TVBoxConfig, repoID: String,
                  authorization: LocalJarAuthorization.Verifier, check: @escaping () throws -> Void) {
        #if STV_LOCAL_JAR
        guard host === LocalJarHost.shared, let pick = Pick(repoID: repoID, source: source, api: api) else { return }
        Task { @MainActor in
            Self.scheduler.submit(pick, directory: directory) {
                await prepare(host: host, jar: jar, api: api, source: source, config: config, repoID: repoID, authorization: authorization, check: check)
            }
        }
        #endif
    }
}
