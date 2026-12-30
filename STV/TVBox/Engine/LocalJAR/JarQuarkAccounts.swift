import Foundation
import Combine

@MainActor
final class JarQuarkAccounts: ObservableObject {
    static let shared = JarQuarkAccounts()
    @Published private(set) var revision = 0

    nonisolated static func changed() {
        Task { @MainActor in shared.revision &+= 1 }
    }

    nonisolated func accounts(repoID: String) async throws -> [JarQuarkVault.Entry] {
        try await Task.detached { try JarQuarkVault.shared.entries(repoID) }.value
    }

    nonisolated func logout(repoID: String, entry: JarQuarkVault.Entry) async throws {
        try await Task.detached {
            let scope = JarQuarkVault.Scope(repoID: repoID, jar: entry.jar)
            try JarQuarkVault.shared.logout(scope, drive: entry.drive, expected: entry.version)
            JarQuarkSession.invalidate(repoID)
            TVBoxStore.engine.restart(repoID)
            Self.changed()
        }.value
    }
}
