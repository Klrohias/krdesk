import SwiftUI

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
