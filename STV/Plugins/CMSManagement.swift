import SwiftUI

/// The official plugin manager only hosts this section. Keep CMS state and controls here.
struct CMSManagement: View {
    @Binding var showCMS: Bool
    @Binding var message: String?
    @ObservedObject private var cms = CMSStore.shared
    @State private var editing: CMSSite?
    @State private var failures: [String: String] = [:]
    private enum CMSFilter: String, CaseIterable {
        case all = "全部", on = "已启用", off = "已停用"
    }

    @State private var cmsQuery = ""
    @State private var cmsFilter: CMSFilter = .all
    @State private var cmsLatencyMs: [String: Int] = [:]
    @State private var testingCMS = false
    @State private var expandedCMSGroups: Set<String> = []
    private var filteredCMSSites: [CMSSite] {
        let q = cmsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return cms.visibleSites.filter { s in
            switch cmsFilter {
            case .all: break
            case .on: if !s.enabled { return false }
            case .off: if s.enabled { return false }
            }
            guard !q.isEmpty else { return true }
            return s.name.localizedCaseInsensitiveContains(q) || s.api.localizedCaseInsensitiveContains(q)
        }
    }

    // MARK: - Mode 3: MacCMS Sites

    @ViewBuilder var body: some View {
        let allSites = cms.visibleSites
        let list = filteredCMSSites
        let deadCount = allSites.filter { (cmsLatencyMs[$0.key] ?? 1) < 0 && $0.enabled }.count
        let grouped = Dictionary(grouping: list) { s -> String in
            if s.adult { return "18+ 采集站" }
            if s.origin.hasPrefix("订阅：") { return "订阅导入" }
            return "手动添加"
        }
        let groupOrder = ["订阅导入", "手动添加", "18+ 采集站"].filter { !(grouped[$0] ?? []).isEmpty }
        let autoExpand = !cmsQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cmsFilter != .all || list.count <= 12

        Group {
            if !allSites.isEmpty {
                DSTextField("搜索采集站名或接口域名…", text: $cmsQuery, icon: "magnifyingglass")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal, 16).padding(.top, 12)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach([
                            (CMSFilter.all, "全部 \(allSites.count)"),
                            (CMSFilter.on, "已启用 \(allSites.filter(\.enabled).count)"),
                            (CMSFilter.off, "已停用 \(allSites.filter { !$0.enabled }.count)"),
                        ], id: \.0) { f, title in
                            Button {
                                DS.tick()
                                withAnimation(DS.select) { cmsFilter = f }
                            } label: { Text(title) }
                                .buttonStyle(ToneChipStyle(on: cmsFilter == f, small: true))
                        }

                        Button {
                            DS.tick()
                            Task { await runCMSSpeedTest(allSites) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "bolt.fill").font(.system(size: 11))
                                Text(testingCMS ? "测速中…" : "一键测速")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(STVTheme.accent)
                            .padding(.horizontal, 10).frame(height: 28)
                            .background(STVTheme.accentSoft, in: Capsule())
                        }
                        .buttonStyle(PressScale())
                        .disabled(testingCMS)

                        if deadCount > 0 {
                            Button {
                                DS.tick()
                                let deadKeys = allSites.filter { (cmsLatencyMs[$0.key] ?? 1) < 0 && $0.enabled }.map(\.key)
                                for k in deadKeys { cms.setEnabled(k, false) }
                                message = "已一键停用 \(deadKeys.count) 个超时/失效采集站"
                            } label: {
                                Text("停用失效 (\(deadCount))")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(DSTone.danger)
                                    .padding(.horizontal, 10).frame(height: 28)
                                    .background(DSTone.dangerSoft, in: Capsule())
                            }
                            .buttonStyle(PressScale())
                        }

                        Button("添加") { showCMS = true }
                            .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(STVTheme.accent)
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.top, 10).padding(.bottom, 6)
            }
        }
        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)

        if allSites.isEmpty {
            DSEmptyState(
                "还没有采集站",
                systemImage: "server.rack",
                message: "支持苹果 CMS JSON 和 XML 采集接口。默认使用 HTTPS，可独立配置各站点。",
                actionTitle: "添加采集站"
            ) { showCMS = true }
                .padding(.top, 36)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
        } else {
            ForEach(groupOrder, id: \.self) { grp in
                let items = grouped[grp] ?? []
                let isOpen = autoExpand || expandedCMSGroups.contains(grp)
                let onCount = items.filter(\.enabled).count

                HStack(spacing: 10) {
                    Button {
                        guard !autoExpand else { return }
                        DS.tick()
                        withAnimation(DS.select) {
                            if isOpen { expandedCMSGroups.remove(grp) } else { expandedCMSGroups.insert(grp) }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(grp).font(.system(size: 14.5, weight: .bold)).foregroundStyle(STVTheme.text)
                            Text("\(onCount)/\(items.count)").font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(STVTheme.secondary)
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        DS.tick()
                        let targetOn = onCount == 0
                        for s in items { cms.setEnabled(s.key, targetOn) }
                        message = "已\(targetOn ? "启用" : "停用")「\(grp)」全部 \(items.count) 个采集站"
                    } label: {
                        Text(onCount > 0 ? "全停" : "全开")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(onCount > 0 ? STVTheme.secondary : STVTheme.accent)
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(Capsule().fill(onCount > 0 ? STVTheme.glass : STVTheme.accentSoft))
                    }
                    .buttonStyle(PressScale())

                    if !autoExpand {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(STVTheme.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: isOpen ? 0 : 2, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(CardSlice(first: true, last: !isOpen).padding(.top, 10).padding(.horizontal, 16))

                if isOpen {
                    ForEach(Array(items.enumerated()), id: \.element.key) { i, s in
                        cmsRow(s)
                            .overlay(alignment: .top) { Hairline().padding(.leading, 56) }
                            .padding(.horizontal, 14)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: i == items.count - 1 ? 2 : 0, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(CardSlice(first: false, last: i == items.count - 1).padding(.horizontal, 16))
                    }
                }
            }
        }
    }

    private func runCMSSpeedTest(_ sites: [CMSSite]) async {
        guard !testingCMS, !sites.isEmpty else { return }
        testingCMS = true
        defer { testingCMS = false }
        let gate = AsyncGate(6)
        await withTaskGroup(of: (String, Int, String?).self) { group in
            for site in sites {
                group.addTask {
                    do {
                        let ms = try await gate.run {
                            let start = Date()
                            _ = try await MacCMSProvider.fetchCategories(api: site.api)
                            return max(1, Int(Date().timeIntervalSince(start) * 1000))
                        }
                        return (site.key, ms, nil)
                    } catch { return (site.key, -1, tvboxErrorText(error)) }
                }
            }
            for await (key, ms, error) in group {
                cmsLatencyMs[key] = ms
                failures[key] = error
            }
        }
        let dead = sites.filter { (cmsLatencyMs[$0.key] ?? 1) < 0 }.count
        message = dead > 0 ? "采集站测速完成：发现 \(dead) 个超时或失效站，可一键停用" : "采集站测速完成：全部 \(sites.count) 个站连通正常"
    }

    private func cmsRow(_ s: CMSSite) -> some View {
        HStack(spacing: 10) {
            IconWell(systemName: "server.rack", size: 32, corner: 10, tint: s.enabled ? STVTheme.accent : STVTheme.tertiary, ground: s.enabled ? STVTheme.accentSoft : STVTheme.glass)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(s.name).dsFont(15.5, .medium).foregroundStyle(STVTheme.text).lineLimit(1)
                    if s.adult { DSTag(text: "18+") }
                    if let lat = cmsLatencyMs[s.key] {
                        DSStatus(text: lat > 0 ? "\(lat)ms" : "失效", tone: lat > 0 ? .ok : .warn)
                    }
                }
                Text("\(URL(string: s.api)?.host ?? s.api) · \(s.categories.count) 个分类").dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary).lineLimit(1)
                if let error = failures[s.key] {
                    Text(error).dsFont(12, relativeTo: .caption).foregroundStyle(DSTone.danger).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Menu {
                Button("网络设置", systemImage: "gearshape") { editing = s }
                Button("检测首条媒体地址", systemImage: "stethoscope") {
                    Task {
                        message = "正在检测「\(s.name)」…"
                        do { message = try await CMSRequest.checkPlayback(s) }
                        catch { message = "「\(s.name)」" + tvboxErrorText(error) }
                    }
                }
                Toggle("成人内容（需片源管理解锁）", isOn: Binding(get: { s.adult }, set: { cms.setAdult(s.key, $0) }))
                Button("删除", systemImage: "trash", role: .destructive) { cms.remove(s.key) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(STVTheme.secondary).frame(width: 36, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("更多")
            .accessibilityIdentifier("cms.more")
            .sheet(isPresented: Binding(
                get: { editing?.key == s.key },
                set: { if !$0 { editing = nil } }
            )) {
                CMSNetworkSheet(site: s) {
                    cmsLatencyMs[s.key] = nil
                    failures[s.key] = nil
                    editing = nil
                }
            }
            DSSwitchControl(isOn: Binding(get: { s.enabled }, set: { cms.setEnabled(s.key, $0) }), label: "启用 \(s.name)")
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plugins.cms.\(s.key)")
    }

}

struct CMSSubscriptionEntries: View {
    let sub: PluginSubscription
    @Binding var message: String?
    @ObservedObject private var cms = CMSStore.shared
    @ObservedObject private var gate = SourceGate.shared

    @ViewBuilder var body: some View {
        let cmsEntries = gate.enableCMS ? sub.cms.filter { !($0.adult ?? false) || gate.unlocked } : []
        if !cmsEntries.isEmpty {
            Text("包含采集站（\(cmsEntries.count)）")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(STVTheme.secondary)
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 4)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
            ForEach(Array(cmsEntries.enumerated()), id: \.element.id) { idx, c in
                HStack(spacing: 10) {
                    IconWell(systemName: "server.rack", size: 30, corner: 8, tint: STVTheme.secondary, ground: STVTheme.glass)
                    Text(c.name).font(.system(size: 14.5, weight: .medium)).foregroundStyle(STVTheme.text).lineLimit(1)
                    Spacer(minLength: 4)
                    if cms.sites.contains(where: { $0.api == (try? CMSStore.normalize(c.api)) }) {
                        Text("已添加").font(.system(size: 12)).foregroundStyle(STVTheme.tertiary)
                    } else {
                        Button {
                            Task {
                                do {
                                    try await cms.add(name: c.name, api: c.api, adult: c.adult ?? false, origin: "订阅：" + sub.url)
                                    message = "已添加采集站 \(c.name)"
                                } catch { message = error.localizedDescription }
                            }
                        } label: { MiniButtonLabel(title: "添加") }
                            .buttonStyle(PressScale())
                    }
                }
                .padding(.vertical, 10).padding(.horizontal, 14)
                .overlay(alignment: .top) { if idx > 0 { Hairline().padding(.leading, 52) } }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(CardSlice(first: idx == 0, last: idx == cmsEntries.count - 1).padding(.horizontal, 16))
            }
        }
    }
}
