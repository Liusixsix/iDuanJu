import ImageIO
import SwiftUI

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
    private(set) var rows: [Row] = []
    private(set) var notice = ""
    private(set) var waiting = false
    private var placeholder = false
    private var visited = 0
    private var images = 0
    var hasImage: Bool { images > 0 }

    init(_ raw: String) {
        guard raw.utf8.count <= 1_048_576,
              let reply = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? Object else {
            notice = "无法显示此站点的设置"
            return
        }
        let notices = (reply["notices"] as? [String] ?? []).prefix(4).compactMap(Self.text)
        let message = ["msg", "toast", "message", "error"].compactMap { Self.text(reply[$0]) }.first
        notice = (notices + [message].compactMap { $0 }).joined(separator: "\n")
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
            guard images < 2, let image = Self.thumbnail(png) else { return }
            images += 1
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
    typealias Send = ([String: Any]) async throws -> String
    let site: String
    @Published private(set) var page = JarSettingsPage("{}")
    @Published private(set) var busy = false
    @Published private(set) var revision = 0
    var foreground = true
    private let loginMenu: Bool
    @Published private(set) var showQuarkHint = false
    private var send: Send?

    init(_ site: String, loginMenu: Bool = false, send: @escaping Send) {
        self.loginMenu = loginMenu
        self.site = site
        self.send = send
    }

    func update(_ event: JarSettingsPage.Event) async {
        guard let send, foreground, event == .poll || page.rows.contains(where: { $0.action == event }) else { return }
        await load { try await send(event.fields) }
    }

    func load(automatic: Bool = false, _ request: () async throws -> String) async {
        guard !busy, send != nil else { return }
        busy = true
        defer { busy = false }
        let raw = try? await request()
        guard send != nil else { return }
        var next = JarSettingsPage(raw ?? "")
        if next.waiting { next.waitForWindow(previous: page.waiting ? page.notice : "") }
        page = next
        if !automatic {
            showQuarkHint = false
            revision += 1
        }
        if page.rows.isEmpty { await close() }
    }

    /// Only poll the existing window. Never replay a tap or the plugin action.
    /// The first frames may be empty or show a menu, a toast or a spinning loader.
    func followChanges(_ turn: Int, pause: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) async {
        let limit = ContinuousClock.now + .seconds(180)
        var attempts = 10
        for _ in 0..<90 {
            guard turn == revision, foreground, send != nil, !Task.isCancelled else { return }
            guard ContinuousClock.now < limit, page.hasImage || attempts > 0 else { break }
            attempts = page.hasImage ? 3 : attempts - 1
            do { try await pause(page.hasImage ? 2_000_000_000 : 750_000_000) } catch { return }
            guard turn == revision, foreground, let send, !Task.isCancelled else { return }
            await load(automatic: true) { try await send(JarSettingsPage.Event.poll.fields) }
        }
        guard turn == revision, foreground, !busy, send != nil, !Task.isCancelled else { return }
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
            else if !panel.page.rows.isEmpty {
                Button { Task { await panel.update(.poll) } } label: { MiniButtonLabel(title: "刷新") }
            }
        }, content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if !panel.page.notice.isEmpty {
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
        if let image = row.image, phase == .active {
            // Reuse one local QR scan while the host returns the same image.
            JarQuarkOpenButton(image: image).id(row.imageID).frame(maxWidth: .infinity)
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
