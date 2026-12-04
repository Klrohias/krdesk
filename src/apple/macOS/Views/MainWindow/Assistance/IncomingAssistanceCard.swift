import AppKit
import KRDeskCore
import SwiftUI

struct IncomingAssistanceCard: View {
    let host: HostController
    let cloud: CloudModel
    let connections: RemoteConnections
    let openSettings: () -> Void
    @State private var copiedValue: String?
    @State private var showsFingerprint = false
    @State private var fixedCodeAction: FixedCodeAction?

    private enum FixedCodeAction {
        case edit, enableAssistance, changeVerification(CodeGate.Mode)
    }

    var body: some View {
        DeskCard(title: "允许远程协助", icon: "laptopcomputer.and.arrow.down") {
            Toggle("允许远程协助", isOn: Binding(get: { connections.assistanceEnabled }, set: setAssistance))
                .labelsHidden()
                .toggleStyle(.switch)
        } content: {
            accessSettings

            if connections.assistanceEnabled, !host.error.isEmpty {
                Text(host.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if connections.assistanceEnabled, let error = connections.hostError {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }

            if !host.canControlDesktop {
                HStack {
                    Text("控制桌面需要录屏与系统录音和辅助功能权限。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("前往权限设置", action: openSettings)
                }
            }
            if host.connected {
                Button("断开会话", action: host.disconnect)
            }
        }
        .sheet(isPresented: Binding(get: { fixedCodeAction != nil }, set: { presented in
            if !presented { fixedCodeAction = nil }
        })) {
            FixedCodeSheet(host: host) {
                let action = fixedCodeAction
                fixedCodeAction = nil
                switch action {
                case .enableAssistance: connections.setAssistanceEnabled(true)
                case .changeVerification(let mode): host.setMode(mode)
                case .edit: connections.refreshAssistance()
                case nil: break
                }
            }
        }
    }

    private var accessSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            hostStatus

            if connections.cloudSignedIn {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    GridRow {
                        connectionMenu
                        verificationMenu
                    }
                    GridRow(alignment: .top) {
                        deviceID
                        accessCode
                    }
                }
                if cloud.signaling == nil {
                    Text("通过 ID 连接需要 HTTPS 云平台或本机回环测试服务。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                verificationMenu
                accessCode
            }

            if host.listening, let pin = host.pin {
                Text("请将本机 IP 地址、UDP 端口和验证码提供给连接方。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("查看本机设备指纹", systemImage: "checkmark.shield") {
                    showsFingerprint.toggle()
                }
                .buttonStyle(.link)
                .popover(isPresented: $showsFingerprint) {
                    DeviceFingerprintView(pin: pin).padding()
                }
            }
            if connections.idOnline {
                Text("请将设备 ID 和验证码提供给连接方。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var hostStatus: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(host.listening || host.connected || connections.idOnline ? DeskStyle.accent : Color.secondary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(incomingStatus)
                .font(.callout.weight(.medium))
        }
    }

    private var incomingStatus: String {
        if host.connected { return host.status }
        if !connections.assistanceEnabled { return "远程协助已关闭" }
        if !host.canControlDesktop, host.sharedFolder == nil { return "等待 macOS 授权" }
        if host.needsFixedCode { return "请先设置固定验证码" }
        if connections.idOnline { return host.listening ? "\(host.status) · ID 在线" : "等待连接 · ID 在线" }
        if !host.listening, connections.assistanceMode != .ip { return "正在准备 ID 远程协助…" }
        return host.status
    }

    private var connectionMenu: some View {
        HStack(spacing: 8) {
            Text("连接方式").accessibilityHidden(true)
            Menu {
                ForEach(RemoteAccessSettings.Mode.allCases, id: \.self) { mode in
                    Button { connections.setAssistanceMode(mode) } label: {
                        if mode == connections.assistanceMode { Label(mode.title, systemImage: "checkmark") }
                        else { Text(mode.title) }
                    }
                    .disabled(mode != .ip && !connections.canUseDeviceID)
                }
            } label: {
                Text(connections.assistanceMode.title)
            }
            .accessibilityLabel("连接方式")
            .accessibilityValue(Text(connections.assistanceMode.title))
        }
    }

    private var deviceID: some View {
        credentialColumn("设备 ID") {
            if let id = cloud.localDevice?.publicId {
                copyableCredential(id, label: "复制设备 ID", copiedLabel: "设备 ID 已复制")
            } else {
                Text(cloud.loading ? "正在读取…" : "未取得设备 ID")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .disabled(!connections.assistanceEnabled)
        .opacity(connections.assistanceEnabled ? 1 : 0.48)
    }

    private var verificationMenu: some View {
        HStack(spacing: 8) {
            Text("验证方式").accessibilityHidden(true)
            Menu {
                ForEach(CodeGate.Mode.allCases, id: \.self) { mode in
                    Button {
                        selectMode(mode)
                    } label: {
                        if host.mode == mode {
                            Label(modeTitle(mode), systemImage: "checkmark")
                        } else {
                            Text(modeTitle(mode))
                        }
                    }
                }
                Divider()
                Button("修改固定验证码") { fixedCodeAction = .edit }
            } label: {
                Text(modeTitle(host.mode))
            }
            .accessibilityLabel("验证方式")
            .accessibilityValue(Text(modeTitle(host.mode)))
        }
        .disabled(!connections.assistanceEnabled)
        .opacity(connections.assistanceEnabled ? 1 : 0.48)
    }

    private var accessCode: some View {
        credentialColumn(host.mode.usesTemporary ? "临时验证码" : "固定验证码") {
            if host.mode.usesTemporary {
                copyableCredential(host.temporaryCode, label: "复制临时验证码", copiedLabel: "验证码已复制")
            } else {
                Text(host.fixedConfigured ? "已设置" : "未设置")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(!connections.assistanceEnabled)
        .opacity(connections.assistanceEnabled ? 1 : 0.48)
    }

    private func credentialColumn<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyableCredential(_ value: String, label: LocalizedStringKey, copiedLabel: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Text(value).font(.title2.weight(.semibold).monospacedDigit()).textSelection(.enabled)
            Button { copy(value) } label: {
                Image(systemName: copiedValue == value ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(Text(label))
            .accessibilityLabel(Text(copiedValue == value ? copiedLabel : label))
        }
    }

    private func modeTitle(_ mode: CodeGate.Mode) -> LocalizedStringKey {
        switch mode {
        case .temporary: "临时验证码"
        case .fixed: "固定验证码"
        case .either: "临时+固定验证码"
        }
    }

    private func setAssistance(_ enabled: Bool) {
        if enabled, host.needsFixedCode {
            fixedCodeAction = .enableAssistance
        } else {
            connections.setAssistanceEnabled(enabled)
        }
    }

    private func selectMode(_ mode: CodeGate.Mode) {
        if mode.usesFixed, !host.fixedConfigured {
            fixedCodeAction = .changeVerification(mode)
        } else {
            host.setMode(mode)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) { copiedValue = value }
    }
}

private struct FixedCodeSheet: View {
    let host: HostController
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var error: String?
    @FocusState private var codeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("修改固定验证码").font(.title2.bold())
            Text("请输入 8 至 64 字节的验证码，不能包含控制字符。")
                .font(.callout)
                .foregroundStyle(.secondary)
            SecureField("固定验证码", text: $code)
                .textFieldStyle(.roundedBorder)
                .focused($codeFocused)
                .onSubmit(save)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!CodeGate.validFixedCode(code))
            }
        }
        .padding(24)
        .frame(width: 390)
        .onAppear { codeFocused = true }
    }

    private func save() {
        guard CodeGate.validFixedCode(code) else { return }
        host.saveFixed(code)
        if host.error.isEmpty {
            code = ""
            saved()
        } else {
            error = host.error
        }
    }
}
