import Foundation
import SwiftUI
import Vision
import CoreImage

enum JarQuark {
    // Provider aliases used by mixed-drive JARs. Do not match 夸父追日 or ordinary titles.
    private static let provider = TVBoxRegex(#"(^|[^\p{L}\p{N}])(夸父|夸克|Quark)(?=$|[^\p{L}]|云盘|网盘|线路|资源|分享|高清|超清|蓝光|原画|扫码|需登录|(?:智|原|无限)(?:[0-9]+|$))"#, .caseInsensitive)
    static let otherCloudAlias = TVBoxRegex(#"(^|[^\p{L}\p{N}])嘟嘟(?:无限|智|原)(?=\d|$)"#)
    static func matches(_ label: String) -> Bool { provider.test(label) }

    /// Only offer a handoff for one recognizable Quark code. Vision runs on the
    /// device. Unrelated plugin images have no URL action.
    static func link(in image: CGImage) -> URL? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        if (try? handler.perform([request])) != nil, let found = request.results, !found.isEmpty {
            guard found.count == 1, let raw = found[0].payloadStringValue else { return nil }
            return JarLoginPrompt.validatedLink(raw, drive: .quark)
        }
        // Some software-rendered images yield no Vision observations. Use the
        // same strict single-code and URL checks with a CPU detector.
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        guard let matches = detector?.features(in: CIImage(cgImage: image)), matches.count == 1,
              let raw = (matches[0] as? CIQRCodeFeature)?.messageString else { return nil }
        return JarLoginPrompt.validatedLink(raw, drive: .quark)
    }

    struct Episode: Equatable {
        let site: String
        let detail: String
        let index: Int
    }

    /// Failed playback can immediately try several variants of the same episode.
    /// Suppress only another login challenge, never the actual play request.
    struct Dismissal {
        private var last: Episode?
        private var until: TimeInterval = 0

        mutating func record(_ episode: Episode?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            last = episode
            until = now + 10
        }

        func applies(_ episode: Episode?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            episode != nil && episode == last && now < until
        }
    }
}

@MainActor
struct JarQuarkOpenButton: View {
    let image: CGImage
    @State private var verified: URL?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 8) {
            if let verified {
                Text("请在夸克里核对授权信息。确认后，站点可使用你的网盘账号。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("用夸克打开") {
                    UIApplication.shared.open(verified, options: [.universalLinksOnly: true]) { ok in
                        failed = !ok
                    }
                }
                .buttonStyle(.borderedProminent)
                if failed {
                    Text("未能打开客户端，请用另一台设备上的夸克扫码。").font(.footnote)
                }
            }
        }
        .task {
            verified = nil
            let result = await Task.detached(priority: .utility) { JarQuark.link(in: image) }.value
            guard !Task.isCancelled else { return }
            if result == nil { failed = false }
            verified = result
        }
    }
}
