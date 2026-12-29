import SwiftUI

struct AddCMSSheet: View {
    let done: (String?) -> Void
    @State private var name = ""
    @State private var api = ""
    @State private var options = CMSConnection()
    @State private var adult = false
    @State private var busy = false
    @State private var error: String?
    @ObservedObject private var gate = SourceGate.shared
    var body: some View {
        DSSheet("添加采集站", onClose: { done(nil) }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    DSTextField("名称（可选）", text: $name, icon: "tag")
                    DSTextField("https://…/api.php/provide/vod/", text: $api, icon: "link", id: "cms.api")
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    if gate.unlocked {
                        Toggle(isOn: $adult) { Text("成人内容（隐藏在片源管理之后）").dsFont(15).foregroundStyle(STVTheme.text) }
                            .toggleStyle(DSSwitch()).padding(.vertical, 6)
                    }
                    CMSNetworkFields(options: $options)
                    Text("添加时会验证接口，默认将 HTTP 升级为 HTTPS。")
                        .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.tertiary).lineSpacing(3)
                    if let error { Text(error).dsFont(13, relativeTo: .footnote).foregroundStyle(DSTone.danger) }
                }
                .padding(.horizontal, 20).padding(.bottom, 12)
            }
        } footer: {
            DSSheetFooter {
                Button(action: add) {
                    ZStack {
                        PillButtonLabel(title: busy ? "" : "添加", expand: true)
                        if busy { DSSpinner(size: 18, tint: STVTheme.onAccent) }
                    }
                }
                .disabled(busy || api.isEmpty).opacity(api.isEmpty ? 0.4 : 1)
            }
            .buttonStyle(PressScale(scale: 0.98))
        }
        .dsSheetChrome([.medium, .large])
    }

    private func add() {
        busy = true; error = nil
        Task {
            do { let s = try await CMSStore.shared.add(name: name, api: api, adult: adult, options: options); done("已添加采集站 \(s.name)（\(s.categories.count) 个分类）") }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

struct CMSNetworkSheet: View {
    let site: CMSSite
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options = CMSConnection()
    @State private var error: String?

    var body: some View {
        DSSheet("采集站网络设置", onClose: { dismiss() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(site.name).dsFont(16, .semibold).foregroundStyle(STVTheme.text)
                    Text(TVBoxUrl.host(site.api)).dsFont(13).foregroundStyle(STVTheme.secondary)
                    CMSNetworkFields(options: $options)
                    if let error { Text(error).dsFont(13).foregroundStyle(DSTone.danger) }
                }
                .padding(.horizontal, 20).padding(.bottom, 12)
            }
        } footer: {
            DSSheetFooter {
                Button {
                    do {
                        try options.validate()
                        options.save(site.api)
                        done()
                    } catch { self.error = error.localizedDescription }
                } label: { PillButtonLabel(title: "保存", expand: true) }
                .accessibilityIdentifier("cms.save")
            }
        }
        .onAppear { options = CMSConnection.read(site.api) }
        .dsSheetChrome([.medium, .large])
    }
}

private struct CMSNetworkFields: View {
    @Binding var options: CMSConnection
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("允许此站使用 HTTP 接口", isOn: $options.allowHTTP)
                .accessibilityIdentifier("cms.http")
            Toggle("允许此站访问局域网", isOn: $options.allowLAN)
                .accessibilityIdentifier("cms.lan")
            Text("仅对本机此站生效。HTTP 不加密，局域网访问只应对可信站点开启。")
                .dsFont(12, relativeTo: .caption).foregroundStyle(STVTheme.secondary)
            Stepper("接口超时 \(options.seconds) 秒", value: $options.seconds, in: 5...60, step: 5)
            DisclosureGroup("自定义请求头") {
                VStack(spacing: 10) {
                    DSTextField("User-Agent（可选）", text: $options.agent, icon: "globe", id: "cms.ua")
                    DSTextField("Referer（可选）", text: $options.referer, icon: "link", id: "cms.referer")
                        .keyboardType(.URL)
                    Text("同时用于采集接口与媒体请求，请勿填写密钥或登录凭证。")
                        .dsFont(12).foregroundStyle(STVTheme.secondary)
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(.top, 8)
            }
        }
        .font(.system(size: 15)).foregroundStyle(STVTheme.text).toggleStyle(DSSwitch())
    }
}
