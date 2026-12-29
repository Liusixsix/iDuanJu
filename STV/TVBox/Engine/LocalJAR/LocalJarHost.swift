import Foundation
#if STV_LOCAL_JAR
import TVAppleRuntime
#endif

/// Gnoix's in-process JSON ABI. No HTTP control endpoint or second device.
final class LocalJarHost: JarHost {
    typealias Invoke = (String) throws -> String
    static let shared = LocalJarHost(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("tvbox/zero-v2", isDirectory: true))

    private static let resources: URL? = {
        guard let root = Bundle.main.resourceURL,
              ["lib/lib/modules", "JavaHost/host.jar", "JavaHost/apple-bindings.jar"].allSatisfy({
                  FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
              }) else { return nil }
        return root
    }()

    static var isAvailable: Bool {
        #if STV_LOCAL_JAR
        return !TVAppleRuntimeHasFailed() && resources != nil
        #else
        return false
        #endif
    }

    static var unavailableReason: String {
        #if targetEnvironment(simulator)
        return "本机 JAR 仅支持 iOS 17 及以上真机，模拟器无法运行"
        #elseif STV_LOCAL_JAR
        return TVAppleRuntimeHasFailed() ? "本机 JAR 引擎启动失败，请重新启动应用" : "本机 JAR 资源不完整，请重新安装"
        #else
        return "此版本未内置本机 JAR 引擎"
        #endif
    }

    static var statusText: String {
        #if STV_LOCAL_JAR
        if isAvailable { return TVAppleRuntimeIsStarted() ? "OpenJDK Zero · 运行中" : "OpenJDK Zero · 首次使用时启动" }
        #endif
        return unavailableReason
    }

    private static func native(_ json: String) throws -> String {
        #if STV_LOCAL_JAR
        guard !Thread.isMainThread, Thread.current.stackSize >= 8 << 20 else { throw TVBoxError("本机 JAR 需要独立工作线程") }
        guard let root = resources, !TVAppleRuntimeHasFailed() else { throw TVBoxError(unavailableReason) }
        guard let result = TVAppleRuntimeRequest(root.path, json) else { throw TVBoxError("本机 JAR 引擎没有响应") }
        defer { free(result) }
        guard let string = String(validatingUTF8: result) else { throw TVBoxError("JAR 返回了无效文本") }
        return string
        #else
        throw TVBoxError(unavailableReason)
        #endif
    }

    let archive: JarArchive
    let directory: URL
    private let adapter: Invoke?
    // Queue before SpiderSession starts its timer. Keep a native bound as well
    // for blocking proxy calls and native work that outlives a cancelled task.
    private static let concurrency = 2
    let operations = AsyncGate(LocalJarHost.concurrency)
    private let slots = DispatchSemaphore(value: LocalJarHost.concurrency)

    init(directory: URL, invoke: Invoke? = nil) {
        self.directory = directory
        archive = JarArchive(directory: directory.appendingPathComponent("archives"))
        adapter = invoke
    }

    let supportsParsers = false
    func parse(jar: String, method: String, args: [Any]) throws -> String {
        throw TVBoxError("本机 JAR 引擎暂不支持独立的 jsonExt / jsonExtMix 解析")
    }

    func spider(site: TVBoxSite, jar: String, repo: RepoRuntime, http: TVBoxHttp, uid: String, port: @escaping () -> Int) throws -> Spider {
        guard site.kind == .jar else { throw TVBoxError("不是 csp_ 站点") }
        guard adapter != nil || Self.isAvailable else { throw TVBoxError(Self.unavailableReason) }
        try LocalJarAuthorization.verify(repo, source: jar)
        return LocalJarSpider(self, repo, site, jar, http, uid, port)
    }

    /// Calls execute on SpiderSession's 8 MiB thread. Bound JVM pressure during multi-site searches.
    func request(_ input: [String: Any], check: () throws -> Void) throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        while slots.wait(timeout: .now() + .milliseconds(100)) != .success { try check() }
        defer { slots.signal() }
        try check()
        let reply = try (adapter ?? Self.native)(json)
        try check()
        return try Self.decode(reply)
    }

    static func decode(_ raw: String) throws -> String {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            throw TVBoxError("本机 JAR 返回格式错误")
        }
        let code = obj["errorCode"] as? String ?? ""
        let message = obj["error"] as? String ?? ""
        if !code.isEmpty || !message.isEmpty {
            if code.lowercased().contains("cancel") { throw CancellationError() }
            throw TVBoxError("本机 JAR 运行失败，" + String((message.isEmpty ? code : message).prefix(350)))
        }
        guard let result = obj["result"], !(result is NSNull) else { throw TVBoxError("JAR 站点没有返回结果") }
        if let text = result as? String { return text }
        guard JSONSerialization.isValidJSONObject(result) else { throw TVBoxError("JAR 站点结果格式错误") }
        return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
    }

    /// Cancellation must have its own lane even when both execution slots are busy.
    func cancel(_ id: String) {
        #if STV_LOCAL_JAR
        // A queued request can be cancelled before the first native call.
        if adapter == nil && !TVAppleRuntimeIsStarted() { return }
        #endif
        let thread = Thread { [adapter] in
            guard let data = try? JSONSerialization.data(withJSONObject: ["command": "cancel", "request": id]) else { return }
            _ = try? (adapter ?? Self.native)(String(decoding: data, as: UTF8.self))
        }
        thread.name = "tvbox-jar-cancel"
        thread.stackSize = 8 << 20
        thread.start()
    }
}
