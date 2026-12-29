import XCTest

extension PluginUITests {
    func testCMSNetworkOptionsPersistPerSite() {
        launch(["STV_ROUTE": "plugins", "STV_CMS_FIXTURE": "1"])
        tap(el("seg.采集站 (1)"))
        func openSettings() {
            tap(el("cms.more"))
            tap(app.buttons["网络设置"].firstMatch)
            XCTAssertTrue(el("cms.save").waitForExistence(timeout: 6))
        }
        openSettings()
        let lan = el("cms.lan")
        XCTAssertTrue(lan.waitForExistence(timeout: 5))
        let before = lan.value as? String
        XCTAssertNotNil(before)
        let http = el("cms.http").value as? String
        tap(lan)
        tap(el("cms.save"))
        openSettings()
        XCTAssertTrue(lan.waitForExistence(timeout: 5))
        XCTAssertNotEqual(lan.value as? String, before)
        XCTAssertEqual(el("cms.http").value as? String, http)
        tap(lan)
        tap(el("cms.save"))
    }

    func testTVBoxOfflineModes() {
        launch(["STV_TAB": "1", "STV_TVBOX_FIXTURE": "1"])
        XCTAssertTrue(el("tvbox.card").waitForExistence(timeout: 25))
        XCTAssertTrue(el("tvbox.search").waitForExistence(timeout: 5))
        XCTAssertTrue(el("tvbox.config").exists)
        tap(el("tvbox.mode.直播"))
        XCTAssertTrue(el("tvbox.channel.1").waitForExistence(timeout: 15))
        tap(el("tvbox.config"))
        let status = el("tvbox.jar.status")
        for _ in 0..<6 {
            if status.waitForExistence(timeout: 1) { break }
            app.swipeUp()
        }
        XCTAssertTrue(status.waitForExistence(timeout: 3))
        XCTAssertFalse(el("tvbox.bridge").exists)
    }
}
