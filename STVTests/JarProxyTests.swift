import XCTest
@testable import STV

final class JarProxyTests: XCTestCase {
    private let port = 9982
    private let uid = "site-42"

    private func response(_ body: Data, type: String = "video/mp2t", status: Int = 200, location: String? = nil) -> String {
        var fields: [String: Any] = ["status": status, "type": type, "body": body.base64EncodedString()]
        if let location { fields["location"] = location }
        return RT.json(fields)
    }

    func testRouteAndQueryRoundTrip() throws {
        let raw = "do=live&siteKey=plugin+name&ext=%E6%AD%8C%2B%26k%3Da%25&flag="
        for prefix in ["proxy://", "http://127.0.0.1:9978/proxy?", "http://localhost:9978/proxy?", "/proxy?"] {
            let routed = try JarProxy.localURL(prefix + raw, port: port, siteKey: uid)
            XCTAssertTrue(routed.hasPrefix("http://127.0.0.1:\(port)/proxy?"))
            let query = RT.query(routed.substringAfter("?"))
            XCTAssertEqual(query["jarLocal"], "1")
            XCTAssertEqual(query["siteKey"], uid)
            XCTAssertEqual(try JarProxy.localURL(routed, port: port, siteKey: uid), routed)
            let request = try JarProxy.request(query)
            XCTAssertEqual(Set(request.keys), ["proxy"])
            XCTAssertEqual(RT.query(try XCTUnwrap(request["proxy"])), RT.query(raw))
        }
    }

    func testNoCrossSiteOrArbitraryLoopbackRoutes() {
        for bad in ["http://127.0.0.1:9978/file/secret", "http://localhost:9999/proxy?do=a",
                    "http://localhost:9978/proxyOther?do=a", "http://localhost:9978@host.example/proxy?do=a",
                    "http://127.0.0.1:9978/proxy?do=abc#fragment", "proxy://do=ck", "proxy://do=file",
                    "proxy://do=py", "proxy://do=js", "proxy://do=csp&jarLocal=1&siteKey=other",
                    "proxy://do=csp&jarSiteKey=other", "proxy://do=live%0AX", "/proxy?"] {
            XCTAssertThrowsError(try JarProxy.localURL(bad, port: port, siteKey: uid), bad)
        }
        XCTAssertThrowsError(try JarProxy.localURL("proxy://do=a", port: 0, siteKey: uid))
        XCTAssertThrowsError(try JarProxy.request(["do": "a", "url": "http://localhost:8080/"]))
        XCTAssertThrowsError(try JarProxy.request(["do": "a", "url": "file:///tmp/media"]))
    }

    func testBufferedBytesAndLocalRangeHandling() throws {
        let bytes = Data([0, 1, 255, 3, 4])
        let reply = try JarProxy.reply(response(bytes))
        XCTAssertEqual(reply.code, 200)
        XCTAssertEqual(reply.type, "video/mp2t")
        XCTAssertEqual(reply.body, bytes)
        XCTAssertEqual(reply.length, 5)
        let range = LocalProxy.ranged(reply, "bytes=1-2")
        XCTAssertEqual(range.code, 206)
        XCTAssertEqual(range.body, Data([1, 255]))
        XCTAssertEqual(range.headers["Content-Range"], "bytes 1-2/5")
    }

    func testRejectsInvalidResponseAndUnsupportedTypes() {
        XCTAssertThrowsError(try JarProxy.reply(#"{"code":200,"type":"text/plain","b64":"YWJj"}"#))
        XCTAssertThrowsError(try JarProxy.reply(#"{"status":200,"type":"text/plain","body":"!"}"#))
        XCTAssertThrowsError(try JarProxy.reply(response(Data(), type: "video/mp4\r\nX-Injected: true")))
        XCTAssertThrowsError(try JarProxy.reply(response(Data(), type: "text/html")))
        XCTAssertThrowsError(try JarProxy.reply(response(Data(), status: 206)))
        XCTAssertThrowsError(try JarProxy.reply(response(Data(), status: 302)))
    }

    func testLocationMustResolveToMediaHostOrSameSiteProxy() throws {
        let old = NetGuard.resolverOverride
        NetGuard.resolverOverride = { $0 == "media.example" ? ["192.0.2.10"] : ["127.0.0.1"] }
        defer { NetGuard.resolverOverride = old }
        func redirect(_ address: String) throws -> String? {
            let json = response(Data(), status: 302, location: address)
            return try JarProxy.reply(json, port: port, siteKey: uid).headers["Location"]
        }
        let publicURL = "https://media.example/t.m3u8?sig=a+b%2F%3D"
        XCTAssertEqual(try redirect(publicURL), publicURL)
        let local = "http://localhost:9978/proxy?do=csp&u=1"
        XCTAssertEqual(try redirect(local), try JarProxy.localURL(local, port: port, siteKey: uid))
        for bad in ["file:///a", "//127.0.0.1/file/a", "http://127.0.0.1:1234/a", "http://[::1]/",
                    "http://127.1/a", "http://10.0.0.1/a", "https://internal.example/a",
                    "https://user@media.example/a", "https://media.example/\r\nX:foo"] {
            XCTAssertThrowsError(try redirect(bad), bad)
        }
    }

    func testPlaylistRoutesNestedSegmentsAndKeyOnlyOnCorrectSite() throws {
        let localKey = "/proxy?do=csp&part=key"
        let segment = "http://127.0.0.1:9978/proxy?do=media&part=3"
        let publicURL = "https://192.0.2.20/seg.ts?a=b%3D"
        let text = "#EXTM3U\r\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(localKey)\"\r\n\(segment)\r\n\(publicURL)\r\n"
        let result = try JarProxy.reply(response(Data(text.utf8), type: "text/plain"), port: port, siteKey: uid)
        XCTAssertEqual(result.type, "application/vnd.apple.mpegurl")
        let keyURL = try JarProxy.localURL(localKey, port: port, siteKey: uid)
        let mediaURL = try JarProxy.localURL(segment, port: port, siteKey: uid)
        let actual = String(decoding: result.body, as: UTF8.self)
        XCTAssertEqual(actual, "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyURL)\"\n\(mediaURL)\n\(publicURL)\n")
        for bad in ["/file/secret", "http://127.0.0.1:8000/segment", "#EXT-X-MAP:URI=\"file:///secret\"",
                    "#EXT-X-KEY:URI=http://127.0.0.1:9999/key", "#EXT-X-MAP:URI=\"\(localKey)\",URI=\"file:///bad\""] {
            let data = Data("#EXTM3U\n\(bad)\n".utf8)
            XCTAssertThrowsError(try JarProxy.reply(response(data), port: port, siteKey: uid), bad)
        }
    }
}
