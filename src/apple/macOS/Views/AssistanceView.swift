import AppKit
import SwiftUI

struct AssistanceView: View {
    static let connectionFormID = "direct-connection-form"

    let host: HostController
    let client: ClientController
    let openSettings: () -> Void
    let revealConnectionForm: () -> Void
    @State private var focusConnectionCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("允许他人连接这台 Mac，或发起到另一台设备的远程连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            IncomingCard(host: host, openSettings: openSettings)

            ConnectView(client: client, focusConnectionCode: $focusConnectionCode)
                .id(Self.connectionFormID)

            RecentDevicesView(client: client) { target in
                guard client.prepareConnection(to: target) else { return }
                revealConnectionForm()
                focusConnectionCode = true
            }
        }
    }
}

private struct IncomingCard: View {
    let host: HostController
    let openSettings: () -> Void
    @State private var copiedValue: String?
    @State private var showsFingerprint = false

    var body: some View {
        DeskCard(title: "允许远程连接", icon: "laptopcomputer.and.arrow.down") {
            HStack(spacing: 7) {
                Circle()
                    .fill(host.connected ? Color.green : host.listening ? DeskStyle.accent : Color.secondary)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(host.status)
                    .font(.callout.weight(.medium))
            }

            if host.mode.usesTemporary {
                VStack(alignment: .leading, spacing: 7) {
                    Text("临时验证码").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    HStack {
                        Text(host.temporaryCode)
                            .font(.system(size: 27, weight: .semibold, design: .monospaced))
                            .tracking(3)
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            copy(host.temporaryCode)
                        } label: {
                            Image(systemName: copiedValue == host.temporaryCode ? "checkmark" : "doc.on.doc")
                                .padding(6)
                        }
                        .buttonStyle(.borderless)
                        .help("复制临时验证码")
                        .accessibilityLabel(copiedValue == host.temporaryCode ? "验证码已复制" : "复制临时验证码")
                    }
                }
                .padding(12)
                .background(DeskStyle.accent.opacity(0.08), in: .rect(cornerRadius: 10))
            } else {
                Label("使用设置中保存的固定验证码", systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if host.listening {
                Text("请将本机 IP 地址、UDP 端口和验证码提供给连接方。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if !host.canControlDesktop {
                Text("开启前，请先允许录屏与系统录音及辅助功能。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !host.error.isEmpty {
                Text(host.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }

            HStack(spacing: 10) {
                if host.listening {
                    Button("停止接入") { host.stop() }
                    if host.connected { Button("断开会话", action: host.disconnect) }
                } else if host.canControlDesktop {
                    Button("开启接入", action: host.start).buttonStyle(.borderedProminent)
                } else {
                    Button("前往权限设置", action: openSettings).buttonStyle(.bordered)
                }
            }
            .controlSize(.large)

            if host.listening, let pin = host.pin {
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

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(value, forType: .string) { copiedValue = value }
    }
}
