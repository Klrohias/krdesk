import AppKit
import KRDeskCore
import SwiftUI

struct AssistanceView: View {
    static let connectionFormID = "direct-connection-form"

    let host: HostController
    let client: ClientController
    let cloud: CloudModel
    let connections: CloudConnections
    let openSettings: () -> Void
    let revealConnectionForm: () -> Void
    @State private var focusAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("允许他人连接这台 Mac，或发起到另一台设备的远程连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            IncomingCard(host: host, cloud: cloud, connections: connections, openSettings: openSettings)

            ConnectView(client: client, cloud: cloud, connections: connections, focusAddress: $focusAddress)
                .id(Self.connectionFormID)

            RecentDevicesView(client: client) { target in
                guard !connections.connecting, client.prepareConnection(to: target) else { return }
                revealConnectionForm()
                focusAddress = true
            }
        }
    }
}

private struct IncomingCard: View {
    let host: HostController
    let cloud: CloudModel
    let connections: CloudConnections
    let openSettings: () -> Void
    @State private var copiedValue: String?
    @State private var showsFingerprint = false
    @State private var fixedCodeAction: FixedCodeAction?

    private enum FixedCodeAction {
        case edit, startIP, changeAccess(CloudConnections.AccessMode), changeVerification(CodeGate.Mode)
    }

    private var credentialsEnabled: Bool { connections.directEnabled || connections.idEnabled }

    var body: some View {
        DeskCard(title: "允许远程连接", icon: "laptopcomputer.and.arrow.down") {
            Toggle("允许 IP 直连", isOn: Binding(get: { connections.directEnabled }, set: setDirectAccess))
                .labelsHidden()
                .toggleStyle(.switch)
                .help("允许 IP 直连")
        } content: {
            accessSettings

            if !host.error.isEmpty {
                Text(host.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if let error = connections.hostError {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }

            if !host.canControlDesktop {
                HStack {
                    Text("开启前，请先允许录屏与系统录音及辅助功能。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("前往权限设置", action: openSettings)
                }
            } else if host.connected {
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
                case .startIP: connections.setDirectAccess(true)
                case .changeAccess(let mode): connections.setAccessMode(mode)
                case .changeVerification(let mode): host.setMode(mode)
                case .edit, nil: break
                }
            }
        }
    }

    private var accessSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            hostStatus

            if cloud.session != nil {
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
                    Text("通过 ID 接入需要 HTTPS 云平台或本机回环测试服务。")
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
                .fill(host.listening || host.connected || connections.idOnline || connections.sameAccountOnline ? DeskStyle.accent : Color.secondary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(incomingStatus)
                .font(.callout.weight(.medium))
        }
    }

    private var incomingStatus: String {
        if host.connected { return host.status }
        if connections.idOnline { return host.listening ? "\(host.status) · ID 在线" : "等待连接 · ID 在线" }
        if connections.sameAccountOnline, !host.listening { return "等待同账号设备连接" }
        if connections.idEnabled, !connections.directEnabled, host.canControlDesktop { return "正在准备 ID 接入…" }
        return host.status
    }

    private var connectionMenu: some View {
        HStack(spacing: 8) {
            Text("连接方式").accessibilityHidden(true)
            Menu {
                ForEach(CloudConnections.AccessMode.allCases, id: \.self) { mode in
                    Button { selectAccess(mode) } label: {
                        if mode == connections.accessMode { Label(mode.title, systemImage: "checkmark") }
                        else { Text(mode.title) }
                    }
                    .disabled(mode != .ip && !connections.canUseDeviceID)
                }
            } label: {
                Text(connections.accessMode.title)
            }
            .accessibilityLabel("连接方式")
            .accessibilityValue(Text(connections.accessMode.title))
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
        .disabled(!credentialsEnabled)
        .opacity(credentialsEnabled ? 1 : 0.48)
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
        .disabled(!credentialsEnabled)
        .opacity(credentialsEnabled ? 1 : 0.48)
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

    private func setDirectAccess(_ enabled: Bool) {
        if enabled, host.mode.usesFixed, !host.fixedConfigured {
            fixedCodeAction = .startIP
        } else {
            connections.setDirectAccess(enabled)
        }
    }

    private func selectAccess(_ mode: CloudConnections.AccessMode) {
        if host.mode.usesFixed, !host.fixedConfigured {
            fixedCodeAction = .changeAccess(mode)
        } else {
            connections.setAccessMode(mode)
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
