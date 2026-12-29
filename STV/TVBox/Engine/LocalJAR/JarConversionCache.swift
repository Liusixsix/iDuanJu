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
        for site in config.sites where site.kind == .jar && config.jarOf(site) == source {
            add(site.api)
            if names.count >= 6 { break }
        }
        guard !names.isEmpty else { return nil }
        return ["command": "convertAhead", "jar": jar.path, "conversionCache": directory.path,
                "spiders": names, "from": 0, "batch": 2, "limit": 12]
    }

    #if STV_LOCAL_JAR
    // Main queue only. ConvertAhead stores one process-wide plan, so never overlap jobs.
    private static var attempted = Set<URL>()
    private static var busy = false
    #endif

    func schedule(host: LocalJarHost, jar: URL, api: String, source: String, config: TVBoxConfig,
                  check: @escaping () throws -> Void) {
        #if STV_LOCAL_JAR
        guard host === LocalJarHost.shared else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard UIApplication.shared.applicationState == .active, !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                  TVAppleRuntimeIsStarted(), !TVAppleRuntimeHasFailed(),
                  !Self.busy, Self.attempted.insert(directory).inserted else { return }
            Self.busy = true
            let worker = Thread {
                defer { DispatchQueue.main.async { Self.busy = false } }
                do {
                    try check()
                    guard let input = plan(jar: jar, api: api, source: source, config: config) else { return }
                    // One small batch. JavaHost yields to foreground requests, streams
                    // and heap pressure. Drop the mapped plan even on a partial batch.
                    defer { _ = try? host.request(["command": "convertAhead", "action": "release"], check: {}) }
                    _ = try host.request(input, check: check)
                } catch {
                    // Optional work. A later foreground call still converts on demand.
                }
            }
            worker.name = "tvbox-jar-conversion"
            worker.stackSize = 8 << 20
            worker.qualityOfService = .background
            worker.start()
        }
        #endif
    }
}
