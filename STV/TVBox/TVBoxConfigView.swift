import SwiftUI
import UniformTypeIdentifiers

/// TVBox 配置: import, configs and depots, trust, sites and live sources of the active config, network policy and local JAR permissions.
struct TVBoxConfigView: View {
    @ObservedObject private var store = TVBoxStore.shared
    @ObservedObject private var gate = SourceGate.shared
    @State private var url = ""
    @State private var busy: String?
    @State private var notice: TVBoxNotice?
    @State private var panel: Panel?
    @State private var depot: DepotPick?
    /// Runs once the open sheet is gone (one presentation at a time).
    @State private var after: (() -> Void)?
    @State private var asking: TVBoxRepo?
    @State private var renaming: TVBoxRepo?
    @State private var newName = ""
    @State private var removing: TVBoxRepo?
    @State private var picking = false
    @State private var tab: ListTab = .sites
    @State private var query = ""
    @State private var authorizing: TVBoxRepo?

    private enum ListTab: CaseIterable { case sites, lives }

    private enum Panel: Identifiable {
        case paste, manual, depot, menu(TVBoxRepo), parse, doh
        var id: String {
            switch self {
            case .paste: return "paste"
            case .manual: return "manual"
            case .depot: return "depot"
            case .menu(let r): return "menu." + r.id
            case .parse: return "parse"
            case .doh: return "doh"
            }
        }
    }

    /// `owner`: the persisted depot the entries belong to (nested lists are not kept).
    private struct DepotPick { let depot: DepotRecord; let owner: DepotRecord; let nested: Bool }

