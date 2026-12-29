import Foundation
import CryptoKit
#if STV_LOCAL_JAR
import TVAppleRuntime
import UIKit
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
    private static let engine: String = {
        guard let root = Bundle.main.resourceURL else { return UUID().uuidString }
        var ids = ""
        for name in ["LocalJAR/runtime-version", "JavaHost/host.jar", "JavaHost/apple-bindings.jar"] {
            guard let bytes = try? Data(contentsOf: root.appendingPathComponent(name), options: .mappedIfSafe),
                  !bytes.isEmpty else { return UUID().uuidString }
            ids += Bytes.hex(Array(SHA256.hash(data: bytes)))
        }
        return LocalJarAuthorization.digest(ids)
    }()

    init(runtime: URL, engineID: String = Self.engine) {
        let name = engineID == Self.originalEngine ? "converted" : "converted-" + LocalJarAuthorization.digest(engineID)
        directory = runtime.appendingPathComponent(name, isDirectory: true)
    }

    /// Only warm a DEX already mapped by this build's LazyDexArchive. Plain class
    /// archives and protected plugins using a different loader may never produce it.
    /// Do not open the ZIP or attempt a conversion just to find out.
    func plan(jar: URL, api: String, source: String, config: TVBoxConfig) -> [String: Any]? {
        let hash = jar.deletingPathExtension().lastPathComponent
        let dex = directory.appendingPathComponent(hash + ".host-v22-lazy1/classes.dex")
        guard let marker = try? dex.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              marker.isRegularFile == true, (marker.fileSize ?? 0) > 0,
              let file = try? jar.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              file.isRegularFile == true, let size = file.fileSize, (1...NetRequest.defaultMaxBytes).contains(size),
              let bytes = try? Data(contentsOf: jar, options: .mappedIfSafe),
              Bytes.hex(Array(SHA256.hash(data: bytes))) == hash else { return nil }
        var names: [String] = []
        func add(_ name: String) {
            guard name.hasPrefix("csp_"), name.utf8.count <= 256 else { return }
            let value = String(name.dropFirst(4))
            if !value.isEmpty && !names.contains(value) { names.append(value) }
        }
        add(api)
        // A user stepping down a long picker is unlikely to open its first
        // five entries again. Stay within this exact source, nearest first.
        let sites = config.sites.filter { $0.kind == .jar && config.jarOf($0) == source }
        let center = sites.firstIndex { $0.api == api } ?? 0
        for offset in sites.indices {
            if center + offset < sites.count { add(sites[center + offset].api) }
            if names.count >= 6 { break }
            if offset > 0, center >= offset { add(sites[center - offset].api) }
            if names.count >= 6 { break }
        }
        guard !names.isEmpty else { return nil }
        return ["command": "convertAhead", "jar": jar.path, "conversionCache": directory.path,
                "spiders": names, "from": 0, "batch": 1, "limit": Progress.limit]
    }

    /// `next` is an absolute index. The host skips reusable and failed entries
    /// without charging the batch, so it can advance considerably in one call.
    struct Progress {
        static let limit = 16
        private(set) var next = 0
        private(set) var converted = 0
        private(set) var finished = false
        private var visited = Set<String>()
        private var completed = false
        private var planned: Int?
        private var retries = 0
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
            guard !finished || completed, visited.count < 3, visited.insert(api).inserted else { return false }
            completed = false
            finished = false
            next = 0
            planned = nil
            return true
        }

        /// Delay until the next batch, or nil to stop. A single class cannot be
        /// preempted. Charge wall time spent inside the host, excluding sleeps.
        mutating func delay(after text: String, duration: TimeInterval) -> Int? {
            guard !finished else { return nil }
            let delay = consume(text, duration: duration)
            finished = delay == nil
            return delay
        }

        private mutating func consume(_ text: String, duration: TimeInterval) -> Int? {
            elapsed += duration
            guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(text.utf8)),
                  reply.host == "host-v22", (next...Self.limit).contains(reply.next),
                  (0...1).contains(reply.converted), reply.reused >= 0,
                  reply.reused <= reply.next - next - reply.converted else { return nil }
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
            guard converted < 6, elapsed < 4 else { return nil }
            if reply.done {
                completed = reply.stopped.isEmpty
                return nil
            }
            switch reply.stopped {
            case "busy" where retries < 3:
                retries += 1
                return 2 << retries
            case "" where advanced: return 2
            default: return nil  // Includes heap pressure and unknown host states.
            }
        }
    }

    #if STV_LOCAL_JAR
    // One process-wide Java plan, keyed by archive path alone. A replacement
    // must wait for the previous worker to release even across repositories.
    @MainActor private static var current: Task<Void, Never>?
    @MainActor private static var budgets = [URL: Progress]()
    @MainActor private static var totalTime: TimeInterval = 0

    @MainActor private static var canRun: Bool {
        !Task.isCancelled && totalTime < 12 && UIApplication.shared.applicationState == .active &&
        !ProcessInfo.processInfo.isLowPowerModeEnabled &&
        ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue &&
        TVAppleRuntimeIsStarted() && !TVAppleRuntimeHasFailed()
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

    @MainActor private func prepare(jar: URL, api: String, source: String, config: TVBoxConfig,
                                    check: @escaping () throws -> Void) async {
        guard Self.canRun else { return }
        var progress = Self.budgets[directory] ?? Progress()
        guard progress.begin(api) else { return }
        let center = NotificationCenter.default
        let observers = [UIApplication.didReceiveMemoryWarningNotification, UIApplication.willResignActiveNotification].map {
            center.addObserver(forName: $0, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.current?.cancel() }
            }
        }
        defer { for observer in observers { center.removeObserver(observer) } }
        var started = false
        do {
            guard let input = try await Self.worker({
                try check()
                return self.plan(jar: jar, api: api, source: source, config: config)
            }) else { return }
            while Self.canRun {
                let offset = progress.next
                started = true
                let start = ProcessInfo.processInfo.systemUptime
                let reply = try await Self.worker {
                    try check()
                    var request = input
                    request["from"] = offset
                    return try LocalJarHost.convertAhead(request)
                }
                let duration = ProcessInfo.processInfo.systemUptime - start
                Self.totalTime += duration
                let delay = progress.delay(after: reply, duration: duration)
                Self.budgets[directory] = progress
                guard let delay, Self.canRun else { break }
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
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

    func schedule(host: LocalJarHost, jar: URL, api: String, source: String, config: TVBoxConfig,
                  check: @escaping () throws -> Void) {
        #if STV_LOCAL_JAR
        guard host === LocalJarHost.shared else { return }
        Task { @MainActor in
            let previous = Self.current
            previous?.cancel()
            Self.current = Task { @MainActor in
                await previous?.value
                guard Self.canRun else { return }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                await prepare(jar: jar, api: api, source: source, config: config, check: check)
            }
        }
        #endif
    }
}
