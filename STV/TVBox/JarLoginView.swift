import SwiftUI
import CoreImage.CIFilterBuiltins

/// The player and detail view can be presented independently. Use a non-key
/// overlay in the active scene without changing their navigation or lifecycle.
@MainActor
final class JarLoginPresenter {
    static let shared = JarLoginPresenter()
    private var window: UIWindow?
    private var request: String?
    private var skip: (() -> Void)?
    private var pending: Task<Void, Never>?
    private var dismissal = JarQuark.Dismissal()
    private var notice: UIWindow?
    private var noticeTask: Task<Void, Never>?
    private var confirming: String?

    func update(_ event: JarLoginWatch.Event, request id: String, site: String,
                episode: JarQuark.Episode? = nil, cancel: @escaping () -> Void) {
        switch event {
        case .code(let prompt):
            // Never replace a pending approval with a code from a different site.
            if let request, request != id { cancel(); return }
            if prompt.drive == .quark && dismissal.applies(episode) { cancel(); return }
            guard prompt.expires > Date() else { dismiss(id); cancel(); return }
            clearNotice()
            self.request = id
            pending?.cancel()
            pending = nil
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }) else {
                // A refreshed code can arrive during a handoff to the Quark app.
                // Only re-present it if that same request is still waiting on return.
                guard prompt.drive == .quark else { dismiss(id); cancel(); return }
                pending = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
                    guard let self, self.request == id, !Task.isCancelled else { return }
                    self.update(event, request: id, site: site, episode: episode, cancel: cancel)
                }
                return
            }
            skip = cancel
            let content = JarLoginView(prompt: prompt, site: site) { [weak self] in
                guard let self, self.request == id else { return }
                if prompt.drive == .quark { self.dismissal.record(episode) }
                self.skip?()
                self.dismiss(id)
            }
            let overlay = window ?? UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: content)
            controller.view.backgroundColor = .clear
            controller.view.accessibilityViewIsModal = true
            overlay.rootViewController = controller
            overlay.accessibilityIdentifier = "tvbox.jar.login.overlay"
            overlay.backgroundColor = .clear
            overlay.windowLevel = .normal + 1
            overlay.isHidden = false
            window = overlay
        case .quarkConfirmed, .quarkReady, .quarkSaved, .quarkUnsaved:
            guard request == id || confirming == id else { return }
            dismiss(id)
            confirming = event == .quarkConfirmed ? id : nil
            switch event {
            case .quarkConfirmed: showNotice("夸克已扫码，正在确认账号…")
            case .quarkSaved: showNotice("夸克登录已保存，同订阅同一 JAR 可复用")
            case .quarkUnsaved: showNotice("站点已收到登录信息，本机未能保存")
            default: showNotice("站点已收到夸克登录信息")
            }
        case .ended:
            if confirming == id {
                confirming = nil
                showNotice("夸克已扫码，暂未收到站点的登录结果")
            }
            dismiss(id)
        case .signedIn: dismiss(id)
        }
    }

    private func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice?.isHidden = true
        notice = nil
        confirming = nil
    }

    // Leave the player interactive, including during a return from Quark.
    private func showNotice(_ text: String) {
        noticeTask?.cancel()
        notice?.isHidden = true
        notice = nil
        noticeTask = Task { [weak self] in
            for _ in 0..<60 {
                guard !Task.isCancelled else { return }
                if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }) {
                    let content = VStack {
                        Text(text).font(.callout.weight(.medium)).multilineTextAlignment(.center)
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .background(.regularMaterial, in: Capsule()).padding()
                        Spacer()
                    }
                    let host = UIHostingController(rootView: content)
                    host.view.backgroundColor = .clear
                    let banner = UIWindow(windowScene: scene)
                    banner.isUserInteractionEnabled = false
                    banner.accessibilityIdentifier = "tvbox.jar.login.progress"
                    banner.rootViewController = host
                    banner.backgroundColor = .clear
                    banner.windowLevel = .normal + 1
                    banner.isHidden = false
                    self?.notice = banner
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                    banner.isHidden = true
                    if self?.notice === banner { self?.notice = nil }
                    return
                }
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            }
        }
    }

    private func dismiss(_ id: String) {
        guard request == id else { return }
        pending?.cancel()
        pending = nil
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        request = nil
        skip = nil
    }
}

private struct JarLoginView: View {
    let prompt: JarLoginPrompt
    let site: String
    let cancel: () -> Void
    @State private var active = UIApplication.shared.applicationState == .active
    @State private var failedToOpen = false

    static func qr(_ url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.54).ignoresSafeArea()
            ViewThatFits(in: .vertical) {
                panel
                ScrollView { panel }.frame(maxWidth: 358, maxHeight: 500)
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
            .padding(20)
        }
        .accessibilityIdentifier("tvbox.jar.login")
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in active = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in active = true }
    }

    private var panel: some View {
        VStack(spacing: 13) {
            Text("\(prompt.drive.title)扫码登录").font(.headline)
            Text("「\(String(site.prefix(44)))」的这条线路需要登录。请核对官方客户端显示的授权信息，扫码后站点可使用你的网盘账号。")
                .font(.footnote).foregroundStyle(.secondary)
            if prompt.drive == .quark {
                Text("登录凭证将存入本机钥匙串，供此订阅中使用相同 JAR 的站点复用。可在 TVBox 配置中退出。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Group {
                if active, let qr = Self.qr(prompt.url) {
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable()
                        .padding(16).background(Color.white)
                        .accessibilityLabel("\(prompt.drive.title)登录二维码")
                } else { Color.secondary.opacity(0.1) }
            }
            .frame(width: 200, height: 200)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(timerInterval: prompt.expires.addingTimeInterval(-180)...prompt.expires, countsDown: true)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if failedToOpen {
                Text("未能打开客户端，请用另一台设备的\(prompt.drive.title)扫码。").font(.footnote)
            } else {
                Button("用\(prompt.drive.title)打开") {
                    // No web fallback, pasteboard, external QR service or automatic navigation.
                    UIApplication.shared.open(prompt.url, options: [.universalLinksOnly: true]) { ok in
                        if !ok { failedToOpen = true }
                    }
                }.buttonStyle(.borderedProminent)
            }
            Button("取消本次登录", role: .cancel, action: cancel)
                .accessibilityIdentifier("tvbox.jar.cancelLogin")
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: 358)
    }
}