    var body: some View {
        let repo = store.activeRepo
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    importing
                    if !store.state.depots.isEmpty { depots.padding(.top, 24) }
                    if !store.repos.isEmpty { repos(repo).padding(.top, 24) }
                    else if store.loaded {
                        DSEmptyState("还没有配置", systemImage: "tray", message: "支持明文、Base64 / AES 加密、多仓、HTTP 与 IP 地址；导入只下载配置本身，不会逐个验证站点。")
                    }
                    if let repo { active(repo) }
                    network.padding(.top, 24)
                    if repo?.hasJar != true {
                        TVBoxJarSection(repo: repo, authorizing: $authorizing).padding(.top, 24)
                    }
                }
                .padding(.top, 4).padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.immediately)
            .tvboxShot("list") { proxy.scrollTo("tabs", anchor: .top) }
        }
        .dsNavigation("TVBox 配置")
        .animation(DS.panel, value: busy)
        .sheet(item: $panel, onDismiss: { let f = after; after = nil; f?() }) { p in content(of: p, repo) }
        .tvboxTrustDialog($asking)
        .tvboxJarDialog($authorizing)
        .modifier(RenameDialog(repo: $renaming, name: $newName))
        .modifier(RemoveDialog(repo: $removing))
        .tvboxShot("menu") { if let r = store.activeRepo { panel = .menu(r) } }
        .tvboxShot("rename") { newName = store.activeRepo?.name ?? ""; renaming = store.activeRepo }
        .tvboxShot("paste") { panel = .paste }
        .tvboxShot("manual") { panel = .manual }
        .tvboxShot("parse") { panel = .parse }
        .compatOnChange(of: picking) { on in
            guard on else { return }
            picking = false
            Task {
                let urls = await SystemFilePicker.pick(types: [.json, .plainText, .data, .item])
                if let u = urls.first { importFile(u, removeTemp: true) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.tvbox.config")
    }

    // MARK: Import

    private var importing: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                DSTextField("配置、多仓或直播列表地址", text: $url, icon: "link", id: "tvbox.url")
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .submitLabel(.go).onSubmit(submit)
                Button(action: submit) {
                    ZStack {
                        PillButtonLabel(title: "导入", height: 46).opacity(busy == nil ? 1 : 0.5)
                        if busy != nil { DSSpinner(size: 18, tint: STVTheme.onAccent) }
                    }
                }
                .buttonStyle(PressScale())
                .disabled(busy != nil || url.trimmed.isEmpty).opacity(url.trimmed.isEmpty && busy == nil ? 0.4 : 1)
                .accessibilityIdentifier("tvbox.import")
            }
            LiquidGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    source("粘贴内容", "doc.on.clipboard", "tvbox.paste") { panel = .paste }
                    source("本地文件", "doc", "tvbox.file") { picking = true }
                    source("手动加站", "plus", "tvbox.manual") { panel = .manual }
                }
            }
            if let busy {
                HStack(spacing: 8) { DSSpinner(size: 14); Text(busy).dsFont(13, relativeTo: .footnote).foregroundStyle(STVTheme.secondary) }
            }
            if let notice {
                Text(notice.text).dsFont(13, relativeTo: .footnote).foregroundStyle(notice.bad ? STVTheme.accentWarm : STVTheme.secondary)
                    .lineSpacing(3).textSelection(.enabled).accessibilityIdentifier("tvbox.notice")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
    }

    private func source(_ title: String, _ icon: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button { DS.endEditing(); notice = nil; action() } label: { CapsuleLabel(title: title, icon: icon) }
            .buttonStyle(GlassPress())
            .accessibilityIdentifier(id)
    }

    private func submit() {
        let u = url.trimmed
        guard !u.isEmpty else { return }
        run("正在获取配置…") { try await store.importUrl(u) }
    }

    private func importFile(_ u: URL, removeTemp: Bool = false) {
        let name = u.lastPathComponent
        run("正在读取文件…") {
            let data = try await Task.detached { () throws -> Data in
                let scoped = u.startAccessingSecurityScopedResource()
                defer {
                    if scoped { u.stopAccessingSecurityScopedResource() }
                    if removeTemp { try? FileManager.default.removeItem(at: u) }
                }
                guard let d = try? Data(contentsOf: u, options: [.mappedIfSafe]) else { throw ProviderError.invalid("无法读取文件") }
                return d
            }.value
            return try await store.importLocal(data, fileName: name)
        }
    }

    private func run(_ what: String, owner: DepotRecord? = nil, _ work: @escaping @MainActor () async throws -> ImportResult) {
        guard busy == nil else { return }
        DS.endEditing()
        busy = what
        notice = nil
        Task {
            do { finish(try await work(), owner) } catch is CancellationError {} catch { notice = TVBoxNotice(text: tvboxErrorText(error), bad: true) }
            busy = nil
        }
    }

    private func finish(_ r: ImportResult, _ owner: DepotRecord?) {
        switch r {
        case .imported(let repo):
            url = ""
            notice = TVBoxNotice(text: "已导入「\(repo.name)」：\(repo.sites.count) 个站点 · \(repo.lives.count) 个直播源", bad: false)
            leave { if repo.needsTrust { asking = repo } }
        case .depot(let d, let nested):
            url = ""
            let pick = DepotPick(depot: d, owner: owner ?? d, nested: nested)
            if case .depot? = panel { depot = pick } else { leave { depot = pick; panel = .depot } }
        case .attachment(let name):
            notice = TVBoxNotice(text: "已保存 \(name)，本地配置可以用 ./\(name) 引用它", bad: false)
            leave {}
        }
    }

    /// Puts the open sheet away, then goes on.
    private func leave(_ then: @escaping () -> Void) {
        if panel == nil { then() } else { after = then; panel = nil }
    }

    // MARK: Lists

    private var depots: some View {
        DSSection("多仓") {
            ForEach(store.state.depots) { d in
                HStack(spacing: 8) {
                    Button { notice = nil; depot = DepotPick(depot: d, owner: d, nested: false); panel = .depot } label: {
                        DSRowLabel(title: d.name, subtitle: "\(d.entries.count) 个配置 · \(TVBoxUrl.host(d.url))").contentShape(Rectangle())
                    }
                    .buttonStyle(PressScale(scale: 0.99))
                    .accessibilityIdentifier("tvbox.depot.\(d.id)")
                    Button { run("正在更新多仓…") { try await store.importUrl(d.url, name: d.name) } } label: { MiniButtonLabel(title: "更新") }.buttonStyle(PressScale())
                    if !store.repos.contains(where: { $0.record.depot == d.id }) {
                        Button { withAnimation(DS.panel) { store.removeDepot(d.id) } } label: { MiniButtonLabel(title: "移除", tint: DSTone.danger, ground: DSTone.dangerSoft) }.buttonStyle(PressScale())
                    }
                }
                .dsRow()
            }
        }
    }

    private func repos(_ active: TVBoxRepo?) -> some View {
        DSSection("配置", footer: "点按切换，更多里可以刷新、改名、更改信任或删除。") {
            ForEach(store.repos) { r in repoRow(r, on: r.id == active?.id) }
        }
    }

    private func repoRow(_ r: TVBoxRepo, on: Bool) -> some View {
        HStack(spacing: 6) {
            Button { DS.tick(); withAnimation(DS.select) { store.select(r.id) } } label: {
                HStack(spacing: 10) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 19, weight: .regular)).foregroundStyle(on ? STVTheme.accent : STVTheme.tertiary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.name).dsFont(16, on ? .semibold : .medium).foregroundStyle(on ? STVTheme.accent : STVTheme.text).lineLimit(1)
                        Text(r.error ?? "\(r.sites.count) 站点 · \(r.lives.count) 直播 · \(Self.date(r.record.updatedAt))").dsFont(12, relativeTo: .caption)
                            .foregroundStyle(r.error == nil ? STVTheme.secondary : STVTheme.accentWarm).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if r.hasCode { DSStatus(text: r.trusted ? "已信任" : "未信任", tone: r.trusted ? .ok : .warn) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScale(scale: 0.99))
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityIdentifier("tvbox.repo.\(r.id)")
            Button { panel = .menu(r) } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(STVTheme.secondary).frame(width: 36, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .accessibilityLabel("更多").accessibilityIdentifier("tvbox.more.\(r.id)")
        }
        .dsRow(vertical: 6)
    }

    @ViewBuilder private func active(_ repo: TVBoxRepo) -> some View {
        if !repo.config.notice.isEmpty {
            DSSection("公告") {
                Text(repo.config.notice).dsFont(13, relativeTo: .footnote).foregroundStyle(STVTheme.secondary).lineSpacing(3).textSelection(.enabled).dsRow(vertical: 12)
            }
            .padding(.top, 24)
        }
        DSSection("当前配置 · \(repo.name)") {
            if repo.hasCode {
                DSToggleRow("信任这个配置", isOn: Binding(get: { repo.trusted }, set: { on in if on { asking = repo } else { store.setTrust(repo.id, .denied) } }), subtitle: Self.trustNote(repo))
                    .accessibilityIdentifier("tvbox.trust.switch")
            }
            if repo.config.parses.isEmpty {
                DSRow("默认解析", subtitle: "配置没有解析，使用网页嗅探")
            } else {
                DSRow("默认解析", subtitle: repo.record.parse.nonEmptyOr("自动（超级解析）"), chevron: true) { panel = .parse }
            }
        }
        .padding(.top, 24)
        if repo.hasJar {
            TVBoxJarSection(repo: repo, authorizing: $authorizing).padding(.top, 24)
        }
        DriveAccountSection(repoID: repo.id, hasJar: repo.hasJar).id("drives.\(repo.id)")
        tabs(repo).padding(.top, 24).id("tabs")
        if tab == .sites { sites(repo) } else { lives(repo) }
    }

    private static func trustNote(_ repo: TVBoxRepo) -> String {
        let scripts = repo.hasJar ? "每次启动应用都需单独启用 JAR，取消信任会撤销授权" : "允许运行此配置中的脚本"
        guard !PythonRuntime.isAvailable, repo.sites.contains(where: { $0.site.kind == .py }) else { return scripts }
        return "\(scripts)（\(PythonRuntime.missingMessage)）"
    }

    private func shown(_ repo: TVBoxRepo) -> [TVBoxSiteRef] {
        let q = query.trimmed
        return repo.sites.filter { s in
            (gate.unlocked || !s.site.adult) && !s.site.hide && (q.isEmpty || s.site.name.containsIgnoringCase(q) || s.site.api.containsIgnoringCase(q))
        }
    }

    private func tabs(_ repo: TVBoxRepo) -> some View {
        VStack(spacing: 10) {
            SegmentedTabs(items: ListTab.allCases, selection: $tab, label: { $0 == .sites ? "点播站点 \(repo.sites.count)" : "直播源 \(repo.lives.count)" }, idPrefix: "tvbox.config.tab")
            if tab == .sites, !repo.sites.isEmpty {
                HStack(spacing: 10) {
                    DSTextField("搜索站点", text: $query, icon: "magnifyingglass", id: "tvbox.config.search").autocorrectionDisabled().textInputAutocapitalization(.never)
                    TVBoxSpeedButton(meters: store.meters) { store.testSpeed(store.runnable(repo, store.visibleSites(repo, adult: gate.unlocked)).map(\.uid)) }
                }
            }
        }
        .padding(.horizontal, 16)
    }

    /// Straight children of the lazy stack: a config may list hundreds of sites.
    @ViewBuilder private func sites(_ repo: TVBoxRepo) -> some View {
        let list = shown(repo), first = list.first?.uid, last = list.last?.uid
        if !list.isEmpty {
            let on = list.reduce(0) { $0 + (repo.enabled($1.uid) ? 1 : 0) }
            HStack(spacing: 8) {
                let ready = list.filter { repo.enabled($0.uid) && repo.block($0.site.kind) == nil }.count
                Text("可运行 \(ready) · 已启用 \(on)/\(list.count)").dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary).monospacedDigit()
                Spacer(minLength: 0)
                if on < list.count { Button { DS.tick(); store.setAllEnabled(repo.id, list.map(\.uid), true) } label: { MiniButtonLabel(title: "全部启用") }.accessibilityIdentifier("tvbox.enableAll") }
                if on > 0 {
                    Button { DS.tick(); store.setAllEnabled(repo.id, list.map(\.uid), false) } label: { MiniButtonLabel(title: "全部停用", tint: STVTheme.secondary, ground: STVTheme.glass) }
                        .accessibilityIdentifier("tvbox.disableAll")
                }
            }
            .buttonStyle(PressScale())
            .padding(.horizontal, 20).padding(.vertical, 10)
        }
        ForEach(list) { s in
            TVBoxSiteRow(ref: s, block: repo.block(s.site.kind), meters: store.meters, isOn: Binding(get: { repo.enabled(s.uid) }, set: { store.setEnabled(repo.id, s.uid, $0) }))
                .tvboxSlice(first: s.uid == first, last: s.uid == last)
        }
        if list.isEmpty, !repo.sites.isEmpty { DSEmptyState("没有匹配的站点", systemImage: "magnifyingglass") }
    }

    @ViewBuilder private func lives(_ repo: TVBoxRepo) -> some View {
        let first = repo.lives.first?.uid, last = repo.lives.last?.uid
        Color.clear.frame(height: 10)
        ForEach(repo.lives) { l in
            let block = l.live.kind.flatMap { repo.block($0) }
            let note = l.live.kind == .jar ? "本机引擎暂不支持 JAR 直播" : (block?.note ?? l.live.url.nonEmptyOr(l.live.api.nonEmptyOr("配置内置")))
            TVBoxRow(title: l.live.name, note: note, warn: l.live.kind == .jar || block != nil) {
                if let kind = l.live.kind { TVBoxKindBadge(kind: kind) }
            } trailing: {
                DSSwitchControl(isOn: Binding(get: { repo.enabled(l.uid) }, set: { store.setEnabled(repo.id, l.uid, $0) }), label: "启用 \(l.live.name)")
            }
            .tvboxSlice(first: l.uid == first, last: l.uid == last)
        }
        if repo.lives.isEmpty { DSEmptyState("没有直播源", systemImage: "antenna.radiowaves.left.and.right") }
    }

    private var network: some View {
        DSSection("网络", footer: "默认只允许访问公网地址；配置本身来自局域网时，它也可以访问局域网里的资源。本机端口始终只开放给应用自己的代理。") {
            DSToggleRow("允许访问局域网", isOn: Binding(get: { store.state.allowLan }, set: { store.setAllowLan($0) }), subtitle: "家里的 NAS、局域网播放源需要打开")
                .accessibilityIdentifier("tvbox.lan")
            DSRow("安全 DNS", subtitle: store.dohError, value: store.state.doh.nonEmptyOr("系统默认"), chevron: true) { panel = .doh }
                .accessibilityIdentifier("tvbox.doh")
        }
    }

    // MARK: Sheets

    @ViewBuilder private func content(of p: Panel, _ repo: TVBoxRepo?) -> some View {
        switch p {
        case .paste:
            TVBoxPasteSheet(busy: busy, error: notice) { text in run("正在解析…") { try await store.importText(text) } }
        case .manual:
            TVBoxManualSheet(adult: gate.unlocked, busy: busy, error: notice) { name, api, adult in run("正在添加…") { try await store.addManualSite(name: name, api: api, adult: adult) } }
        case .depot:
            if let d = depot {
                TVBoxDepotSheet(depot: d.depot, current: repo?.record.url, busy: busy, error: notice) { e in
                    run("正在获取「\(e.name)」…", owner: d.owner) { try await store.openDepot(d.owner, e, nested: d.nested) }
                }
            }
        case .menu(let r):
            TVBoxRepoSheet(repo: r) { choice in choose(choice, r) }
        case .parse:
            if let repo {
                TVBoxParseSheet(repo: repo) { name in
                    store.setParse(repo.id, name)
                    panel = nil
                }
            }
        case .doh:
            TVBoxDohSheet(options: store.dohOptions(), current: store.state.doh) { name in
                store.setDoh(name)
                panel = nil
            }
        }
    }

    private func choose(_ c: TVBoxRepoSheet.Choice, _ r: TVBoxRepo) {
        switch c {
        case .refresh: leave { run("正在刷新…") { try await store.refresh(r.id) } }
        case .rename: leave { newName = r.name; renaming = r }
        case .trust: leave { if r.trusted { store.setTrust(r.id, .denied) } else { asking = r } }
        case .remove: leave { removing = r }
        }
    }

    // MARK: Helpers

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private static func date(_ ms: Int64) -> String { ms <= 0 ? "未更新" : clock.string(from: Date(timeIntervalSince1970: Double(ms) / 1000)) }
}

