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

extension JarPlaybackTests {
    func testOtherDriveVariantsReuseTheMediaResolverWithoutLosingQualityChoices() throws {
        let entries: [(JarLoginPrompt.Drive, [String])] = [
            (.uc, ["UC网盘", "UC原2", "优汐无限3", "UCPan"]), (.baidu, ["百度网盘", "嘟嘟智1", "Baidu"]),
            (.aliyun, ["阿里云盘", "AliyunDrive", "Alipan"]), (.pan115, ["115", "115生活", "115网盘", "115Pan"])
        ]
        let handle = root + "/drive/item?part=1"
        let fixture = RT.json(["url": handle, "parse": 0])
        let a = "https://cdn.example/a.m3u8", b = "https://cdn.example/b.m3u8"
        for (drive, names) in entries {
            for name in names {
                XCTAssertEqual(JarQuark.drive(for: name), drive)
                let resolved = try JarPlayback.normalize(fixture, flag: name) { value in
                    XCTAssertEqual(value, handle)
                    return a
                }
                XCTAssertEqual(resolved, a)
                let result = try JarPlayback.normalize(RT.json(["url": [a, b, a]]), flag: name) { _ in XCTFail(); return "" }
                XCTAssertEqual(try PlayerResult.parse(result).urls.map(\.url), [a, b])
            }
        }
        for other in ["1151", "115集", "阿里巴巴", "百度百科", "优汐剧场", "夸父追日", "UCinema", "嘟嘟车"] {
            XCTAssertNil(JarQuark.drive(for: other))
            XCTAssertEqual(try JarPlayback.normalize(fixture, flag: other) { _ in XCTFail(); return "" }, fixture)
        }
    }
}

extension JarPlaybackTests {
    func testOriginalDriveEscapesOnlyRawPathAndQueryUTF8() throws {
        let signature = "K=a+b%2Fc%3D&K=%2b%2f&empty=&flag&redirect=https%3A%2F%2Fx.invalid%2Fa%3Fa%3D1&n=1&n=2"
        let inputs = [
            ("/drive/proxy/夸克/片 01[4K].mp4?name=片&" + signature,
             "/drive/proxy/%E5%A4%B8%E5%85%8B/%E7%89%87%2001%5B4K%5D.mp4?name=%E7%89%87&" + signature),
            ("/media?" + signature + "&v=中文+繁%20體", "/media?" + signature + "&v=%E4%B8%AD%E6%96%87+%E7%B9%81%20%E9%AB%94"),
            ("/drive/a%20b/片%25%ab%ZZ?next=x?y=100%&a=|{}", "/drive/a%20b/%E7%89%87%25%ab%25ZZ?next=x?y=100%25&a=%7C%7B%7D"),
            ("/media?" + signature, "/media?" + signature),
            ("/drive/a.mp4?x=%E7%89%87&txt=e\u{301}", "/drive/a.mp4?x=%E7%89%87&txt=e%CC%81")
        ]
        for (raw, expected) in inputs {
            let input = RT.json(["url": root + raw, "parse": 0])
            var calls = 0
            let direct = try JarPlayback.normalize(input, flag: "夸父原1") { address in
                calls += 1
                XCTAssertEqual(Array(address.utf8), Array((self.root + expected).utf8))
                XCTAssertEqual(JarPlayback.proxyAddress(address), address)
                return "result"
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(direct, "result")
        }
    }

    func testEscapeDoesNotBroadenLocalMediaScopeOrChangeExternalAddresses() throws {
        for suffix in ["/drive/片/../x", "/drive/%2f片", "/drive/%2e%2E/片", "/drive/\\x",
                       "/drive/片%5Cx", "/drive/片#segment", "/media?x=a\r\nb", "/proxy?do=片",
                       "/drive/" + String(repeating: "片", count: 7_300)] {
            XCTAssertNil(JarPlayback.proxyAddress(root + suffix))
        }
        let ordinary = "https://cdn.example/片.mp4?x=a+b%2B&x=2"
        for address in [ordinary, root.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/media?x=片",
                        "http://127.0.0.1:9978/proxy?do=片"] {
            let input = RT.json(["url": address, "parse": 0])
            XCTAssertEqual(try JarPlayback.normalize(input, flag: "夸父原1") { _ in XCTFail(); return "" }, input)
        }
    }

    func testDirectMediaNullIsNotAPluginEmptyReplyAndDoesNotSwitchQuality() throws {
        let raw = #"{"result":null}"#
        XCTAssertThrowsError(try LocalJarHost.decode(raw)) { error in
            XCTAssertEqual(error as? TVBoxError, TVBoxError("JAR 站点没有返回结果"))
        }
        XCTAssertThrowsError(try LocalJarHost.decode("{}", directMedia: true)) { error in
            XCTAssertEqual(error as? TVBoxError, TVBoxError("JAR 站点没有返回结果"))
        }
        let input = RT.json(["url": ["原画", root + "/drive/片", "备用", root + "/media?a=1"], "parse": 0])
        var seen = [String]()
        XCTAssertThrowsError(try JarPlayback.normalize(input, flag: "夸父原1") { address in
            seen.append(address)
            return try LocalJarHost.decode(raw, directMedia: true)
        }) { error in
            XCTAssertEqual(error as? TVBoxError, JarPlayback.noDirectMedia)
        }
        XCTAssertEqual(seen, [root + "/drive/%E7%89%87"])
        XCTAssertThrowsError(try LocalJarHost.decode(#"{"errorCode":"cancel","result":null}"#, directMedia: true)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }
}
