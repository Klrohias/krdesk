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
            Toggle("允许同账号设备连接本机", isOn: Binding(get: { connections.sameAccountEnabled }, set: connections.setSameAccountAccess))
                .toggleStyle(.checkbox)
                .disabled(!cloud.available)
            Text("开启后，同账号设备可从「我的设备」免验证码连接，关闭 IP 直连或设备 ID 接入也不影响。")
                .font(.caption).foregroundStyle(.secondary)
            if cloud.enabled, cloud.session != nil, cloud.signaling == nil {
                Text("云直连需要 HTTPS，或使用本机回环地址联调。")
                    .font(.caption).foregroundStyle(.secondary)
            }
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

extension CloudDevice {
    var icon: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "android", "ios": "smartphone"
        case "ipados": "ipad"
        case "web": "globe"
        default: "display"
        }
    }
}
