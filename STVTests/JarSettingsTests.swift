import XCTest
@testable import STV

final class JarSettingsTests: XCTestCase {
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
        let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        func page(_ data: String) -> JarSettingsPage {
            let images = Array(repeating: ["type": "image", "image": data], count: 3)
            let root: [String: Any] = ["type": "stack", "children": images]
            return JarSettingsPage(RT.json(["ui": ["windows": [["id": 0, "root": root]]]]))
        }
        XCTAssertEqual(page(pixel).rows.compactMap(\.image).count, 2)
        XCTAssertTrue(page("bm90IGEgcG5n").rows.isEmpty)
        XCTAssertTrue(page(String(repeating: "A", count: 530_000)).rows.isEmpty)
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
