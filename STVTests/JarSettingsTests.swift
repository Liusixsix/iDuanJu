import XCTest
import CoreImage.CIFilterBuiltins
import ImageIO
@testable import STV

final class JarSettingsTests: XCTestCase {
    private let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

    private func qrPage(_ payload: String, notices: [String] = [], buttons: [[String: Any]] = []) throws -> String {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(payload.utf8)
        let code = try XCTUnwrap(generator.outputImage).transformed(by: .init(scaleX: 6, y: 6))
        let background = CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -32, dy: -32))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let image = try XCTUnwrap(context.createCGImage(code.composited(over: background), from: background.extent))
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let node = ["type": "image", "image": (png as Data).base64EncodedString()]
        let window: [String: Any] = ["id": 2, "title": "请扫码", "root": node, "buttons": buttons]
        return RT.json(["ui": ["windows": [window]], "notices": notices])
    }

    func testLoginSignalsOnlyComeFromExplicitNotifications() {
        XCTAssertEqual(JarSettingsLogin.signal("夸克网盘登录成功！")?.drive, .quark)
        for alias in ["夸父", "夸父网盘", "夸父云盘", "Quark网盘", "Quark云盘"] {
            XCTAssertEqual(JarSettingsLogin.signal(alias + "登录成功")?.drive, .quark)
            XCTAssertEqual(JarLoginPrompt.Drive.menu("登录" + alias), .quark)
        }
        XCTAssertEqual(JarSettingsLogin.signal("登陆成功")?.state, .success)
        XCTAssertEqual(JarSettingsLogin.signal("登录失败，请重试")?.state, .failed)
        XCTAssertEqual(JarSettingsLogin.signal("二维码已失效")?.state, .expired)
        XCTAssertEqual(JarSettingsLogin.signal("扫码成功，请确认")?.state, .confirming)
        for text in ["已登录＋启用中", "扫码后登录成功", "登录成功后请关闭此页", "其他网盘登录成功", "已完成"] {
            XCTAssertNil(JarSettingsLogin.signal(text))
        }
        let header = JarSettingsPage(#"{"ui":{"windows":[{"id":2,"title":"登陆成功"}]}}"#)
        XCTAssertNil(header.signal(for: .quark, verifiedCode: true))
        let mixed = JarSettingsPage(#"{"notices":["UC登录成功","登录成功"]}"#)
        XCTAssertNil(mixed.signal(for: .quark, verifiedCode: true))
        XCTAssertEqual(mixed.signal(for: .uc, verifiedCode: true), .success)
        let error = JarSettingsPage(#"{"error":"token=hidden","notices":["UC登录成功"]}"#)
        XCTAssertNil(error.signal(for: .uc, verifiedCode: true))
    }

    @MainActor func testLoginMenusOnlyAcceptTheSelectedProviderAndDoNotClaimPersistence() async {
        let providers: [(JarLoginPrompt.Drive, String)] = [
            (.quark, "夸克"), (.uc, "UC"), (.baidu, "百度网盘"), (.aliyun, "阿里云盘"), (.pan115, "115网盘")
        ]
        for (drive, label) in providers {
            let menu = RT.json(["ui": ["windows": [["id": 1, "items": [["text": label]]]]]])
            var reply = #"{"notices":["登录成功"],"ui":{"windows":[]}}"#
            var callbacks = 0
            let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { callbacks += 1 }) { _ in reply }
            await panel.load { menu }
            await panel.update(.item(1, 0))
            XCTAssertEqual(panel.drive, drive)
            XCTAssertEqual(panel.login, .waiting)
            for (other, name) in providers where other != drive {
                reply = RT.json(["notices": [name + "登录成功"], "ui": ["windows": []]])
                await panel.update(.poll)
                XCTAssertEqual(panel.login, .waiting)
            }
            XCTAssertEqual(callbacks, 0)
            reply = RT.json(["notices": [label + "：授权成功！"], "ui": ["windows": []]])
            await panel.update(.poll)
            XCTAssertEqual(panel.login, .success)
            XCTAssertTrue(JarSettingsLogin.success.text(for: drive).contains(drive.title))
            XCTAssertFalse(JarSettingsLogin.success.text(for: drive).contains("保存"))
            await panel.update(.poll)
            XCTAssertEqual(callbacks, 1)
            await panel.close()
        }
    }

    @MainActor func testDirectUCCodeRequiresSubsequentConfirmationAndIgnoresAnotherProvider() async throws {
        let payload = "https://su.uc.cn/1_n0ZCv?token=fixture&client_id=381"
        let qr = try qrPage(payload, notices: ["登陆成功"])
        var reply = #"{"notices":["夸克扫码成功","夸克登录成功"],"ui":{"windows":[]}}"#
        var callbacks = 0
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { callbacks += 1 }) { _ in reply }
        await panel.load { qr }
        XCTAssertEqual(panel.drive, .uc)
        XCTAssertEqual(panel.login, .scan)
        XCTAssertEqual(panel.verified?.absoluteString, payload)
        await panel.update(.poll)
        XCTAssertEqual(callbacks, 0)
        reply = #"{"notices":["扫码成功"],"ui":{"windows":[]}}"#
        await panel.update(.poll)
        XCTAssertNil(panel.verified)
        reply = #"{"notices":["登陆成功"],"ui":{"windows":[]}}"#
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .success)
        XCTAssertEqual(callbacks, 1)
        await panel.close()
    }

    @MainActor func test115RetryKeepsProviderAndCancelRetiresCode() async throws {
        let first = try qrPage("https://115.com/scan/dg-0123456789abcdef0123456789abcdef",
                               buttons: [["id": 5, "text": "刷新二维码"]])
        let fresh = try qrPage("https://115.com/scan/dg-abcdef0123456789abcdef0123456789",
                               buttons: [["id": 6, "text": "取消"]])
        var frames = [first, first, fresh, fresh]
        var events: [String] = []
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { XCTFail("取消不应确认登录") }) { event in
            events.append(event["kind"] as? String ?? "")
            return frames.isEmpty ? "{}" : frames.removeFirst()
        }
        await panel.load { #"{"ui":{"windows":[{"id":8,"items":[{"text":"115网盘"}]}]}}"# }
        await panel.update(.item(8, 0))
        XCTAssertEqual(panel.login, .scan)
        XCTAssertEqual(panel.verified?.host, "115.com")
        await panel.update(.click(2, 5))
        XCTAssertEqual(panel.drive, .pan115)
        XCTAssertEqual(panel.login, .waiting)
        XCTAssertFalse(panel.page.hasImage)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .scan)
        await panel.update(.click(2, 6))
        XCTAssertNil(panel.drive)
        XCTAssertNil(panel.login)
        XCTAssertNil(panel.verified)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertEqual(events, ["item", "click", "poll", "click"])
        await panel.close()
    }

    @MainActor func testUnknownSettingsImageHasNoHandoffOrLoginCallback() async throws {
        let unknown = try qrPage("https://su.uc.cn.example/1_n0ZCv?token=fixture&client_id=381", notices: ["UC登录成功"])
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { XCTFail("未知图片不能确认登录") }) { _ in "{}" }
        await panel.load { unknown }
        XCTAssertTrue(panel.page.hasImage)
        XCTAssertNil(panel.drive)
        XCTAssertNil(panel.login)
        XCTAssertNil(panel.verified)
        await panel.close()
    }

    @MainActor func testConfirmationSurvivesRepeatedScanNoticesAndEmptyFrames() async throws {
        let qr = try qrPage("https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532")
        let empty = #"{"ui":{"windows":[]}}"#
        let confirmed = #"{"notices":["扫描","扫描","扫描","扫描","登陆成功","扫描"],"ui":{"windows":[]}}"#
        var frames = [qr, #"{"notices":["扫码成功"],"ui":{"windows":[]}}"#, empty, confirmed, qr, empty, confirmed]
        var callbacks = 0
        var events: [String] = []
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { callbacks += 1 }) { event in
            events.append(event["kind"] as? String ?? "")
            return frames.isEmpty ? empty : frames.removeFirst()
        }
        await panel.load { qr }
        XCTAssertEqual(panel.login, .scan)
        XCTAssertTrue(panel.page.hasImage)
        XCTAssertNotNil(panel.verified)
        await panel.update(.poll)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .confirming)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertEqual(callbacks, 0)
        await panel.followChanges(panel.revision) { _ in }
        XCTAssertEqual(panel.login, .success)
        for _ in 0..<3 { await panel.update(.poll) }
        XCTAssertEqual(panel.login, .success)
        XCTAssertEqual(callbacks, 1)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertNil(panel.verified)
        XCTAssertTrue(events.allSatisfy { $0 == "poll" })
        await panel.close()
    }

    @MainActor func testOtherProviderAndRetiredCodeCannotConfirmQuark() async throws {
        let other = try qrPage("https://su.uc.cn/1_n0ZCv?token=fixture&client_id=381", notices: ["登陆成功"])
        let quark = try qrPage("https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532")
        let expired = #"{"notices":["二维码已过期"],"ui":{"windows":[]}}"#
        let staleSuccess = #"{"notices":["登录成功"],"ui":{"windows":[]}}"#
        var frames = [other, quark, other, staleSuccess, quark, expired, quark]
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { XCTFail("错误确认账号") }) { _ in
            frames.isEmpty ? "{}" : frames.removeFirst()
        }
        await panel.load { #"{"ui":{"windows":[{"id":8,"items":[{"text":"夸克"}]}]}}"# }
        await panel.update(.item(8, 0))
        XCTAssertEqual(panel.drive, .quark)
        XCTAssertEqual(panel.login, .waiting)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertNil(panel.verified)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .scan)
        await panel.update(.poll)
        await panel.update(.poll)
        XCTAssertNotEqual(panel.login, .success)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .scan)
        await panel.update(.poll)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .expired)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertNil(panel.verified)
        await panel.close()
    }

    @MainActor func testTimeoutKeepsManualRefreshWithoutReplayingSelection() async {
        let menu = #"{"ui":{"windows":[{"id":8,"items":[{"text":"夸克"}]}]}}"#
        var reply = #"{"ui":{"windows":[]}}"#
        var taps = 0
        let panel = JarSettingsPanel("测试", loginMenu: true) { event in
            if event["kind"] as? String == "item" { taps += 1 }
            return reply
        }
        await panel.load { menu }
        await panel.update(.item(8, 0))
        XCTAssertEqual(panel.login, .waiting)
        await panel.followChanges(panel.revision) { _ in }
        XCTAssertEqual(panel.login, .timeout)
        reply = #"{"notices":["登录成功"],"ui":{"windows":[]}}"#
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .timeout)
        reply = #"{"notices":["夸克登录成功"],"ui":{"windows":[]}}"#
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .success)
        XCTAssertEqual(taps, 1)
        await panel.close()
    }

    @MainActor func testAutomaticPollDoesNotDisableOrReplayPendingButtonTap() async {
        let menu = #"{"ui":{"windows":[{"id":8,"items":[{"text":"夸克"}]}]}}"#
        var events: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let panel = JarSettingsPanel("测试", loginMenu: true) { event in
            let kind = event["kind"] as? String ?? ""
            events.append(kind)
            if kind == "poll" && events.count == 1 {
                await withCheckedContinuation { release = $0 }
            }
            return kind == "item" ? #"{"notices":["登录失败"],"ui":{"windows":[]}}"# : menu
        }
        await panel.load { menu }
        let watch = Task { await panel.followChanges(panel.revision) { _ in } }
        let limit = ContinuousClock.now + .seconds(2)
        while release == nil && ContinuousClock.now < limit { await Task.yield() }
        guard let release else {
            watch.cancel()
            await panel.close()
            return XCTFail("轮询未启动")
        }
        XCTAssertFalse(panel.busy)
        let tap = Task { await panel.update(.item(8, 0)) }
        await Task.yield()
        release.resume()
        await tap.value
        await watch.value
        XCTAssertEqual(events.filter { $0 == "item" }.count, 1)
        XCTAssertEqual(panel.login, .failed)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .failed)
        await panel.close()
    }

    @MainActor func testEmptyFramesCanRecoverOrRotateBeforeScanConfirmation() async throws {
        let first = try qrPage("https://su.quark.cn/4_eMHBJ?token=one&client_id=532")
        let fresh = try qrPage("https://su.quark.cn/4_eMHBJ?token=two&client_id=532")
        let empty = #"{"ui":{"windows":[]}}"#
        let heading = #"{"ui":{"windows":[{"id":3,"title":"已登录＋启用中"}]}}"#
        var frames = [empty, empty, first, heading, fresh, first]
        let panel = JarSettingsPanel("测试", loginMenu: true, onSignedIn: { XCTFail("未收到明确确认") }) { _ in
            frames.isEmpty ? "{}" : frames.removeFirst()
        }
        await panel.load { first }
        let original = panel.verified
        await panel.update(.poll)
        await panel.update(.poll)
        XCTAssertFalse(panel.page.hasImage)
        XCTAssertEqual(panel.login, .confirming)
        await panel.update(.poll)
        XCTAssertTrue(panel.page.hasImage)
        XCTAssertEqual(panel.verified, original)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .confirming)
        await panel.update(.poll)
        XCTAssertEqual(panel.login, .scan)
        XCTAssertTrue(panel.verified != nil && panel.verified != original)
        await panel.update(.poll)
        XCTAssertFalse(panel.page.hasImage)
        await panel.close()
    }

    func testScrollableLoginMenuRoutesParentAndNestedButtonClicks() {
        let page = JarSettingsPage("""
        {"ui":{"windows":[{"id":0,"root":{"type":"scroll","children":[
          {"type":"stack","id":15,"tappable":true,"children":[
            {"type":"text","id":16,"text":"登录云盘"},
            {"type":"button","id":17,"tappable":true,"text":"夸克"},
            {"type":"text","id":18,"enabled":false,"text":"不可用"},
            {"type":"input","text":"private"}]},
          {"type":"stack","enabled":false,"children":[
            {"type":"button","id":19,"tappable":true,"text":"已禁用"}]}
        ]}}]}}
        """)
        XCTAssertEqual(page.rows.map(\.text), ["登录云盘", "夸克", "不可用", "已禁用"])
        XCTAssertEqual(page.rows.compactMap(\.action), [.click(0, 15), .click(0, 17)])
    }

    func testToggleStateComesFromHostAndNeverMutatesOnRead() {
        let page = JarSettingsPage("""
        {"ui":{"windows":[{"id":2,"root":{"type":"radios","children":[
          {"type":"radio","id":3,"text":"夸克","tappable":true,"checked":true},
          {"type":"switch","id":4,"text":"选项一","tappable":true,"checked":false},
          {"type":"check","id":5,"text":"选项二","checked":true,"enabled":false}
        ]}}]}}
        """)
        XCTAssertEqual(page.rows.map(\.selected), [true, false, true])
        XCTAssertEqual(page.rows.compactMap(\.action), [.click(2, 3), .click(2, 4)])
    }

    func testOnlyTopWindowAndExplicitActions() {
        let page = JarSettingsPage("""
        {"notices":["已加载"],"ui":{"windows":[{"id":2,"title":"上层菜单"},{
          "id":7,"title":"选择线路","root":{"type":"stack","children":[
            {"type":"text","id":20,"text":"详情","tappable":true},
            {"type":"text","id":21,"text":"不可用","enabled":false,"tappable":true}]},
          "items":[{"text":""},{"text":"线路二","checked":true}],
          "buttons":[{"text":"确定","id":30},{"text":"取消","id":31,"enabled":false}]}]}}
        """)
        XCTAssertEqual(page.notice, "已加载")
        XCTAssertEqual(page.rows.map(\.text), ["选择线路", "详情", "不可用", "线路二", "确定"])
        XCTAssertEqual(page.rows.compactMap(\.action), [.click(7, 20), .item(7, 1), .click(7, 30)])
        XCTAssertTrue(page.rows.contains { $0.selected && $0.text == "线路二" })
        XCTAssertEqual(JarSettingsPage.Event.item(7, 1).fields["index"] as? Int, 1)
        XCTAssertEqual(JarSettingsPage.Event.click(7, 20).fields["view"] as? Int, 20)
    }

    func testDropsPrivateDataAndExternalLinks() {
        let page = JarSettingsPage("""
        {"notices":["完成","Cookie: private"],"ui":{"links":["myapp://go"],"clipboard":"private",
          "windows":[{"id":0,"root":{"type":"stack","children":[
            {"type":"input","text":"private"},{"type":"text","secure":true,"text":"private"},
            {"type":"text","text":"token=private"},{"type":"text","text":"https://example.invalid"},
            {"type":"image","image":"file:///tmp/private"}]}}]}}
        """)
        XCTAssertEqual(page.notice, "完成")
        XCTAssertTrue(page.rows.isEmpty)
    }

    func testLimitsEmbeddedImagesAndWindowSize() {
        func page(_ data: String) -> JarSettingsPage {
            let images = Array(repeating: ["type": "image", "image": data], count: 3)
            let root: [String: Any] = ["type": "stack", "children": images]
            return JarSettingsPage(RT.json(["ui": ["windows": [["id": 0, "root": root]]]]))
        }
        XCTAssertEqual(page(pixel).rows.compactMap(\.image).count, 2)
        XCTAssertTrue(page("bm90IGEgcG5n").rows.isEmpty)
        XCTAssertTrue(page(String(repeating: "A", count: 530_000)).rows.isEmpty)
    }

    @MainActor func testDelayedQuarkWindowSurvivesEmptyFrameAndOnlyPollsAfterClick() async {
        let menu = #"{"ui":{"windows":[{"id":8,"items":[{"text":"夸克"}]}]}}"#
        let empty = #"{"ui":{"windows":[]}}"#
        let qr = #"{"ui":{"windows":[{"id":9,"root":{"type":"image","image":"\#(pixel)"}}]}}"#
        var frames = [
            #"{"notices":["请求中"],"ui":{"windows":[]}}"#, empty,
            #"{"ui":{"windows":[{"id":9,"root":{"type":"progress"}}]}}"#,
            #"{"ui":{"windows":[{"id":9,"root":{"type":"image"}}]}}"#, qr,
            #"{"notices":["已完成"],"ui":{"windows":[]}}"#
        ]
        var events: [String] = []
        let panel = JarSettingsPanel("测试") { event in
            events.append(event["kind"] as? String ?? "")
            return frames.isEmpty ? empty : frames.removeFirst()
        }
        await panel.load { menu }
        XCTAssertTrue(events.isEmpty)
        guard let tap = panel.page.rows.first?.action else { return XCTFail("未显示夸克选项") }
        await panel.update(tap)
        await panel.update(tap) // the old menu item no longer exists
        XCTAssertEqual(events, ["item"])
        XCTAssertTrue(panel.page.waiting)
        XCTAssertFalse(panel.page.rows.isEmpty)
        var sawQR = false
        await panel.followChanges(panel.revision) { _ in sawQR = sawQR || panel.page.hasImage }
        XCTAssertTrue(sawQR)
        XCTAssertEqual(events.filter { $0 != "poll" }, ["item", "closeAll"])
        XCTAssertEqual(panel.page.notice, "已完成")
        XCTAssertTrue(panel.page.rows.isEmpty)
    }

    @MainActor func testLoginShowWithOnlyStatusAndCancelExplainsAlternativeAfterPolling() async {
        let raw = #"{"ui":{"windows":[{"id":1,"title":"已登录＋启用中","buttons":[{"id":8,"text":"取消"}]}]}}"#
        let panel = JarSettingsPanel("我的云盘", loginMenu: true) { _ in raw }
        await panel.load { raw }
        XCTAssertFalse(panel.showLoginHint)
        await panel.followChanges(panel.revision) { _ in }
        XCTAssertTrue(panel.showLoginHint)
        XCTAssertNil(panel.login)
        XCTAssertEqual(panel.page.rows.last?.action, .click(1, 8))
        await panel.close()
    }

    @MainActor func testBackgroundPausesTheWatchAndReturnOnlyRefreshesState() async {
        var events: [String] = []
        let panel = JarSettingsPanel("测试") { event in
            events.append(event["kind"] as? String ?? "")
            return #"{"ui":{"windows":[{"id":3,"title":"夸克"}]}}"#
        }
        await panel.load { #"{"ui":{"windows":[]}}"# }
        await panel.followChanges(panel.revision) { _ in panel.foreground = false }
        XCTAssertTrue(events.isEmpty)
        panel.foreground = true
        await panel.update(.poll)
        XCTAssertEqual(panel.page.rows.first?.text, "夸克")
        XCTAssertEqual(events, ["poll"])
        await panel.close()
    }

    @MainActor func testEmptyFirstResponseEndsWithinBudgetAndClosePreventsLatePolls() async {
        let empty = #"{"ui":{"windows":[]}}"#
        var events: [String] = []
        let panel = JarSettingsPanel("测试") { event in
            events.append(event["kind"] as? String ?? "")
            return empty
        }
        await panel.load { empty }
        XCTAssertTrue(panel.page.waiting)
        await panel.followChanges(panel.revision) { _ in }
        XCTAssertEqual(events, Array(repeating: "poll", count: 10) + ["closeAll"])
        XCTAssertFalse(panel.page.waiting)
        XCTAssertFalse(panel.page.notice.isEmpty)
        await panel.followChanges(panel.revision) { _ in XCTFail("关窗后仍在轮询") }
    }

    @MainActor func testDismissDuringPendingLoginAndDoNotSendStaleInput() async {
        var events: [String] = []
        let panel = JarSettingsPanel("测试") { event in
            events.append(event["kind"] as? String ?? "")
            return "{}"
        }
        await panel.load { #"{"ui":{"windows":[]}}"# }
        await panel.followChanges(panel.revision) { _ in await panel.close() }
        await panel.update(.poll)
        XCTAssertEqual(events, ["closeAll"])
    }

    @MainActor func testNoticeErrorAndDismissalEndPluginSettingExactlyOnce() async {
        for result in [#"{"notices":["已保存"]}"#, "invalid", #"{"ui":{"windows":[{"id":1,"title":"选项"}]}}"#] {
            var events: [String] = []
            let panel = JarSettingsPanel("测试") { event in
                events.append(event["kind"] as? String ?? "")
                return "{}"
            }
            await panel.load { result }
            XCTAssertEqual(events, panel.page.rows.isEmpty ? ["closeAll"] : [])
            await panel.close()
            await panel.update(.poll)
            XCTAssertEqual(events, ["closeAll"])
        }
    }
}
