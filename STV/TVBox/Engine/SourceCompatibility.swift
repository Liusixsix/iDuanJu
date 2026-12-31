import Foundation

/// Shared only by the restored iOS sources. A numeric label is an identity, not an array index.
enum SourceEpisode {
    static func key(_ label: String) -> String {
        let text = label.lowercased().filter { !$0.isWhitespace }
        var number = text[...]
        for prefix in ["第", "episode", "ep", "e"] where number.hasPrefix(prefix) {
            number = number.dropFirst(prefix.count)
            break
        }
        if let last = number.last, "集话期回".contains(last) { number = number.dropLast() }
        if !number.isEmpty, number.allSatisfy(\.isNumber), let n = Int(number) { return "#\(n)" }
        return text
    }

    static func match(_ old: [HGEpisode], _ index: Int, in target: [HGEpisode]) -> Int? {
        guard old.indices.contains(index), !target.isEmpty else { return nil }
        let id = key(old[index].title)
        if !id.isEmpty {
            let occurrence = old.prefix(index).filter { key($0.title) == id }.count
            let matches = target.indices.lazy.filter { key(target[$0].title) == id }
            if let same = matches.dropFirst(occurrence).first { return same }
        }
        // Two single-film lines often label the same film differently.
        if old.count == 1, target.count == 1, !id.hasPrefix("#"), !key(target[0].title).hasPrefix("#") { return 0 }
        return nil
    }
}

/// Preserve the official order/limit for ordinary sources. Only the two custom families can extend it.
enum RestoredSourceSearch {
    static let gate = AsyncGate(6)

    @MainActor static func switchTargets(excluding current: DramaSource) -> [DramaSource] {
        let settings = SourceGate.shared
        var sources = settings.vodSwitchSources
        if settings.showTVBoxTab, let repo = TVBoxStore.shared.activeRepo {
            var seen = Set(sources)
            for ref in TVBoxStore.shared.visibleSites(repo, adult: settings.unlocked) {
                guard ref.site.searchable, ref.site.changeable, repo.block(ref.site.kind) == nil else { continue }
                // Opening an ordinary video's source picker must not start a dormant JAR.
                if current.tvboxUID == nil, ref.site.kind == .jar, TVBoxStore.engine.status(ref.uid) != .ready { continue }
                let source = DramaSource.tvbox(ref.uid)
                if seen.insert(source).inserted { sources.append(source) }
            }
        }
        return targets(sources.filter { $0 != current }, limit: 12)
    }

    /// Keep the first page responsive for large subscriptions. Search new sites before
    /// requesting a second page, and never poll an exhausted batch again.
    @MainActor final class Batches {
        private var pending: [(sources: [DramaSource], page: Int)] = []

        init?(_ ordered: [DramaSource], limit: Int) {
            let sites = targets(ordered, limit: limit)
            guard sites.count > limit else { return nil }
            pending.append((Array(sites.prefix(limit)), 1))
            for start in stride(from: limit, to: sites.count, by: 6) {
                pending.append((Array(sites[start...].prefix(6)), 1))
            }
        }

        func next(_ load: ([DramaSource], Int) async -> HGPage) async -> HGPage {
            while !pending.isEmpty, !Task.isCancelled {
                let batch = pending.removeFirst()
                var result = await load(batch.sources, batch.page)
                guard !result.items.isEmpty else { continue }
                if result.hasMore { pending.append((batch.sources, batch.page + 1)) }
                result.hasMore = !pending.isEmpty
                return result
            }
            return HGPage(items: [], hasMore: false)
        }
    }

    static func targets(_ sources: [DramaSource], limit: Int) -> [DramaSource] {
        Array(sources.prefix(limit)) + sources.dropFirst(limit).filter { $0.cmsKey != nil || $0.tvboxUID != nil }
    }
}
