import Foundation

/// PluginSession.proxy takes a form-encoded query. CloudDriveBridge.proxyAnswer returns
/// one buffered reply, not a streaming socket or the JS/Python runner's wire format.
enum JarProxy {
    private static let limit = 20_000_000 // CloudDriveBridge.PROXY_ANSWER_LIMIT
    private static let routeError = TVBoxError("JAR 代理地址无效或不受支持")
    private static let relativePrefixes = ["proxy://?", "proxy://", "/proxy?", "proxy?", "?"]

    /// Identify candidates before web parsing. localURL still validates the exact
    /// port, path, site and query before any of them can become a playback URL.
    static func isPlaybackRoute(_ url: String) -> Bool {
        relativePrefixes.contains { url.hasPrefix($0) } ||
            url.hasPrefix("http://127.0.0.1:") || url.hasPrefix("http://localhost:")
    }

    static func playback(_ raw: String, port: Int, siteKey: String) throws -> TVBoxUrl.Stream {
        // Separate the player's optional |User-Agent=... suffix before encoding the query.
        guard raw.utf8.count <= 65536, !hasControls(raw) else { throw routeError }
        let source = TVBoxUrl.vod(raw)
        let url = try localURL(source.url, port: port, siteKey: siteKey)
        return TVBoxUrl.Stream(url: url, headers: source.headers, label: source.label)
    }

    /// Only the standard /proxy endpoint may target the app's own listener.
    /// The site is selected by the caller, never by a value supplied by the JAR.
    static func localURL(_ raw: String, port: Int, siteKey: String) throws -> String {
        guard (1...65535).contains(port), !siteKey.isEmpty, raw.utf8.count <= 65536,
              !raw.contains("#"), !raw.contains("\\"), !hasControls(raw) else { throw routeError }
        let prefixes = relativePrefixes + ["http://127.0.0.1:9978/proxy?", "http://localhost:9978/proxy?",
                                           "http://127.0.0.1:\(port)/proxy?", "http://localhost:\(port)/proxy?"]
        guard let prefix = prefixes.first(where: { raw.hasPrefix($0) }) else { throw routeError }
        var query = RT.query(String(raw.dropFirst(prefix.count)))
        if query["jarLocal"] != nil {
            guard query["jarLocal"] == "1", query["siteKey"] == siteKey else { throw routeError }
        } else {
            guard query["jarSiteKey"] == nil else { throw routeError }
            query["jarSiteKey"] = query["siteKey"]
            query["siteKey"] = siteKey
            query["jarLocal"] = "1"
        }
        _ = try sourceQuery(query)
        return "http://127.0.0.1:\(port)/proxy?" + GoURL.encode(query)
    }

    /// LocalProxy passes the query alone for jarLocal routes. Do not forward player headers.
    private static func sourceQuery(_ params: [String: String]) throws -> [String: String] {
        var query = params
        if query.removeValue(forKey: "jarLocal") == "1" {
            guard let uid = query.removeValue(forKey: "siteKey"), !uid.isEmpty else { throw routeError }
            query["siteKey"] = query.removeValue(forKey: "jarSiteKey")
        } else if params["jarLocal"] != nil || params["jarSiteKey"] != nil { throw routeError }
        guard !query.isEmpty, !["file", "ck", "js", "py"].contains(query["do"] ?? ""),
              query.allSatisfy({ !$0.key.isEmpty && !hasControls($0.key) && !hasControls($0.value) }) else { throw routeError }
        return query
    }

    static func request(_ params: [String: String]) throws -> [String: String] {
        let query = try sourceQuery(params)
        var checkedHosts = Set<String>()
        for value in query.values {
            let address = value.trimmed
            if address.hasPrefix("//") || address.contains("://") {
                guard publicTarget(address, checked: &checkedHosts) else { throw routeError }
            }
        }
        return ["proxy": GoURL.encode(query)]
    }

    private struct Answer: Decodable {
        let status: Int
        let type: String
        let body: String
        let location: String?
    }

    static func reply(_ result: String, port: Int = 0, siteKey: String = "") throws -> ProxyReply {
        guard result.utf8.count <= 28_000_000,
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(result.utf8)),
              let body = Data(base64Encoded: answer.body), body.count < limit else {
            throw TVBoxError("JAR 代理返回格式错误，或内容达到读取上限")
        }

