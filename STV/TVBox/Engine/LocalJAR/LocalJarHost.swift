import Foundation
#if STV_LOCAL_JAR
import TVAppleRuntime
import UIKit
#endif

/// The process has one JVM. Only start the bundled runtime here, never a site's
/// code. Cancelling a waiter must not cancel another site's startup or retry a
/// failed JNI_CreateJavaVM in the same process.
final class JarVMStartup {
    private enum State { case idle, starting, ready, failed }
    private let condition = NSCondition()
    private var state = State.idle
    private let start: () -> Bool

    init(_ start: @escaping () -> Bool) { self.start = start }

    var isIdle: Bool {
        condition.lock(); defer { condition.unlock() }
        return state == .idle
    }

    func begin(authorization: LocalJarAuthorization.Verifier? = nil) {
        condition.lock()
        guard state == .idle else { condition.unlock(); return }
        let finish: ((Bool) -> Void)?
        do { finish = try authorization?.enter() }
        catch { condition.unlock(); return }
        state = .starting
        condition.unlock()
        let thread = Thread { [self] in
            let began = ProcessInfo.processInfo.systemUptime
            let ok = start()
            finish?(!ok)
            JarTiming.record(.vmStart, since: began, success: ok)
            condition.lock()
            state = ok ? .ready : .failed
            condition.broadcast()
            condition.unlock()
        }
        thread.name = "tvbox-jvm-start"
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Called on the spider worker. Recheck authorization outside the lock,
    /// including after the VM becomes available.
    func wait(check: () throws -> Void) throws {
        while true {
            try check()
            condition.lock()
            let current = state
            if current == .starting { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05)) }
            condition.unlock()
            switch current {
            case .ready: return
            case .starting: continue
            case .idle, .failed: throw TVBoxError("本机 JAR 引擎启动失败，请重新启动应用")
            }
        }
    }
}

/// Gnoix's in-process JSON ABI. No HTTP control endpoint or second device.
final class LocalJarHost: JarHost {
    typealias Invoke = (String) throws -> String
    static let shared = LocalJarHost(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("tvbox/" + TVBoxCache.jarDirectory, isDirectory: true))

    private static let resources: URL? = {
        guard let root = Bundle.main.resourceURL,
              ["lib/lib/modules", "JavaHost/host.jar", "JavaHost/apple-bindings.jar"].allSatisfy({
                  FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
              }) else { return nil }
        return root
    }()

    private static let nativeStartup = JarVMStartup {
        #if STV_LOCAL_JAR
        guard let root = resources, !TVAppleRuntimeHasFailed() else { return false }
        return TVAppleRuntimeEnsureStarted(root.path)
        #else
        return false
        #endif
    }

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

    let vault: JarQuarkVault
    /// JavaHost checks inFlight and active streams between conversions. Do not
    /// let low-priority class conversion take either foreground request slot,
    /// and never allow this path to start Java or run a spider.
    static func convertAhead(_ input: [String: Any]) throws -> String {
        #if STV_LOCAL_JAR
        guard input["command"] as? String == "convertAhead",
              TVAppleRuntimeIsStarted(), !TVAppleRuntimeHasFailed() else { throw CancellationError() }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        let reply = try native(json)
        if input["action"] as? String == "release" { return "" }
        return try decode(reply)
        #else
        throw CancellationError()
        #endif
    }

    let archive: JarArchive
    let startup: JarVMStartup?
    let directory: URL
    private let adapter: Invoke?
    let splitHome: Bool
    let prepareActivity: Bool
    // Queue before SpiderSession starts its timer. Keep a native bound as well
    // for blocking proxy calls and native work that outlives a cancelled task.
    private static let concurrency = 2
    let operations = JarRequestGate(LocalJarHost.concurrency)
    // A batch of searches / probes must never occupy both native slots.
    let background = AsyncGate(LocalJarHost.concurrency - 1)
    private let slots = DispatchSemaphore(value: LocalJarHost.concurrency)

    // A hint only. JavaHost owns eviction and can hold at most two runtimes.
    // A new generation prevents a sibling reopening the same runtime from
    // making its old sessions appear ready again.
    private let warmthLock = NSLock()
    private var recent: [(key: String, generation: UUID)] = []
    private var memoryWarning: NSObjectProtocol?

