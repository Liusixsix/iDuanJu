import ImageIO
import SwiftUI

enum JarSettingsLogin: String {
    case waiting = "正在等待夸克登录二维码…"
    case scan = "请用夸克扫码，并在客户端确认授权"
    case confirming = "正在等待站点确认登录，可手动刷新"
    case success = "站点已确认夸克登录成功"
    case failed = "夸克登录失败，请重新选择登录"
    case expired = "二维码已失效，请重新选择登录"
    case timeout = "未收到登录确认，请刷新状态或重新登录"

    var finished: Bool { self == .success || self == .failed || self == .expired || self == .timeout }

    // Only a plugin notification can confirm a login. Titles such as
    // “已登录＋启用中”, clicks, navigation and empty windows never do.
    static func signal(_ message: String) -> Self? {
        let value = message.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        func matches(_ pattern: String) -> Bool {
            let prefix = #"^(?:(?:夸克|夸父|quark)(?:网盘|云盘)?[：:]?)?"#
            return value.range(of: prefix + pattern + #"($|[！!。.,，：:])"#,
                               options: [.regularExpression, .caseInsensitive]) != nil
        }
        if matches(#"(?:扫码)?(?:登[录陆]|授权)成功"#) { return .success }
        if matches(#"(?:扫码)?(?:登[录陆]|授权|扫码)(?:失败|被拒绝|已取消)"#) { return .failed }
        if matches(#"(?:(?:登[录陆])?二维码|登[录陆])(?:已)?(?:过期|失效)"#) { return .expired }
        if matches(#"(?:扫码|登[录陆]|授权)(?:已)?超时"#) { return .timeout }
        if matches(#"(?:已扫码|扫码成功|等待确认)"#) { return .confirming }
        return nil
    }
}

/// Only render the frontmost PluginWindows dialog. Never forward arbitrary events,
/// clipboard contents, links, form values or Android intents to the system.
struct JarSettingsPage {
    enum Event: Equatable {
        case click(Int, Int), item(Int, Int), poll, closeAll

        var fields: [String: Any] {
            switch self {
            case .click(let window, let view): return ["kind": "click", "window": window, "view": view]
            case .item(let window, let index): return ["kind": "item", "window": window, "index": index]
            case .poll: return ["kind": "poll"]
            case .closeAll: return ["kind": "closeAll"]
            }
        }
    }

    struct Row {
        let text: String
        var action: Event?
        var selected = false
        var image: CGImage?
        var imageID: String?
    }

    private typealias Object = [String: Any]
    fileprivate(set) var rows: [Row] = []
    private(set) var signal: JarSettingsLogin?
    private(set) var notice = ""
    private(set) var waiting = false
    private var placeholder = false
    private var visited = 0
    var hasImage: Bool { rows.contains { $0.image != nil } }

    init(_ raw: String) {
        guard raw.utf8.count <= 1_048_576,
              let reply = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Object else {
            notice = "无法显示此站点的设置"
            return
        }
        let notices = (reply["notices"] as? [String] ?? []).suffix(32).compactMap(Self.text)
        let messages = ["msg", "toast", "message"].compactMap { Self.text(reply[$0]) }
        let error = Self.text(reply["error"])
        notice = (notices.suffix(4) + [error ?? messages.first].compactMap { $0 }).joined(separator: "\n")
        let signals = (notices + messages).compactMap(JarSettingsLogin.signal)
        signal = signals.last(where: { $0.finished }) ?? signals.last
        if let error { signal = JarSettingsLogin.signal(error).flatMap { $0 == .success ? nil : $0 } }
        let ui = reply["ui"] as? Object
        if let window = (ui?["windows"] as? [Object])?.last, let id = Self.id(window["id"]) {
            if let title = Self.text(window["title"]) { rows.append(Row(text: title)) }
            node(window["header"], window: id)
            if let body = Self.text(window["message"]) { rows.append(Row(text: body)) }
            node(window["root"], window: id)
            for (index, item) in (window["items"] as? [Object] ?? []).prefix(64).enumerated() {
                guard let label = Self.text(item["text"]) else { continue }
                rows.append(Row(text: label, action: .item(id, index), selected: item["checked"] as? Bool == true))
            }
            for button in (window["buttons"] as? [Object] ?? []).prefix(3) {
                guard let label = Self.text(button["text"]), let view = Self.id(button["id"]),
                      button["enabled"] as? Bool != false else { continue }
                rows.append(Row(text: label, action: .click(id, view)))
            }
        }
        if rows.isEmpty {
            let links = ui?["links"] as? [Any] ?? []
            let windows = ui?["windows"] as? [Any]
            // An Android action can close its menu before its network request
            // opens the next dialog. A not-yet-populated ImageView is also common.
            waiting = (windows?.isEmpty == true || placeholder) && links.isEmpty && reply["error"] == nil
            if notice.isEmpty && !waiting {
                notice = links.isEmpty && windows == nil ? "操作已结束" : "此设置需要 Android 界面或外部应用"
            }
        }
    }

    mutating func waitForWindow(previous: String) {
        if notice.isEmpty { notice = previous }
        rows = [Row(text: "正在等待站点响应…")]
    }

    mutating func endWait() {
        rows = []
        waiting = false
        if notice.isEmpty { notice = "站点没有返回新的设置窗口" }
    }

    private static func id(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let id = value as? Int, (0...Int(Int32.max)).contains(id) else { return nil }
        return id
    }

    private static func text(_ value: Any?) -> String? {
        guard let s = (value as? String)?.trimmed, !s.isEmpty, s.utf8.count <= 1024,
              s.range(of: #"(?i)://|cookie|token|authorization|bearer|password|secret|密码|密钥|令牌|[a-z0-9_+/=-]{48}"#,
                      options: .regularExpression) == nil else { return nil }
        return s
    }

    private mutating func node(_ value: Any?, window: Int, depth: Int = 0, parent: Event? = nil, enabled: Bool = true) {
        guard depth < 12, visited < 128, let node = value as? Object,
              node["secure"] as? Bool != true, let type = node["type"] as? String else { return }
        visited += 1
        let active = enabled && node["enabled"] as? Bool != false
        // Android list rows often put the listener on a layout around the label.
        // An explicit listener on a child takes precedence over the parent.
        var action = active ? parent : nil
        if active && node["tappable"] as? Bool == true {
            action = Self.id(node["id"]).map { .click(window, $0) }
        }
        switch type {
        case "stack", "scroll", "radios":
            let children = node["children"] as? [Object] ?? []
            if children.isEmpty { placeholder = true }
            for child in children.prefix(128) {
                self.node(child, window: window, depth: depth + 1, parent: action, enabled: active)
            }
        case "text", "button", "radio", "check", "switch":
            guard let label = Self.text(node["text"]) else { return }
            let selected = node["checked"] as? Bool ?? node["selected"] as? Bool ?? false
            rows.append(Row(text: label, action: action, selected: selected))
        case "progress", "view":
            placeholder = true
        case "image":
            guard let png = node["image"] as? String, !png.isEmpty else { placeholder = true; return }
            guard rows.filter({ $0.image != nil }).count < 2, let image = Self.thumbnail(png) else { return }
            rows.append(Row(text: "站点图片", action: action, image: image, imageID: LocalJarAuthorization.digest(png)))
        default: break
        }
    }

    private static func thumbnail(_ png: String) -> CGImage? {
        guard png.utf8.count <= 524_288, let data = Data(base64Encoded: png),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...1536).contains(w), (1...1536).contains(h) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640
        ] as CFDictionary)
    }
}

@MainActor
final class JarSettingsPanel: ObservableObject, Identifiable {
    typealias Send = @MainActor ([String: Any]) async throws -> String
    let site: String
    @Published private(set) var page = JarSettingsPage("{}")
    @Published private(set) var busy = false
    @Published private(set) var revision = 0
    var foreground = true {
        didSet {
            if foreground, let expires, .now >= expires {
                finishLogin(.timeout)
                page.rows.removeAll { $0.image != nil }
            }
        }
    }
    private let loginMenu: Bool
    @Published private(set) var showQuarkHint = false
    @Published private(set) var login: JarSettingsLogin?
    private(set) var verified: URL?
    private var codeID: String?
    private var invalidated = Set<String>()
    private var otherImages = Set<String>()
    private var scanConfirmed = false
    private var expires: ContinuousClock.Instant?
    private var poll: Task<Void, Never>?
    private let onQuarkSignedIn: (@MainActor () -> Void)?
    private var send: Send?

    init(_ site: String, loginMenu: Bool = false, onQuarkSignedIn: (@MainActor () -> Void)? = nil, send: @escaping Send) {
        self.loginMenu = loginMenu
        self.onQuarkSignedIn = onQuarkSignedIn
        self.site = site
        self.send = send
    }

    func update(_ event: JarSettingsPage.Event) async {
        // A slow poll must not swallow a tap. Recheck both ID and label after it returns.
        let label = page.rows.first { $0.action == event }?.text
        if let poll { await poll.value }
        guard !busy, let send, foreground, !Task.isCancelled else { return }
        if event != .poll {
            guard let label, page.rows.contains(where: { $0.action == event && $0.text == label }) else { return }
            let quark = JarQuark.matches(label) || ["登录夸克", "夸克登录", "登陆夸克", "夸克登陆"].contains(label)
            let retry = login != nil && ["重试", "重新登录", "刷新二维码"].contains(label)
            invalidateCode()
            login = loginMenu && (quark || retry) ? .waiting : nil
        }
        await load { try await send(event.fields) }
    }

    func load(automatic: Bool = false, _ request: () async throws -> String) async {
        guard !busy, send != nil else { return }
        if !automatic { busy = true }
        defer { if !automatic { busy = false } }
        let raw = try? await request()
        guard send != nil else { return }
        var next = JarSettingsPage(raw ?? "")
        if loginMenu || login != nil || next.hasImage {
            await applyLogin(&next)
            guard send != nil else { return }
        }
        if next.waiting, login == nil { next.waitForWindow(previous: page.waiting ? page.notice : "") }
        page = next
        if !automatic {
            showQuarkHint = false
            revision += 1
        }
        if page.rows.isEmpty, login == nil { await close() }
    }

    private func invalidateCode() {
        if let codeID { invalidated.insert(codeID) }
        codeID = nil
        scanConfirmed = false
        verified = nil
        expires = nil
    }

    private func finishLogin(_ result: JarSettingsLogin) {
        invalidateCode()
        login = result
        showQuarkHint = false
        if result == .success { onQuarkSignedIn?() }
    }

    private func applyLogin(_ next: inout JarSettingsPage) async {
        // A new snapshot must never revive a retired QR or replace a confirmed result.
        if (login?.finished != true || login == .timeout) && !scanConfirmed {
            for row in next.rows {
                guard let image = row.image, let id = row.imageID, !invalidated.contains(id), !otherImages.contains(id) else { continue }
                if id == codeID { break }
                let link = await Task.detached(priority: .utility) { JarQuark.link(in: image) }.value
                guard send != nil else { return }
                guard let link else { otherImages.insert(id); continue }
                if let codeID { invalidated.insert(codeID) }
                codeID = id
                verified = link
                if expires == nil { expires = .now + .seconds(180) }
                login = .scan
                break
            }
        }
        if login == nil {
            // Other providers keep their own images without a Quark handoff.
            next.rows.removeAll { $0.imageID.map(invalidated.contains) == true }
            return
        }
        let stale = next.hasImage && !next.rows.contains { $0.imageID != nil && $0.imageID == codeID }
        if let state = login, !state.finished {
            if let result = next.signal, result.finished, !stale {
                finishLogin(result)
            } else if let expires, .now >= expires {
                finishLogin(.timeout)
            } else if next.signal == .confirming && !stale {
                scanConfirmed = true
                login = .confirming
                verified = nil
            } else if let codeID, !scanConfirmed {
                // An empty snapshot can be transient. Never leave a missing code
                // visible, but accept the same unexpired one if it returns.
                login = next.rows.contains { $0.imageID == codeID } ? .scan : .confirming
            }
        } else if login == .timeout, !stale, next.signal == .success {
            // A manual refresh may receive a late confirmation from this same session.
            finishLogin(.success)
        }
        next.rows.removeAll {
            if $0.image != nil { return login != .scan || $0.imageID != codeID }
            return login != nil && $0.action == nil && ($0.text.contains("扫码") || $0.text.contains("扫描"))
        }
    }

    /// Only poll the existing window. Never replay a tap or the plugin action.
    /// The first frames may be empty or show a menu, a toast or a spinning loader.
    func followChanges(_ turn: Int, pause: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) async {
        let limit = ContinuousClock.now + .seconds(180)
        var attempts = 10
        for _ in 0..<90 {
            guard turn == revision, foreground, send != nil, !Task.isCancelled else { return }
            if login?.finished == true { return }
            let watching = page.hasImage || login == .scan || login == .confirming
            guard ContinuousClock.now < limit, watching || attempts > 0 else { break }
            attempts = watching ? 3 : attempts - 1
            do { try await pause(watching ? 2_000_000_000 : 750_000_000) } catch { return }
            guard turn == revision, foreground, let send, !Task.isCancelled else { return }
            let pending = Task { await self.load(automatic: true) { try await send(JarSettingsPage.Event.poll.fields) } }
            poll = pending
            await pending.value
            poll = nil
        }
        guard turn == revision, foreground, !busy, send != nil, !Task.isCancelled else { return }
        if let login {
            if !login.finished {
                finishLogin(.timeout)
                page.rows.removeAll { $0.image != nil }
            }
            return
        }
        if loginMenu, !page.hasImage, !page.rows.contains(where: {
            $0.action != nil && !["取消", "关闭", "返回"].contains($0.text)
        }) {
            // A status heading from the plugin is not proof of a usable account.
            showQuarkHint = true
        }
        if page.waiting {
            page.endWait()
            await close()
        }
    }

    // PluginSession keeps settingOpen=true even when an action only produces a toast.
    func close() async {
        guard let send else { return }
        self.send = nil
        invalidateCode()
        page.rows.removeAll { $0.image != nil }
        // A cancelled poll must not cancel the cleanup request.
        await Self.cleanup(send).value
    }

    private nonisolated static func cleanup(_ send: @escaping Send) -> Task<Void, Never> {
        Task { _ = try? await send(JarSettingsPage.Event.closeAll.fields) }
    }

    deinit { if let send { _ = Self.cleanup(send) } }
}

struct JarSettingsView: View {
    @ObservedObject var panel: JarSettingsPanel
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let rows = panel.page.rows
        let revision = panel.revision
        DSSheet(title: "站点设置", subtitle: panel.site, trailing: {
            if panel.busy { ProgressView() }
            else if !panel.page.rows.isEmpty || panel.login != nil {
                Button { Task { await panel.update(.poll) } } label: { MiniButtonLabel(title: "刷新") }
            }
        }, content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let status = panel.login {
                        Text(status.rawValue).font(.headline)
                            .accessibilityIdentifier("tvbox.jar.login.status")
                        Text("此处登录由站点管理。如需在同一订阅和 JAR 内复用，请在详情或播放夸克线路时扫码，以 TVBox 配置中的保存状态为准。")
                            .font(.footnote).foregroundStyle(STVTheme.secondary)
                    } else if !panel.page.notice.isEmpty {
                        Text(verbatim: panel.page.notice).foregroundStyle(STVTheme.secondary)
                    }
                    if panel.showQuarkHint {
                        Text("站点暂未提供登录选项。可以返回影片页，选择“夸克”或“夸父”线路尝试扫码。")
                            .font(.footnote).foregroundStyle(STVTheme.secondary)
                    }
                    ForEach(rows.indices, id: \.self) { i in
                        row(rows[i])
                    }
                }
                .padding(20)
                .privacySensitive()
                .disabled(panel.busy)
            }
        }, footer: { EmptyView() })
        .dsSheetChrome()
        .onDisappear { Task { await panel.close() } }
        .task(id: revision) { await panel.followChanges(revision) }
        .compatOnChange(of: phase) { current in
            panel.foreground = current == .active
            if current == .active { Task { await panel.update(.poll) } }
        }
    }

    @ViewBuilder private func row(_ row: JarSettingsPage.Row) -> some View {
        if let action = row.action {
            Button { Task { await panel.update(action) } } label: {
                label(row).frame(minHeight: 44).contentShape(Rectangle())
            }
        } else { label(row) }
        if row.image != nil, phase == .active, let url = panel.verified {
            JarQuarkOpenButton(verified: url).id(row.imageID).frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func label(_ row: JarSettingsPage.Row) -> some View {
        if let image = row.image {
            Image(image, scale: 1, label: Text(row.text)).resizable().interpolation(.none).scaledToFit()
                .frame(maxWidth: 280, maxHeight: 280).frame(maxWidth: .infinity)
                .opacity(phase == .active ? 1 : 0)
        } else if row.action != nil {
            HStack {
                Text(verbatim: row.text).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: row.selected ? "checkmark" : "chevron.right")
            }
        } else {
            Text(verbatim: row.text).foregroundStyle(STVTheme.text)
        }
    }
}
