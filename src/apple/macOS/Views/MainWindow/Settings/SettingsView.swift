import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var host: HostController
    let client: ClientController
    let cloud: CloudModel
    let connections: RemoteConnections
    @State private var advanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Picker("设置类别", selection: $advanced) {
                Text("远程设置").tag(false)
                Text("高级设置").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 300)

            if advanced {
                CloudSettingsView(cloud: cloud)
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
                    streamSettings
                    sharedFilesSettings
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
        DeskCard(title: "本机", icon: "network") {
            Toggle("允许同帐号设备连接", isOn: Binding(get: { connections.sameAccountEnabled }, set: connections.setSameAccountAccess))
                .toggleStyle(.checkbox)
                .disabled(!cloud.available)
            Text("登录同一帐号的其他设备可从「我的设备」免验证码连接本机。")
                .font(.caption)
                .foregroundStyle(.secondary)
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

    private var sharedFilesSettings: some View {
        DeskCard(title: "文件共享", icon: "folder") {
            if let folder = host.sharedFolder {
                Text(folder.path).font(.callout).textSelection(.enabled)
            }
            Text("允许通过远程协助或同帐号连接，在此文件夹内浏览、上传和下载文件。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("选择共享文件夹…", action: host.chooseSharedFolder)
                if host.sharedFolder != nil {
                    Button("停止共享", action: host.clearSharedFolder)
                }
            }
            .disabled(host.connected)
        }
        .onChange(of: host.sharedFolder) { _, _ in connections.refreshSharedFiles() }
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
}