    init(directory: URL, vault: JarQuarkVault = .shared, prepareActivity: Bool = false,
         startup: JarVMStartup? = nil, splitHome: Bool = false, invoke: Invoke? = nil) {
        self.vault = vault
        self.directory = directory
        archive = JarArchive(directory: directory.appendingPathComponent("archives"))
        adapter = invoke
        self.splitHome = invoke == nil
            ? Bundle.main.url(forResource: "split-home-v1", withExtension: nil, subdirectory: "LocalJAR") != nil
            : splitHome
        self.startup = invoke == nil ? Self.nativeStartup : startup
        self.prepareActivity = invoke == nil || prepareActivity
        #if STV_LOCAL_JAR
        if invoke == nil {
            memoryWarning = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.forgetWarmth() }
        }
        #endif
    }

    deinit {
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    func forgetWarmth() {
        warmthLock.lock()
        recent.removeAll()
        warmthLock.unlock()
    }

    func recordUse(_ key: String) -> UUID {
        warmthLock.lock(); defer { warmthLock.unlock() }
        let generation = recent.first { $0.key == key }?.generation ?? UUID()
        recent.removeAll { $0.key == key }
        recent.append((key, generation))
        if recent.count > 2 { recent.removeFirst() }
        return generation
    }

    func isWarm(_ generation: UUID) -> Bool {
        warmthLock.lock(); defer { warmthLock.unlock() }
        return recent.contains { $0.generation == generation }
    }

    let supportsParsers = false
    func parse(jar: String, method: String, args: [Any]) throws -> String {
        throw TVBoxError("本机 JAR 引擎暂不支持独立的 jsonExt / jsonExtMix 解析")
    }

    func spider(site: TVBoxSite, jar: String, repo: RepoRuntime, http: TVBoxHttp, uid: String, port: @escaping () -> Int) throws -> Spider {
        guard site.kind == .jar else { throw TVBoxError("不是 csp_ 站点") }
        guard adapter != nil || Self.isAvailable else { throw TVBoxError(Self.unavailableReason) }
        return try LocalJarSpider(self, repo, site, jar, http, uid, port)
    }

    /// Calls execute on SpiderSession's 8 MiB thread. Bound JVM pressure during multi-site searches.
    func request(_ input: [String: Any], authorization: LocalJarAuthorization.Verifier,
                 check: () throws -> Void) throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        while slots.wait(timeout: .now() + .milliseconds(100)) != .success { try check() }
        defer { slots.signal() }
        try check()
        let reply = try authorization.run { try (adapter ?? Self.native)(json) }
        try check()
        return try Self.decode(reply, directMedia: input["command"] as? String == "directMedia")
    }

    /// Even a successful JavaHost envelope may contain a plugin error.
    static func sourceFailure(_ root: JSONObject, site: String, stage: String, fallback: String) -> TVBoxError {
        let error = root.string("error").trimmed
        let hint = ["0", "1", "true", "false", "null"].contains(error.lowercased()) ? "" : error
        let reason = J.firstNonEmpty(hint, root.string("msg"), root.string("message"))
        if let known = knownFailure(root.string("errorCode"), reason, status: root["status"] as? Int) {
            return known
        }
        // Keep short localized plugin hints, never opaque data or addresses.
        let safe = reason.range(of: #"^[\p{Han}，。：！、 ]{1,80}$"#, options: .regularExpression) != nil
        return TVBoxError("「\(site)」\(stage)\(safe ? reason : fallback)")
    }

    private static func knownFailure(_ code: String, _ message: String, status: Int? = nil) -> TVBoxError? {
        let reason = (code + " " + message).lowercased()
        if code == "source_http", let status, (100...599).contains(status) {
            return TVBoxError("站点返回 HTTP \(status)，未取得可用内容，请稍后再试或换站")
        }
        if reason.contains("unknownhost") || reason.contains("unable to resolve host") {
            return TVBoxError("无法解析站点域名，请检查网络或更换站点")
        }
        if reason.contains("child processes are unavailable") || reason.contains("cannot run program") {
            return TVBoxError("此插件需要启动外部程序，iOS 不支持此操作，请更换站点")
        }
        if reason.contains("stringindexoutofbounds") || reason.contains("jsonexception") {
            return TVBoxError("插件未能解析站点返回的数据，请更新订阅或更换站点")
        }
        if code == "source_empty" || reason.contains("emptycontent") || reason.contains("returned no content") || reason.contains("no video details") {
            return TVBoxError("站点没有返回有效内容，请换一个站点或线路")
        }
        if reason.contains("timeout") || reason.contains("timed out") || reason.contains("deadline") {
            return TVBoxError("站点请求超时，请重试或切换线路")
        }
        if code == "source_network" || reason.contains("connectexception") || reason.contains("network request") || reason.contains("connection refused") {
            if reason.contains("127.0.0.1") || reason.contains("localhost") {
                return TVBoxError("插件依赖的本机服务未能连接，请更换站点")
            }
            return TVBoxError("无法连接站点，请检查网络或更换来源")
        }
        if reason.contains("android_screen") || reason.contains("android.app.activity") || reason.contains("startactivity") {
            return TVBoxError("这条线路需要未适配的安卓界面，请选择其他线路")
        }
        if reason.contains("login") || reason.contains("sign in") || reason.contains("signed in") || reason.contains("登录") {
            return TVBoxError("该线路需要网盘登录，请重试扫码或更换线路")
        }
        if reason.contains("busy") || reason.contains("stuck") {
            return TVBoxError("该站点还在处理上一个请求，请稍后重试")
        }
        return nil
    }

    // NativeProbe keeps the top-level Java exception even when an HTTP
    // failure is attached as a cause. A 403 alone is never a retry signal.
    static let missingEndpoint = TVBoxError("插件未取得完整的站点地址，请稍后再试")

    private static func failure(_ code: String, _ message: String, status: Int?) -> TVBoxError {
        if ["", "plugin_crash", "plugin_message", "source_http"].contains(code),
           message.contains("IllegalArgumentException: Expected URL scheme 'http' or 'https' but no scheme was found") {
            return missingEndpoint
        }
        if let known = knownFailure(code, message, status: status) { return known }
        // Do not display plugin URLs or credentials in a player error.
        let hint = message.isEmpty ? code : message
        let reason = hint.lowercased()
        if reason.contains("://") || reason.contains("token") || reason.contains("cookie") || reason.contains("ticket") || reason.contains("password") {
            return TVBoxError("站点解析失败，请切换线路")
        }
        return TVBoxError("本机 JAR 运行失败，" + String(hint.prefix(180)))
    }

    static func decode(_ raw: String, directMedia: Bool = false) throws -> String {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            throw TVBoxError("本机 JAR 返回格式错误")
        }
        let code = obj["errorCode"] as? String ?? ""
        let message = obj["error"] as? String ?? ""
        if !code.isEmpty || !message.isEmpty {
            if code.lowercased().contains("cancel") { throw CancellationError() }
            throw failure(code, message, status: obj["status"] as? Int)
        }
        // A directMedia miss is an explicit JSON null after the spider has
        // already supplied a playback handle. Missing fields remain host errors.
        if directMedia, obj["result"] is NSNull { throw JarPlayback.noDirectMedia }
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
