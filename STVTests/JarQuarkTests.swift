import XCTest
import CoreImage.CIFilterBuiltins
import UIKit
@testable import STV

final class JarQuarkTests: XCTestCase {
    private let link = "https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532&ssb=weblogin&uc_param_str=&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401%7COPT%3ABACK_BTN_STYLE%400"

    func testProviderAliasesAndUnrelatedNames() {
        for label in ["夸父原1", "夸父智2", "夸克网盘", "夸克扫码", "QUARK-1"] {
            XCTAssertTrue(JarQuark.matches(label), label)
        }
        for label in ["夸父追日", "夸克星球", "SuperQuark", "嘟嘟无限3"] {
            XCTAssertFalse(JarQuark.matches(label), label)
        }
    }

    func testHandOffRequiresOneRecognizedQuarkQR() throws {
        func qr(_ text: String) throws -> CGImage {
            let generator = CIFilter.qrCodeGenerator()
            generator.message = Data(text.utf8)
            generator.correctionLevel = "M"
            let pixels = try XCTUnwrap(generator.outputImage).transformed(by: CGAffineTransform(scaleX: 6, y: 6))
            let bounds = pixels.extent.insetBy(dx: -32, dy: -32)
            let padded = pixels.composited(over: CIImage(color: .white).cropped(to: bounds))
            return try XCTUnwrap(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(padded, from: bounds))
        }
        XCTAssertEqual(JarQuark.link(in: try qr(link))?.absoluteString, link)
        XCTAssertNil(JarQuark.link(in: try qr(link + "&next=unsupported")))
        XCTAssertNil(JarQuark.link(in: try qr("https://su.quark.cn.invalid/4_eMHBJ?token=test&client_id=532")))
        XCTAssertNil(JarQuark.link(in: try qr("https://su.uc.cn/1_n0ZCv?token=test&client_id=381")))
    }

    func testOnlyRepeatedChallengeForSameEpisodeIsSuppressed() {
        let episode = JarQuark.Episode(site: "test", detail: "film", index: 2)
        var state = JarQuark.Dismissal()
        XCTAssertFalse(state.applies(episode, now: 1))
        state.record(episode, now: 2)
        XCTAssertTrue(state.applies(episode, now: 11))
        XCTAssertFalse(state.applies(.init(site: "test", detail: "film", index: 3), now: 3))
        XCTAssertFalse(state.applies(.init(site: "other", detail: "film", index: 2), now: 3))
        XCTAssertFalse(state.applies(.init(site: "test", detail: "other", index: 2), now: 3))
        XCTAssertFalse(state.applies(nil, now: 3))
        XCTAssertFalse(state.applies(episode, now: 12))
    }

    func testDetailIgnoresInvalidCodesAndDismissesOnConfirmation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("login-prompt.json")
        var events = [JarLoginWatch.Event]()
        let watch = JarLoginWatch(folder: dir, since: Date().addingTimeInterval(-1), detail: true,
                                  observe: { events.append($0) }, cancel: { _ in XCTFail() })
        func post(_ drive: String, _ payload: String, signedIn: Bool = false) throws {
            let record: [String: Any] = ["drive": drive, "time": Int64(Date().timeIntervalSince1970 * 1000),
                                        "content": payload, "signedIn": signedIn, "seconds": 180]
            try JSONSerialization.data(withJSONObject: record).write(to: url, options: .atomic)
            watch.poll()
        }
        try post("baidu", "")
        try post("uc", link)
        try post("quark", link + "&next=unknown")
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(watch.remainingMs, 0)
        try post("quark", link)
        XCTAssertGreaterThan(watch.remainingMs, 0)
        guard case .code(let code) = events.first else { return XCTFail("Missing detail sign-in") }
        XCTAssertEqual(code.drive, .quark)
        try post("quark", "", signedIn: true)
        XCTAssertEqual(events.last, .confirmed(.quark))
        watch.requestFinished()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor func testOverlayIsNotKeyAndAnotherRequestCannotReplaceIt() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) })
        let old = scene.windows.first(where: \.isKeyWindow)
        let presenter = JarLoginPresenter()
        let code = JarLoginPrompt(drive: .quark, url: try XCTUnwrap(URL(string: link)), expires: Date().addingTimeInterval(100))
        var rejected = false
        presenter.update(.code(code), request: "one", site: "样例") { XCTFail() }
        defer { presenter.update(.ended, request: "one", site: "") {} }
        let overlay = try XCTUnwrap(scene.windows.first { $0.accessibilityIdentifier == "tvbox.jar.login.overlay" && !$0.isHidden })
        XCTAssertTrue(old === scene.windows.first(where: \.isKeyWindow))
        presenter.update(.code(code), request: "two", site: "另一个") { rejected = true }
        XCTAssertTrue(rejected)
        presenter.update(.ended, request: "two", site: "") {}
        XCTAssertFalse(overlay.isHidden)
        presenter.update(.saved(.quark), request: "one", site: "") {}
        XCTAssertTrue(overlay.isHidden)
    }
}

extension JarQuarkTests {
    func testCancellationIsPerEpisodeAndProvider() {
        let episode = JarQuark.Episode(site: "test", detail: "film", index: 2)
        var state = JarQuark.Dismissal()
        state.record(episode, drive: .uc, now: 1)
        state.record(episode, drive: .baidu, now: 3)
        XCTAssertTrue(state.applies(episode, drive: .uc, now: 4))
        XCTAssertTrue(state.applies(episode, drive: .baidu, now: 4))
        XCTAssertFalse(state.applies(episode, drive: .quark, now: 4))
        XCTAssertFalse(state.applies(episode, drive: .uc, now: 12))
        XCTAssertTrue(state.applies(episode, drive: .baidu, now: 12))
    }

    func testBaiduImageOnlyOffersHandoffForDecodedLoginContent() async throws {
        let raw = "https://wappass.baidu.com/wp/?qrlogin&sign=fixture"
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(raw.utf8)
        let qr = try XCTUnwrap(generator.outputImage).transformed(by: .init(scaleX: 6, y: 6))
        let pixels = qr.composited(over: CIImage(color: .white).cropped(to: qr.extent.insetBy(dx: -32, dy: -32)))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let data = try XCTUnwrap(context.pngRepresentation(of: pixels, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
        let image = try XCTUnwrap(JarLoginImage.decode(data))
        XCTAssertEqual(JarQuark.link(in: image, drive: .baidu)?.absoluteString, raw)
        XCTAssertNil(JarQuark.link(in: image, drive: .uc))
        XCTAssertNil(JarLoginImage.decode(Data("<html>error</html>".utf8)))
        XCTAssertNil(JarLoginImage.decode(Data(repeating: 1, count: 524_289)))
        let unrelated = try XCTUnwrap(URL(string: "https://example.invalid/v2/api/qrcode?sign=fixture"))
        do {
            _ = try await JarLoginImage.fetch(unrelated)
            XCTFail("unexpected remote image")
        } catch let error as URLError { XCTAssertEqual(error.code, .badURL) }
    }
}
