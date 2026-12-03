import SwiftUI

struct CloudSettingsView: View {
    let cloud: CloudModel
    let connections: CloudConnections
    @State private var address = ""

    var body: some View {
        DeskCard(title: "云平台", icon: "cloud") {
            Toggle("启用云平台", isOn: Binding(get: { cloud.enabled }, set: {
                cloud.configure(enabled: $0, address: cloud.address)
            }))
            .toggleStyle(.switch)

            LabeledContent("API URL") {
                HStack {
                    TextField("https://cloud.example.com", text: $address)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(save)
                    Button("保存", action: save).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines) == cloud.address || invalidAddress)
                }
            }
            if invalidAddress {
                Text("请输入 HTTPS 地址。本机或局域网的测试服务可使用 HTTP。")
                    .font(.caption).foregroundStyle(.red)
            }
            Toggle("允许同账号设备控制本机", isOn: Binding(get: { connections.hosting }, set: connections.setHosting))
                .toggleStyle(.switch)
                .disabled(!cloud.available)
            if cloud.enabled, cloud.session != nil, cloud.signaling == nil {
                Text("云直连需要 HTTPS，或使用本机回环地址联调。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = connections.hostError { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .onAppear { address = cloud.address }
    }

    private var invalidAddress: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && CloudAPI.endpoint(address) == nil
    }

    private func save() {
        if !invalidAddress {
            cloud.configure(enabled: cloud.enabled, address: address)
            address = cloud.address
        }
    }
}

struct CloudAccountView: View {
    let cloud: CloudModel
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(cloud.session == nil ? "登录云平台" : "云平台账号").font(.title2.bold())
            Text(cloud.address).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let session = cloud.session {
                LabeledContent("用户名", value: session.account.username)
                LabeledContent("本机设备", value: cloud.localDevice?.name ?? (cloud.loading ? "正在读取…" : "未注册"))
                Button("退出登录", role: .destructive, action: cloud.logout)
                    .disabled(cloud.loading)
            } else {
                TextField("用户名", text: $username)
                SecureField("密码", text: $password)
                    .onSubmit(login)
            }
            if let error = cloud.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                if cloud.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if cloud.session == nil {
                    Button("登录", action: login)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canLogin)
                }
            }
        }
        .padding(24)
        .frame(width: 400)
    }

    private var canLogin: Bool { cloud.available && !cloud.loading && !username.isEmpty && !password.isEmpty }

    private func login() {
        guard canLogin else { return }
        cloud.login(username: username, password: password)
        password = ""
    }
}

struct CloudDevicesView: View {
    let cloud: CloudModel
    let connections: CloudConnections
    let client: ClientController
    @Environment(\.openWindow) private var openWindow
    @State private var renaming: CloudDevice?
    @State private var newName = ""

    var body: some View {
        DeskCard(title: "云平台设备", icon: "cloud") {
            HStack {
                Text(cloud.session?.account.username ?? "").foregroundStyle(.secondary)
                Spacer()
                if cloud.loading { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise", action: cloud.refresh)
                    .disabled(cloud.loading)
            }
            if let error = cloud.error { Text(error).font(.caption).foregroundStyle(.red) }
            if let error = connections.viewerError { Text(error).font(.caption).foregroundStyle(.red) }
            if connections.connecting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在建立 P2P 连接…")
                    Spacer()
                    Button("取消", action: connections.cancelOutgoing)
                }
            }
            if cloud.devices.isEmpty && !cloud.loading && cloud.error == nil {
                Text("该账号下暂无已注册设备。").foregroundStyle(.secondary)
            }
            ForEach(cloud.devices) { device in
                if device.id != cloud.devices.first?.id { Divider() }
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer").foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(device.name).fontWeight(.medium)
                        Text(device.platform).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if device.id == cloud.localDevice?.id { Text("本机").font(.caption).foregroundStyle(.secondary) }
                    if device.canConnect, device.id != cloud.localDevice?.id, cloud.signaling != nil {
                        Button("连接") { connections.connect(device) { openWindow(id: AppWindow.viewer) } }
                            .disabled(connections.connecting || client.connecting || client.canShowViewer)
                    }
                    Button("重命名") {
                        newName = device.name
                        renaming = device
                    }
                    .disabled(cloud.loading)
                    .accessibilityLabel("重命名 \(device.name)")
                }
            }
        }
        .sheet(item: $renaming) { device in
            VStack(alignment: .leading, spacing: 16) {
                Text("重命名设备").font(.title2.bold())
                TextField("设备名称", text: $newName)
                    .onSubmit { saveName(device) }
                HStack {
                    Spacer()
                    Button("取消") { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button("保存") { saveName(device) }.keyboardShortcut(.defaultAction)
                        .disabled(!canSaveName)
                }
            }
            .padding(24)
            .frame(width: 360)
        }
    }

    private var canSaveName: Bool {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.unicodeScalars.count <= 80 &&
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) && !cloud.loading
    }

    private func saveName(_ device: CloudDevice) {
        guard canSaveName else { return }
        cloud.rename(device, to: newName)
        renaming = nil
    }
}
