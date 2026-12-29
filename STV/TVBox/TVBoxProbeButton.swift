import SwiftUI

/// A deeper, opt-in check. Never run scripts or contact video hosts just for importing a config.
struct TVBoxProbeButton: View {
    let ref: TVBoxSiteRef
    @State private var busy = false
    @State private var result: String?

    var body: some View {
        Button { busy = true } label: {
            if busy { DSSpinner(size: 14, tint: STVTheme.accent) }
            else { Image(systemName: "stethoscope").foregroundStyle(STVTheme.accent) }
        }
        .buttonStyle(.plain)
        .frame(width: 34, height: 40)
        .disabled(busy)
        .accessibilityLabel("检测\(ref.site.name)首条媒体地址")
        .alert(ref.site.name, isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(result ?? "") }
        .task(id: busy) {
            guard busy else { return }
            defer { busy = false }
            do { result = try await probe() }
            catch { if !Task.isCancelled { result = tvboxErrorText(error) } }
        }
    }

    private func probe() async throws -> String {
        let provider = TVBoxProvider(source: .tvbox(ref.uid), uid: ref.uid)
        var page = try await provider.list(provider.categories[0], page: 1)
        if page.items.isEmpty, let category = provider.categories.dropFirst().first {
            page = try await provider.list(category, page: 1)
        }
        guard let item = page.items.first else { return "没有可供检测的影片，请手动检查分类" }
        let d = try await provider.detail(item)
        guard let episode = d.episodes.first else { return "详情无剧集" }
        let video = try await provider.resolve(item, episode)
        guard let first = video.streams.first else { return "未解析到可检测的媒体地址" }
        return try await SourceProbe.check(first, net: TVBoxStore.engine.net)
    }
}
