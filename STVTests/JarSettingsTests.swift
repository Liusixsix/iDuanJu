import XCTest
@testable import STV

final class JarSettingsTests: XCTestCase {
    private let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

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
        XCTAssertFalse(panel.showQuarkHint)
        await panel.followChanges(panel.revision) { _ in }
        XCTAssertTrue(panel.showQuarkHint)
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
