import SwiftUI
import ImageIO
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
    private var drive: JarLoginPrompt.Drive?
    private var confirming: (String, JarLoginPrompt.Drive)?

    func update(_ event: JarLoginWatch.Event, request id: String, site: String,
                episode: JarQuark.Episode? = nil, cancel: @escaping () -> Void) {
        switch event {
        case .code(let prompt):
            // Never replace a pending approval with a code from a different site.
            if let request, request != id || drive != prompt.drive { cancel(); return }
            if dismissal.applies(episode, drive: prompt.drive) { cancel(); return }
            guard prompt.expires > Date() else { dismiss(id); cancel(); return }
            clearNotice()
            self.request = id
            drive = prompt.drive
            pending?.cancel()
            pending = nil
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }) else {
                // A refreshed code can arrive during a handoff to a drive app.
                // Only re-present it if that same request is still waiting on return.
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
                self.dismissal.record(episode, drive: prompt.drive)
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
        case .confirmed(let provider), .ready(let provider), .saved(let provider), .unsaved(let provider):
            guard (request == id && drive == provider) ||
                    (confirming?.0 == id && confirming?.1 == provider) else { return }
            dismiss(id)
            confirming = nil
            let name = provider.title
            switch event {
            case .confirmed:
                confirming = (id, provider)
                showNotice("\(name)已扫码，正在确认账号…")
            case .saved: showNotice("\(name)登录已保存，同订阅同一 JAR 可复用")
            case .unsaved: showNotice("站点已收到\(name)登录信息，本机未能保存")
            default: showNotice("站点已收到\(name)登录信息，未保存共享凭证")
            }
        case .ended:
            if let (key, provider) = confirming, key == id {
                confirming = nil
                showNotice("\(provider.title)已扫码，暂未收到站点的登录结果")
            }
            dismiss(id)
        }
    }

    private func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice?.isHidden = true
        notice = nil
        confirming = nil
    }

    // Leave the player interactive, including during a return from a drive app.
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
        drive = nil
        skip = nil
    }
}

/// Baidu supplies a QR bitmap endpoint. It is not the text encoded in the
/// bitmap. Fetch only that endpoint, with no redirects, cookies or disk cache.
enum JarLoginImage {
    private static let limit = 512 * 1024
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetch(_ url: URL) async throws -> CGImage {
        guard JarLoginPrompt.baiduImage(url.absoluteString) == url else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard let image = decode(data) else { throw URLError(.cannotDecodeContentData) }
        return image
    }

    static func decode(_ data: Data) -> CGImage? {
        guard data.count <= limit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "com.compuserve.gif"].contains(type), CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (64...1536).contains(w), (64...1536).contains(h) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 768
        ] as CFDictionary)
    }
}

private struct JarLoginView: View {
    let prompt: JarLoginPrompt
    let site: String
    let cancel: () -> Void
    @State private var active = UIApplication.shared.applicationState == .active
    @State private var remote: CGImage?
    @State private var remoteLink: URL?
    @State private var loadFailed = false
    @State private var retry = 0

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
        .task(id: retry) {
            guard prompt.remoteImage else { return }
            loadFailed = false
            do {
                let image = try await JarLoginImage.fetch(prompt.url)
                try Task.checkCancellation()
                remote = image
                let link = await Task.detached(priority: .utility) { JarQuark.link(in: image, drive: .baidu) }.value
                if !Task.isCancelled { remoteLink = link }
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in active = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in active = true }
    }

    private var panel: some View {
        VStack(spacing: 13) {
            Text("\(prompt.drive.title)扫码登录").font(.headline)
            Text("「\(String(site.prefix(44)))」的这条线路需要登录。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("收到完整凭证后会存入本机钥匙串，供此订阅中相同 JAR 的站点复用。可在 TVBox 配置中退出。")
                .font(.footnote).foregroundStyle(.secondary)
            Group {
                if !active {
                    Color.secondary.opacity(0.1)
                } else if let qr = prompt.remoteImage ? remote : Self.qr(prompt.url) {
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable().scaledToFit()
                        .padding(12).background(Color.white)
                        .accessibilityLabel("\(prompt.drive.title)登录二维码")
                } else if loadFailed {
                    Button("二维码加载失败，重试") { retry += 1 }
                } else {
                    ProgressView("正在加载二维码")
                }
            }
            .frame(width: 200, height: 200)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(timerInterval: prompt.expires.addingTimeInterval(-180)...prompt.expires, countsDown: true)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if let link = prompt.remoteImage ? remoteLink : prompt.url {
                JarQuarkOpenButton(verified: link, drive: prompt.drive)
            } else if remote != nil {
                Text("请用另一台设备上的\(prompt.drive.title)扫码。授权后站点可使用你的网盘账号。").font(.footnote)
            }
            Button("取消本次登录", role: .cancel, action: cancel)
                .accessibilityIdentifier("tvbox.jar.cancelLogin")
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: 358)
    }
}
