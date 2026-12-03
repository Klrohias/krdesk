import AppKit
import KRDeskCore
import SwiftUI

struct SettingsView: View {
    @Bindable var host: HostController
    let client: ClientController
    let cloud: CloudModel
    let cloudConnections: CloudConnections
    @State private var advanced = false
    @State private var fixedCodeDraft = ""
    @State private var savedFixedCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("设置").font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
            Picker("设置类别", selection: $advanced) {
                Text("远程设置").tag(false)
                Text("高级设置").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 300)

            if advanced {
                CloudSettingsView(cloud: cloud, connections: cloudConnections)
            } else {
                remoteSettings
            }
        }
    }

    private var remoteSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 18) {
                    permissions
                    hostSettings
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 18) {
                    accessCodes
                    streamSettings
                }
                .frame(maxWidth: .infinity)
            }
            if !host.error.isEmpty {
                Text(host.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private var permissions: some View {
        DeskCard(title: "macOS 权限", icon: "checkmark.shield") {
            permission("录屏与系统录音", granted: host.screenPermission, action: host.requestScreenPermission)
            permission("辅助功能", granted: host.inputPermission, action: host.requestInputPermission)
            if !host.canControlDesktop {
                Text("如果系统设置里已经开启权限，请确认授权的是当前运行的 krdesk。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("在访达中显示此副本") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    Button("重新检查", action: host.refreshPermissions)
                }
                .controlSize(.small)
            }
        }
    }

    private var hostSettings: some View {
        DeskCard(title: "本机接入", icon: "network") {
            LabeledContent("UDP 端口") {
                TextField("UDP 端口", text: $host.portText)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 88)
                    .disabled(host.listening)
            }
            Toggle("登录时启动", isOn: Binding(get: { host.loginEnabled }, set: host.setLogin))
                .toggleStyle(.switch)
            if !host.loginStatus.isEmpty {
                Text(host.loginStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var accessCodes: some View {
        DeskCard(title: "访问验证", icon: "lock") {
            Picker("验证码模式", selection: Binding(get: { host.mode }, set: host.setMode)) {
                Text("临时验证码").tag(CodeGate.Mode.temporary)
                Text("固定验证码").tag(CodeGate.Mode.fixed)
                Text("任一验证码").tag(CodeGate.Mode.either)
            }
            HStack {
                SecureField(host.fixedConfigured ? "更改固定验证码" : "设置固定验证码", text: $fixedCodeDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(saveFixedCode)
                    .onChange(of: fixedCodeDraft) { _, draft in
                        if !draft.isEmpty { savedFixedCode = false }
                    }
                Button("保存", action: saveFixedCode).disabled(fixedCodeDraft.isEmpty)
            }
            if savedFixedCode {
                Label("固定验证码已保存", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var streamSettings: some View {
        DeskCard(title: "远程画质", icon: "slider.horizontal.3") {
            StreamControls(client: client)
                .disabled(client.connecting)
            if !client.error.isEmpty, client.active != nil {
                Text(client.error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private func permission(_ name: LocalizedStringKey, granted: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent(name) {
            if granted {
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            } else {
                Button("打开系统设置…", action: action)
                    .accessibilityLabel(Text(name) + Text("：打开系统设置"))
            }
        }
    }

    private func saveFixedCode() {
        guard !fixedCodeDraft.isEmpty else { return }
        host.saveFixed(fixedCodeDraft)
        if host.error.isEmpty {
            fixedCodeDraft = ""
            savedFixedCode = true
        }
    }
}
