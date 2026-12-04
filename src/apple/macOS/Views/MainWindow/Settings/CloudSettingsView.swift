import SwiftUI

struct CloudSettingsView: View {
    let cloud: CloudModel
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