/// Saved logins remain manageable even before this launch's JAR permission is granted.
private struct DriveAccountSection: View {
    let repoID: String
    let hasJar: Bool
    @ObservedObject private var accounts = JarQuarkAccounts.shared
    @State private var pending: JarQuarkVault.Entry?
    @State private var removing: String?
    @State private var failed = false
    @State private var unavailable = false
    @State private var entries: [JarQuarkVault.Entry] = []

    var body: some View {
        content.task(id: accounts.revision) {
            do {
                let values = try await accounts.accounts(repoID: repoID)
                guard !Task.isCancelled else { return }
                entries = values
                unavailable = false
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }

    @ViewBuilder private var content: some View {
        let target = pending
        if hasJar || !entries.isEmpty {
            DSSection("网盘登录", footer: "详情或播放时扫码，插件返回完整凭证后会分网盘存入本机钥匙串。同一订阅中使用相同 JAR 的站点可共用登录。重启后需重新授权 JAR 运行。", separatorInset: 58) {
                if unavailable {
                    DSRow("暂时无法读取登录状态", icon: "exclamationmark.circle")
                } else if entries.isEmpty {
                    DSRow("本机未保存登录凭证", icon: "person.crop.circle")
                }
                ForEach(entries) { entry in
                    DSRow(title: entry.drive.title, icon: "person.crop.circle",
                          subtitle: "\(entry.expired ? "需重新扫码" : "已保存") · JAR \(entry.jar.prefix(8))") {
                        if removing == entry.id {
                            DSSpinner(size: 16)
                        } else {
                            Button { pending = entry } label: {
                                MiniButtonLabel(title: "退出登录", tint: DSTone.danger, ground: DSTone.dangerSoft)
                            }
                            .buttonStyle(PressScale())
                            .disabled(removing != nil)
                            .accessibilityLabel("退出 JAR \(entry.jar.prefix(8)) 的\(entry.drive.title)登录")
                        }
                    }
                }
                if failed { DSRow("退出失败，请稍后重试", icon: "exclamationmark.circle") }
            }
            .padding(.top, 24)
            .dsDialog("退出\(target?.drive.title ?? "网盘")登录？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                      message: "将删除本订阅中 JAR \((target?.jar ?? "").prefix(8)) 的\(target?.drive.title ?? "网盘")凭证，重置这份 JAR 的站点会话。插件设置可能需要重新配置，其他网盘及其他 JAR 的凭证会保留。") {
                [.cancel(), .destructive("退出登录") { if let target { logout(target) } }]
            }
        }
    }

    private func logout(_ entry: JarQuarkVault.Entry) {
        guard removing == nil else { return }
        removing = entry.id
        failed = false
        Task {
            defer { removing = nil }
            do { try await accounts.logout(repoID: repoID, entry: entry) }
            catch { failed = true }
        }
    }
}

/// One site of the active config.
private struct TVBoxSiteRow: View {
    let ref: TVBoxSiteRef
    let block: SiteBlock?
    let meters: TVBoxMeters
    @Binding var isOn: Bool

    var body: some View {
        TVBoxRow(title: ref.site.name, note: note, warn: block != nil) {
            TVBoxKindBadge(kind: ref.site.kind).frame(minWidth: 44, alignment: .leading)
        } trailing: {
            if block == nil { TVBoxLatency(uid: ref.uid, meters: meters) }
            if block == nil && isOn {
                TVBoxProbeButton(ref: ref)
            }
            DSSwitchControl(isOn: $isOn, label: "启用 \(ref.site.name)").accessibilityIdentifier("tvbox.enable.\(ref.site.key)")
        }
    }

    private var note: String {
        if let block { return "\(block.note) · \(ref.site.api)" }
        if ref.site.kind == .jar { return "本次已授权 · \(ref.site.api)" }
        return ref.site.api
    }
}

private struct RenameDialog: ViewModifier {
    @Binding var repo: TVBoxRepo?
    @Binding var name: String
    func body(content: Content) -> some View {
        let r = repo
        content.dsDialog("重命名", isPresented: Binding(get: { repo != nil }, set: { if !$0 { repo = nil } })) {
            [.cancel(), .primary("保存", disabled: { name.trimmed.isEmpty }) { if let r { TVBoxStore.shared.rename(r.id, name) } }]
        } extra: {
            DSTextField("配置名称", text: $name, id: "tvbox.rename")
        }
    }
}

private struct RemoveDialog: ViewModifier {
    @Binding var repo: TVBoxRepo?
    func body(content: Content) -> some View {
        let r = repo
        content.dsDialog("删除「\(r?.name ?? "")」？", isPresented: Binding(get: { repo != nil }, set: { if !$0 { repo = nil } }), message: "站点、直播源和它们的缓存会一起移除，观看记录保留。") {
            [.cancel(), .destructive("删除") { if let r { TVBoxStore.shared.remove(r.id) } }]
        }
    }
}
