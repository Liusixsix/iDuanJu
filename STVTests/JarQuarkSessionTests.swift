import XCTest
@testable import STV

final class JarQuarkSessionTests: XCTestCase {
    private func write(_ extra: [String: Any], at folder: URL) throws {
        var record: [String: Any] = ["time": Int64(Date().timeIntervalSince1970 * 1000), "drive": "quark"]
        record.merge(extra) { $1 }
        try JSONSerialization.data(withJSONObject: record)
            .write(to: folder.appendingPathComponent("login-prompt.json"), options: .atomic)
    }

    func testAccountNoticeMayArriveOnlyAsTheCallReturns() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var events: [JarLoginWatch.Event] = []
        let watch = JarLoginWatch(folder: dir, since: Date().addingTimeInterval(-1),
                                  observe: { events.append($0) }, cancel: { _ in XCTFail() })
        try write(["content": "https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532"], at: dir)
        watch.poll()
        try write(["signedIn": true], at: dir)
        watch.poll()
        watch.poll()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last, .confirmed(.quark))
        try write(["signedIn": true, "quarkCookie": "mock", "quarkServiceTicket": "mock"], at: dir)
        watch.requestFinished()
        XCTAssertEqual(Array(events.suffix(3)), [.confirmed(.quark), .ready(.quark), .ended])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("login-prompt.json").path))
        XCTAssertEqual(watch.remainingMs, 0)
    }

    func testConfirmationAloneIsNeverShownAsAccountReady() throws {
        let now = Date()
        for extra in [[:], ["quarkCookie":"fixture"], ["quarkServiceTicket":"fixture"],
                      ["quarkCookie":"", "quarkServiceTicket":"fixture"]] {
            var json: [String: Any] = ["drive":"quark", "signedIn":true, "time":Int64(now.timeIntervalSince1970 * 1000)]
            json.merge(extra) { $1 }
            let bytes = try JSONSerialization.data(withJSONObject: json)
            XCTAssertEqual(JarLoginPrompt.decode(bytes, since: now.addingTimeInterval(-1), now: now), .confirmed(.quark))
            XCTAssertNil(JarLoginPrompt.decode(bytes, since: now.addingTimeInterval(1), now: now))
        }
    }

    func testRevisionFollowsPermissionChangesButStaysRepoLocal() {
        let one = UUID().uuidString, two = UUID().uuidString
        let original = JarQuarkSession.revision(for: one)
        let other = JarQuarkSession.revision(for: two)
        JarQuarkSession.invalidate(one)
        XCTAssertNotEqual(JarQuarkSession.revision(for: one), original)
        let previous = JarQuarkSession.revision(for: one)
        LocalJarAuthorization.setAllowed(false, for: one, config: TVBoxConfig())
        XCTAssertNotEqual(JarQuarkSession.revision(for: one), previous)
        XCTAssertEqual(JarQuarkSession.revision(for: two), other)
    }
}
