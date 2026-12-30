import Foundation
import SwiftUI
import Vision
import CoreImage

enum JarQuark {
    // Provider aliases used by mixed-drive JARs. Do not match 夸父追日 or ordinary titles.
    private static let provider = TVBoxRegex(#"(^|[^\p{L}\p{N}])(夸父|夸克|Quark)(?=$|[^\p{L}]|云盘|网盘|线路|资源|分享|高清|超清|蓝光|原画|扫码|需登录|(?:智|智能|转码|原|无限)(?:[0-9]+|$))"#, .caseInsensitive)
    static func matches(_ label: String) -> Bool { provider.test(label) }

    private static let others: [(JarLoginPrompt.Drive, TVBoxRegex)] = {
        let names: [(JarLoginPrompt.Drive, String)] = [
            (.uc, "优汐|UC(?:Pan)?"), (.baidu, "百度|Baidu(?:Pan)?|嘟嘟(?=无限|智|原)"),
            (.aliyun, "阿里|Aliyun(?:Drive)?|Alipan"), (.pan115, "115Pan|Pan115|115(?=网盘|云盘|生活|原|智|无限)")
        ]
        return names.map { drive, name in
            (drive, TVBoxRegex(#"(^|[^\p{L}\p{N}])("# + name + #")(?=$|[^\p{L}]|网盘|云盘|生活|线路|资源|分享|高清|超清|蓝光|原画|扫码|需登录|(?:智|智能|转码|原|无限)(?:[0-9]+|$))"#, .caseInsensitive))
        }
    }()

    static func drive(for label: String) -> JarLoginPrompt.Drive? {
        if matches(label) { return .quark }
        if label.trimmed == "115" { return .pan115 }
        return others.first { $0.1.test(label) }?.0
    }

    static func link(in image: CGImage, drive: JarLoginPrompt.Drive = .quark) -> URL? {
        guard let (recognized, link) = identifiedLink(in: image), drive == recognized else { return nil }
        return link
    }

    /// Only a single recognized login code can offer a handoff. Vision and
    /// the CPU fallback both decode on device.
    static func identifiedLink(in image: CGImage) -> (JarLoginPrompt.Drive, URL)? {
        guard let raw = payload(in: image) else { return nil }
        for drive in JarLoginPrompt.Drive.allCases {
            if let url = JarLoginPrompt.validatedLink(raw, drive: drive) { return (drive, url) }
        }
        return nil
    }

    private static func payload(in image: CGImage) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        if (try? handler.perform([request])) != nil, let found = request.results, !found.isEmpty {
            guard found.count == 1, let raw = found[0].payloadStringValue else { return nil }
            return raw
        }
        // Some software-rendered images yield no Vision observations. Use the
        // same strict single-code and URL checks with a CPU detector.
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        guard let matches = detector?.features(in: CIImage(cgImage: image)), matches.count == 1,
              let raw = (matches[0] as? CIQRCodeFeature)?.messageString else { return nil }
        return raw
    }

    struct Episode: Equatable {
        let site: String
        let detail: String
        let index: Int
    }

    /// Failed playback can immediately try several variants of the same episode.
    /// Suppress only another login challenge, never the actual play request.
    struct Dismissal {
        private var recent: [JarLoginPrompt.Drive: (Episode, TimeInterval)] = [:]

        mutating func record(_ episode: Episode?, drive: JarLoginPrompt.Drive = .quark,
                             now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            recent[drive] = episode.map { ($0, now + 10) }
        }

        func applies(_ episode: Episode?, drive: JarLoginPrompt.Drive = .quark,
                     now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            guard let (last, until) = recent[drive] else { return false }
            return episode == last && now < until
        }
    }
}

@MainActor
struct JarQuarkOpenButton: View {
    let verified: URL
    let drive: JarLoginPrompt.Drive
    @State private var failed = false

    var body: some View {
        VStack(spacing: 8) {
            Text("请在\(drive.title)里核对授权信息。确认后，站点可使用你的网盘账号。")
                .font(.footnote).foregroundStyle(.secondary)
            if verified.scheme == "https", !failed {
                Button("用\(drive.title)打开") {
                    UIApplication.shared.open(verified, options: [.universalLinksOnly: true]) { ok in
                        failed = !ok
                    }
                }.buttonStyle(.borderedProminent)
            } else {
                Text("请用另一台设备上的\(drive.title)扫码。").font(.footnote)
            }
        }
    }
}
