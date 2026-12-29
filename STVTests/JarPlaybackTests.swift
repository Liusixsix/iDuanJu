import XCTest
@testable import STV

final class JarPlaybackTests: XCTestCase {
    private let root = "http://127.0.0.1:49901/639b031e-b069-4c6b-bf16-2d028af9ba33"

    func testOnlyJavaHostMediaHandlesAreEligible() {
        XCTAssertTrue(JarPlayback.mediaHandle(root + "/drive/file?part=2"))
        XCTAssertTrue(JarPlayback.mediaHandle(root + "/media?id=1"))
        for value in [root + "/proxy?do=x", root + "/drive/../secret", root + "/drive/%2e%2e/private",
                      root + "/drive/x#fragment", root + "/media/file", "http://127.0.0.1:6678/media",
                      root.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/media",
                      root.replacingOccurrences(of: "127.0.0.1", with: "test@127.0.0.1") + "/media"] {
            XCTAssertFalse(JarPlayback.mediaHandle(value))
        }
    }

    func testSignedURLNeverInheritsProbeRangeOrLoopbackHost() throws {
        let url = "https://cdn.example/play?key=a%2Bz%3D"
        let response = RT.json(["url":url, "length":1024, "headers":["Range":"bytes=0-3", "HOST":"127.0.0.1",
                                                                      "If-Range":"old", "User-Agent":"TV"]])
        let text = try JarPlayback.direct(response) { $0 == url }
        let result = try PlayerResult.parse(text)
        XCTAssertEqual(result.parse, 0)
        XCTAssertEqual(result.urls.first?.url, url)
        XCTAssertEqual(result.headers, ["User-Agent":"TV"])
        XCTAssertThrowsError(try JarPlayback.direct(response) { _ in false })
        XCTAssertThrowsError(try JarPlayback.direct(RT.json(["url":url,"headers":["X-Test":"a\r\nb"]])) { _ in true })
        XCTAssertThrowsError(try JarPlayback.direct(RT.json(["url":root + "/media"])) { _ in true })
        XCTAssertThrowsError(try JarPlayback.direct(RT.json(["url":url, "length":0])) { _ in true })
    }

    func testURLOnlyQualityArrayKeepsAllStreamsAndRemovesDuplicates() throws {
        let a = "https://media.example/first.m3u8?signature=a%2B1"
        let b = "https://media.example/second.m3u8"
        for field: Any in [[a,b,a], RT.json([a,b,a])] {
            let response = RT.json(["url":field,"parse":0,"header":["Referer":"https://media.example/"]])
            let normalized = try JarPlayback.normalize(response, flag: "夸父智") { _ in XCTFail(); return "" }
            let info = try PlayerResult.parse(normalized)
            XCTAssertEqual(info.urls.map(\.url), [a,b])
            XCTAssertEqual(info.headers["Referer"], "https://media.example/")
        }
    }

    func testDirectCandidateWinsAndUnsupportedRoutesAreNeverProbed() throws {
        let handle = root + "/media?id=1"
        let normal = "https://cdn.example/play.m3u8"
        let mixed = RT.json(["url":["A",handle,"B",normal], "parse":0])
        let result = try JarPlayback.normalize(mixed, flag: "夸父智") { _ in XCTFail(); return "" }
        XCTAssertEqual(try PlayerResult.parse(result).urls.first?.url, normal)
        for (raw, flag) in [(mixed, "其他"), (RT.json(["url":handle, "parse":1]), "夸克"),
                            (RT.json(["url":"http://127.0.0.1:9978/proxy?do=test"]), "夸克"),
                            (RT.json(["url":normal]), "夸克")] {
            XCTAssertEqual(try JarPlayback.normalize(raw, flag: flag) { _ in XCTFail(); return "" }, raw)
        }
        let direct = try JarPlayback.normalize(RT.json(["url":handle,"parse":0]), flag: "夸父原") {
            XCTAssertEqual($0, handle)
            return normal
        }
        XCTAssertEqual(direct, normal)
    }
}
