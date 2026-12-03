import AppKit
import KRDeskCore
import SwiftUI

struct AssistanceView: View {
    static let connectionFormID = "direct-connection-form"

    let host: HostController
    let client: ClientController
    let cloudEnabled: Bool
    let openSettings: () -> Void
    let revealConnectionForm: () -> Void
    @State private var focusAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("允许他人连接这台 Mac，或发起到另一台设备的远程连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            IncomingCard(host: host, cloudEnabled: cloudEnabled, openSettings: openSettings)

            ConnectView(client: client, cloudEnabled: cloudEnabled, focusAddress: $focusAddress)
                .id(Self.connectionFormID)

            RecentDevicesView(client: client) { target in
                guard client.prepareConnection(to: target) else { return }
                revealConnectionForm()
                focusAddress = true
            }
        }
    }
}

private struct IncomingCard: View {
    let host: HostController
    let cloudEnabled: Bool
    let openSettings: () -> Void
    @State private var copiedValue: String?
    @State private var showsFingerprint = false
    @State private var fixedCodeAction: FixedCodeAction?

    private enum FixedCodeAction {
        case edit, startHosting, changeMode(CodeGate.Mode)
    }

    var body: some View {
        DeskCard(title: "允许远程连接", icon: "laptopcomputer.and.arrow.down") {
            Toggle("允许远程连接", isOn: Binding(get: { host.listening }, set: setHosting))
                .labelsHidden()
                .toggleStyle(.switch)
        } content: {
            accessSettings

            if !host.error.isEmpty {
                Text(host.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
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
                case .startHosting: host.start()
                case .changeMode(let mode): host.setMode(mode)
                case .edit, nil: break
                }
            }
        }
    }

    private var accessSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if cloudEnabled {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    GridRow {
                        hostStatus
                        verificationMenu
                    }
                    GridRow(alignment: .top) {
                        credentialColumn("设备 ID") {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("111111111").font(.title2.weight(.semibold).monospacedDigit())
                                Text("占位").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        accessCode
                    }
                }
            } else {
                hostStatus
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
        }
    }

    private var hostStatus: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(host.listening || host.connected ? DeskStyle.accent : Color.secondary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(host.status)
                .font(.callout.weight(.medium))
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
        .disabled(!host.listening)
        .opacity(host.listening ? 1 : 0.48)
    }

    private var accessCode: some View {
        credentialColumn(host.mode.usesTemporary ? "临时验证码" : "固定验证码") {
            if host.mode.usesTemporary {
                HStack(spacing: 8) {
                    Text(host.temporaryCode)
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .textSelection(.enabled)
                    Button {
                        copy(host.temporaryCode)
                    } label: {
                        Image(systemName: copiedValue == host.temporaryCode ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("复制临时验证码")
                    .accessibilityLabel(copiedValue == host.temporaryCode ? "验证码已复制" : "复制临时验证码")
                }
            } else {
                Text(host.fixedConfigured ? "已设置" : "未设置")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func credentialColumn<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!host.listening)
        .opacity(host.listening ? 1 : 0.48)
    }

    private func modeTitle(_ mode: CodeGate.Mode) -> LocalizedStringKey {
        switch mode {
        case .temporary: "临时验证码"
        case .fixed: "固定验证码"
        case .either: "临时+固定验证码"
        }
    }

    private func setHosting(_ enabled: Bool) {
        if !enabled {
            host.stop()
            return
        }
        host.refreshPermissions()
        if host.canControlDesktop, host.mode.usesFixed, !host.fixedConfigured {
            fixedCodeAction = .startHosting
        } else {
            host.start()
        }
    }

    private func selectMode(_ mode: CodeGate.Mode) {
        if mode.usesFixed, !host.fixedConfigured {
            fixedCodeAction = .changeMode(mode)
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
