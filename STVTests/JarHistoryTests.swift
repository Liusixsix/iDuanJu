import XCTest
@testable import STV

/// Exercise identity and consent without fetching a site or loading a JVM.
final class JarHistoryTests: XCTestCase {
    private func fixture(id: String = UUID().uuidString, change: (inout TVBoxSite) -> Void = { _ in }) -> TVBoxRepo {
        var site = TVBoxSite(key: "jar", name: "同名站", type: 3, api: "csp_Test")
        change(&site)
        let config = TVBoxConfig(spider: "https://host.invalid/test.jar", sites: [site])
        return TVBoxRepo(RepoRecord(id: id, name: "订阅", url: "", trust: .trusted), config)
    }

    private func ref(_ repo: TVBoxRepo) -> SiteRef {
        let runtime = RepoRuntime(repo.id, repo.name, repo.config, trusted: repo.trusted, allowPrivate: false)
        return SiteRef(repo: runtime, site: repo.sites[0].site, uid: repo.sites[0].uid)
    }

    private func target(_ repo: TVBoxRepo, unlocked: Bool = false) throws -> JarHistoryIssue {
        try .target(repo.sites[0].uid, ref: ref(repo), repos: [repo], unlocked: unlocked)
    }

    func testOriginalSourceAndAliasNeverImplicitlyGrantOrPickFirstRepo() throws {
        let original = fixture(), other = fixture(), current = ref(original)
        let issue = try JarHistoryIssue.target("legacy", ref: current, repos: [other, original],
                                               aliases: ["legacy": current.uid], unlocked: false)
        XCTAssertEqual(issue.uid, "legacy")
        XCTAssertEqual(issue.site, original.sites[0])
        XCTAssertEqual(issue.repo.id, original.id)
        XCTAssertFalse(issue.allowed)
        XCTAssertTrue(issue.matchesPlayback(issue.localizedDescription))
        XCTAssertFalse(issue.matchesPlayback("网络超时"))
        XCTAssertThrowsError(try JarHistoryIssue.target("legacy", ref: current, repos: [original], unlocked: false))
        XCTAssertThrowsError(try JarHistoryIssue.target(current.uid, ref: nil, repos: [other], unlocked: false))
        XCTAssertThrowsError(try JarHistoryIssue.target(current.uid, ref: ref(other), repos: [original, other], unlocked: false))
        XCTAssertThrowsError(try JarHistoryIssue.target(current.uid, ref: current, repos: [other], unlocked: false))
    }

    func testUnavailableSourcesDoNotOfferJarGrant() throws {
        let original = fixture()
        var record = original.record
        record.disabled.insert(original.sites[0].uid)
        XCTAssertThrowsError(try target(original.with(record)))
        record = original.record
        record.trust = .ask
        XCTAssertThrowsError(try target(original.with(record)))
        XCTAssertThrowsError(try target(fixture { $0.hide = true }))
        XCTAssertThrowsError(try target(fixture { $0.api = "https://host.invalid/test.js" }))
        let adult = fixture { $0.adult = true }
        XCTAssertThrowsError(try target(adult))
        XCTAssertNoThrow(try target(adult, unlocked: true))
    }

    func testLateDialogCannotGrantRemovedReplacedOrRetargetedSource() throws {
        let original = fixture(), issue = try target(original), other = fixture()
        var newer = original.record
        newer.updatedAt += 1
        let edited = fixture(id: original.id) { $0.ext = "changed" }
        let stale: [JarHistoryIssue?] = [nil, try target(other), try target(original.with(newer)), try target(edited)]
        for active in stale {
            XCTAssertFalse(issue.authorize(shown: original, selected: issue.site, current: active) { XCTFail() })
        }
        XCTAssertFalse(issue.authorize(shown: other, selected: issue.site, current: issue) { XCTFail() })
        XCTAssertFalse(issue.authorize(shown: original, selected: other.sites[0], current: issue) { XCTFail() })
        XCTAssertFalse(issue.allowed)
    }

    func testPlaybackCanRequestConsentAgainAfterArchiveChanged() throws {
        let repo = fixture(), issue = try target(repo), runtime = ref(repo).repo
        defer { LocalJarAuthorization.setAllowed(false, for: repo.id, config: repo.config) }
        LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config)
        XCTAssertTrue(issue.allowed)
        let access = LocalJarAuthorization.Verifier(runtime, source: repo.config.spider)
        try access.check(file: URL(fileURLWithPath: "/old.jar"))
        XCTAssertThrowsError(try access.check(file: URL(fileURLWithPath: "/changed.jar")))
        XCTAssertTrue(LocalJarAuthorization.requiresConfirmation(repo.id, config: repo.config))
        XCTAssertTrue(issue.matchesPlayback(issue.localizedDescription))
        XCTAssertFalse(issue.allowed)
        XCTAssertTrue(issue.authorize(shown: repo, selected: issue.site, current: try target(repo)) {
            LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config)
        })
        XCTAssertFalse(issue.matchesPlayback(issue.localizedDescription))
    }

    func testRetryRequiresConfirmedGrantAndDoesNotOverwriteAnExistingOne() throws {
        let repo = fixture(), issue = try target(repo)
        defer { LocalJarAuthorization.setAllowed(false, for: repo.id, config: repo.config) }
        XCTAssertFalse(issue.authorize(shown: repo, selected: issue.site, current: issue) {})
        XCTAssertTrue(issue.authorize(shown: repo, selected: issue.site, current: issue) {
            LocalJarAuthorization.setAllowed(true, for: repo.id, config: repo.config)
        })
        XCTAssertTrue(issue.allowed)
        XCTAssertFalse(issue.matchesPlayback(issue.localizedDescription))
        XCTAssertTrue(issue.authorize(shown: repo, selected: issue.site, current: issue) { XCTFail() })
    }
}
