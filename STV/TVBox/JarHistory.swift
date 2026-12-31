import SwiftUI

/// A failed foreground destination can offer explicit consent. Queries and
/// prefetch use the same provider, but never present UI or start a grant.
struct JarHistoryIssue: LocalizedError {
    let uid: String                  // original history key, including migrated aliases
    let repo: TVBoxRepo
    let site: TVBoxSiteRef
    private let verifier: LocalJarAuthorization.Verifier

    var errorDescription: String? { "继续访问「\(repo.name)」的「\(site.site.name)」需要 JAR 授权。" }

    /// Resolve the original reference, never the hub's active subscription.
    static func target(_ uid: String, ref: SiteRef?, repos: [TVBoxRepo], aliases: [String: String] = [:], unlocked: Bool) throws -> Self {
        guard let ref, ref.site.kind == .jar, uid == ref.uid || aliases[uid] == ref.uid,
              let repo = repos.first(where: { $0.id == ref.repo.id }),
              repo.error == nil, repo.config == ref.repo.config,
              let site = repo.sites.first(where: { $0.uid == ref.uid && $0.site == ref.site }) else {
            throw TVBoxError("原站点已移除或配置已变更，请在 TVBox 中检查原订阅。")
        }
        guard !site.site.hide, repo.enabled(uid), repo.enabled(site.uid), !site.site.adult || unlocked else {
            throw TVBoxError("原站点已隐藏或停用，请在 TVBox 中检查原订阅。")
        }
        guard ref.repo.trusted, repo.trusted else {
            throw TVBoxError("请先在 TVBox 中核实并信任原订阅。")
        }
        let verifier = LocalJarAuthorization.Verifier(ref.repo, source: repo.config.jarOf(ref.site))
        return Self(uid: uid, repo: repo, site: site, verifier: verifier)
    }

    @MainActor static func current(_ uid: String) throws -> Self {
        guard LocalJarHost.isAvailable else { throw TVBoxError(LocalJarHost.unavailableReason) }
        guard SourceGate.shared.showTVBoxTab else { throw TVBoxError("请先启用 TVBox。") }
        return try target(uid, ref: TVBoxStore.engine.site(uid), repos: TVBoxStore.shared.repos,
                          aliases: TVBoxStore.shared.state.aliases, unlocked: SourceGate.shared.unlocked)
    }

    func matches(_ other: Self) -> Bool {
        uid == other.uid && site == other.site && repo.id == other.repo.id &&
            repo.record.updatedAt == other.repo.record.updatedAt && repo.config == other.repo.config
    }

    var allowed: Bool { verifier.allowed }

    func authorize(shown: TVBoxRepo, selected: TVBoxSiteRef, current: Self?, grant: () -> Void) -> Bool {
        guard let current, matches(current), selected == site, shown.id == repo.id, shown.trusted,
              shown.record.updatedAt == repo.record.updatedAt, shown.config == repo.config else { return false }
        if !allowed { grant() }
        return allowed
    }

    /// Errors are stored as text by the player. Require both the original
    /// message and an actually missing grant for this exact site.
    func matchesPlayback(_ message: String) -> Bool { errorDescription == message && !allowed }

    @MainActor static func playback(_ source: DramaSource, message: String?) -> Self? {
        guard let message, let uid = source.tvboxUID, let issue = try? current(uid),
              issue.matchesPlayback(message) else { return nil }
        return issue
    }
}

struct JarHistoryPrompt: View {
    let issue: JarHistoryIssue
    var canContinue: () -> Bool = { true }
    let retry: () -> Void
    @State private var asking: TVBoxRepo?
    @State private var changed = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.shield").font(.title2)
            Text(changed ? "站点状态已变化，请重新打开。" : issue.localizedDescription)
                .multilineTextAlignment(.center)
            if !changed {
                Button {
                    guard phase == .active, canContinue() else { return }
                    guard let target = try? JarHistoryIssue.current(issue.uid), issue.matches(target) else {
                        changed = true
                        return
                    }
                    if target.allowed { retry() } else { asking = target.repo }
                } label: {
                    PillButtonLabel(title: issue.allowed ? "继续加载" : "查看授权", small: true)
                }
                .buttonStyle(PressScale())
                .accessibilityIdentifier("tvbox.history.authorize")
            }
        }
        .padding()
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        .padding()
        .frame(maxWidth: .infinity)
        // A full-screen cover can trigger player teardown and reset the current episode.
        .alert("允许在本机运行 JAR？", isPresented: Binding(
            get: { asking != nil }, set: { if !$0 { asking = nil } }
        ), presenting: asking) { shown in
            Button("仅本次允许并继续加载") { resume(shown, remember: false) }
            Button("记住授权并继续加载") { resume(shown, remember: true) }
            Button("取消", role: .cancel) {}
        } message: { shown in
            Text(shown.jarConsentMessage(site: issue.site))
        }
    }

    private func resume(_ shown: TVBoxRepo, remember: Bool) {
        guard phase == .active, canContinue() else { return }
        let granted = issue.authorize(shown: shown, selected: issue.site, current: try? JarHistoryIssue.current(issue.uid)) {
            TVBoxStore.shared.setJarAllowed(shown, true, remember: remember)
        }
        if granted { retry() } else { changed = true }
    }
}