        var checkedHosts = Set<String>()
        func destination(_ raw: String) throws -> String {
            if publicTarget(raw, checked: &checkedHosts) { return raw }
            return try localURL(raw, port: port, siteKey: siteKey)
        }

        switch answer.status {
        case 301, 302, 303, 307, 308:
            guard let target = answer.location else { throw routeError }
            return ProxyReply(code: answer.status, headers: ["Location": try destination(target)], length: 0)
        case 400...599:
            return .text("JAR 代理请求失败", code: answer.status)
        case 204 where body.isEmpty:
            return ProxyReply(code: 204, length: 0)
        case 200: break
        default: throw TVBoxError("不支持 JAR 代理响应状态 \(answer.status)")
        }

        let type = answer.type
        let mime = type.substringBefore(";").trimmed.lowercased()
        guard type.utf8.count <= 256, !hasControls(type),
              mime.hasPrefix("audio/") || mime.hasPrefix("video/") || mime.hasPrefix("image/") ||
              ["application/octet-stream", "application/json", "application/vnd.apple.mpegurl", "application/x-mpegurl", "application/mpegurl",
               "text/plain", "text/vtt"].contains(mime) else { throw TVBoxError("不支持 JAR 代理返回的媒体类型") }
        if mime.contains("mpegurl") || String(decoding: body.prefix(64), as: UTF8.self).withoutBOM.trimmed.hasPrefix("#EXTM3U") {
            guard let text = String(data: body, encoding: .utf8)?.withoutBOM, text.trimmed.hasPrefix("#EXTM3U") else {
                throw TVBoxError("JAR 代理返回的播放列表无效")
            }
            let updated = try playlist(text, destination: destination)
            return .text(updated, type: "application/vnd.apple.mpegurl")
        }
        return ProxyReply(type: type, body: body, length: Int64(body.count))
    }

    private static func hasControls(_ s: String) -> Bool {
        s.rangeOfCharacter(from: .controlCharacters) != nil || s.contains(where: \.isNewline)
    }

    /// The Java reply has no remote base URL. A relative URL would otherwise resolve
    /// on the app's loopback server. Only explicit /proxy routes and public URLs work.
    static func publicMedia(_ url: String) -> Bool {
        var checked = Set<String>()
        return publicTarget(url, checked: &checked)
    }

    private static func publicTarget(_ raw: String, checked: inout Set<String>) -> Bool {
        guard !hasControls(raw), !raw.contains("\\"), raw == raw.trimmed,
              let target = TVBoxUrl.target(raw), target.user == nil, target.password == nil else { return false }
        let host = target.host
        if checked.contains(host) { return true }
        guard !host.hasSuffix("."), !host.hasSuffix(".lan"), !host.contains("%"),
              !TVBoxNet.isLoopback(raw), !TVBoxNet.isPrivateAddress(raw) else { return false }
        if !NetGuard.isIPLiteral(host) {
            // Reject abbreviated, hex and single-number IPv4 forms even under a system proxy.
            var ip = in_addr()
            guard host.contains("."), inet_aton(host, &ip) == 0 else { return false }
        }
        guard !NetGuard.resolvesToBlocked(host) else { return false }
        checked.insert(host)
        return true
    }

    private static func playlist(_ text: String, destination: (String) throws -> String) throws -> String {
        var output = ""
        var remaining = text[...]
        while !remaining.isEmpty {
            let endOfLine = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
            let raw = remaining[..<endOfLine]
            let hasNewline = endOfLine < remaining.endIndex
            remaining = remaining[(hasNewline ? text.index(after: endOfLine) : endOfLine)...]
            let line = String(raw).trimmed
            if !line.isEmpty && !line.hasPrefix("#") {
                output += try destination(line)
            } else if line.hasPrefix("#EXT"), let marker = line.range(of: #"\bURI\s*=\s*"#, options: [.regularExpression, .caseInsensitive]) {
                let suffix = line[marker.upperBound...]
                guard suffix.first == "\"", let end = suffix.dropFirst().firstIndex(of: "\""),
                      suffix[end...].range(of: #"\bURI\s*="#, options: [.regularExpression, .caseInsensitive]) == nil else {
                    throw routeError
                }
                let address = String(suffix.dropFirst()[..<end])
                output += String(line[...marker.upperBound]) + (try destination(address)) + String(line[end...])
            } else {
                output += line
            }
            if hasNewline { output += "\n" }
            guard output.utf8.count < limit else { throw TVBoxError("JAR 播放列表过大") }
        }
        return output
    }
}
