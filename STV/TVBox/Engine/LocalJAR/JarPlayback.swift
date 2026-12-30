import Foundation
import OSLog

/// Deliberately exclude site names, IDs, the login payload, media URLs and errors.
enum JarTiming {
    private static let log = Logger(subsystem: "com.local.STV.tvbox", category: "LocalJAR")
    enum Stage: String { case archive, vmStart, vmWait, initialize, home, recommendations, category, details, activity, playback, address, stream, requestSlot, login, accountReady, detailCache, recovery }

    static func record(_ stage: Stage, since start: TimeInterval, success: Bool = true) {
        let ms = Int(max(0, ProcessInfo.processInfo.systemUptime - start) * 1_000)
        log.notice("TVBox JAR stage=\(stage.rawValue, privacy: .public) ms=\(ms, privacy: .public) ok=\(success, privacy: .public)")
    }

    enum ProbeResult: String { case resolved, noDirectMedia, failed, cancelled }
    static func probe(escaped: Bool, result: ProbeResult) {
        log.notice("TVBox JAR proxy escaped=\(escaped, privacy: .public) result=\(result.rawValue, privacy: .public)")
    }
}

/// JavaHost has two different media formats. The ordinary /proxy endpoint is
/// handled by JarProxy. A per-play /<uuid>/drive/... URL belongs to JavaHost
/// itself. Never open a plugin-supplied loopback URL with the system player.
enum JarPlayback {
    static let noDirectMedia = TVBoxError("本机代理未能提取网盘视频地址，请尝试其他画质")
    private static let invalid = TVBoxError("网盘未返回可用的视频地址，请换一条线路")
    private static let unsuitable = Set(["host", "range", "if-range", "connection", "content-length",
                                         "transfer-encoding", "proxy-authorization", "accept-encoding"])

    static func mediaHandle(_ raw: String) -> Bool { proxyAddress(raw) != nil }

    // The Java loopback HTTP server reads the request target byte by byte.
    // Escape raw UTF-8 before probing. Never rebuild a signed query from items
    // or re-encode existing %HH, which could also mask an encoded path separator.
    private static let literal = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?".utf8)
    private static let hex = Array("0123456789ABCDEF".utf8)
    private static func isHex(_ b: UInt8) -> Bool {
        (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b)
    }

    static func proxyAddress(_ raw: String) -> String? {
        guard raw.hasPrefix("http://127.0.0.1:"), raw.utf8.count < 65_536,
              !raw.contains("\\"), !raw.contains("#"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let bytes = Array(raw.utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count)
        var query = false
        for (index, byte) in bytes.enumerated() {
            if byte == 63 { query = true } // ?
            if literal.contains(byte) || (query && (byte == 91 || byte == 93)) ||
                (byte == 37 && index + 2 < bytes.count && isHex(bytes[index + 1]) && isHex(bytes[index + 2])) {
                output.append(byte)
            } else {
                output.append(37)
                output.append(hex[Int(byte >> 4)])
                output.append(hex[Int(byte & 15)])
            }
            guard output.count < 65_536 else { return nil }
        }
        let address = String(decoding: output, as: UTF8.self)
        guard let u = URLComponents(string: address), u.scheme == "http",
              u.host == "127.0.0.1", u.user == nil, u.password == nil, u.fragment == nil,
              let port = u.port, (1...65535).contains(port),
              address.hasPrefix("http://127.0.0.1:\(port)/") else { return nil }
        let parts = u.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        let path = u.percentEncodedPath.lowercased()
        guard parts.count >= 3, UUID(uuidString: String(parts[1])) != nil,
              !parts.contains("."), !parts.contains(".."),
              !path.contains("%2e"), !path.contains("%2f"), !path.contains("%5c") else { return nil }
        guard (parts[2] == "media" && parts.count == 3) || (parts[2] == "drive" && parts.count > 3) else { return nil }
        return address
    }

    private struct Media: Decodable {
        let url: String
        let headers: [String: String]?
        let length: Int64?
    }

    // Only accept a public destination returned by the runtime after its own
    // port + capability checks. Keep the exact signed query; never log it.
    static func direct(_ answer: String, allowed: (String) -> Bool) throws -> String {
        guard answer.utf8.count < 128 * 1024,
              let media = try? JSONDecoder().decode(Media.self, from: Data(answer.utf8)),
              (media.length ?? 1) > 0, media.url.utf8.count < 65536,
              !media.url.contains("|"), !media.url.contains("#"),
              media.url.hasPrefix("https://"), allowed(media.url) else { throw invalid }
        var headers = [String: String]()
        for (key, value) in media.headers ?? [:] where !unsuitable.contains(key.lowercased()) {
            guard !key.isEmpty, key.utf8.count <= 128, key.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }), !value.contains(where: \.isNewline),
                value.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            headers[key] = value
        }
        return RT.json(["url": media.url, "header": headers, "parse": 0])
    }

    static func normalize(_ text: String, flag: String, resolve: (String) throws -> String) throws -> String {
        guard JarQuark.drive(for: flag) != nil, let original = LenientJson.objectOrNull(text) else { return text }
        var changed = false
        // The player accepts alternating labels and URLs. Some plugins return
        // only URLs, in which case pairing them would discard every other item.
        let source = original["url"] ?? original["urls"]
        let array = (source as? [Any]) ?? (source as? String).flatMap { value -> [Any]? in
            value.trimmed.hasPrefix("[") ? LenientJson.arrayOrNull(value) : nil
        }
        if let links = array as? [String], links.count > 1,
           links.allSatisfy({ TVBoxUrl.isHttp($0.trimmed) }) {
            var seen = Set<String>()
            let urls = links.map(\.trimmed).filter { seen.insert($0).inserted }
            original.put("url", urls.enumerated().flatMap { ["画质 \($0.offset + 1)", $0.element] })
            changed = true
        }
        let result = PlayerResult.fromJSON(original)
        guard result.playUrl.isEmpty, result.jx == 0, !result.parseGiven || result.parse == 0,
              !result.urls.isEmpty else { return text }

        let first = TVBoxUrl.vod(result.urls[0].url).url
        // A ready HTTPS stream needs no probe. Ordinary JavaHost and TVBox
        // routes (including all /proxy? variants) keep their existing resolver.
        guard let handle = proxyAddress(first) else { return changed ? original.toString() : text }
        let directStreams = result.urls.filter {
            let url = TVBoxUrl.vod($0.url).url
            return url.hasPrefix("https://") && TVBoxUrl.isVideo(url)
        }
        if !directStreams.isEmpty {
            original.put("url", directStreams.flatMap { [$0.name, $0.url] })
            original.put("parse", 0)
            return original.toString()
        }
        var outcome = JarTiming.ProbeResult.failed
        defer { JarTiming.probe(escaped: handle != first, result: outcome) }
        do {
            let answer = try resolve(handle)
            outcome = .resolved
            return answer
        } catch {
            if error is CancellationError { outcome = .cancelled }
            else if error as? TVBoxError == noDirectMedia { outcome = .noDirectMedia }
            throw error
        }
    }
}
