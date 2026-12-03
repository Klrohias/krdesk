import SwiftUI

struct ConnectView: View {
    @Bindable var client: ClientController
    let cloudEnabled: Bool
    @Binding var focusAddress: Bool
    @FocusState private var addressFocused: Bool
    @Environment(\.openWindow) private var openWindow

    private var addressLabel: LocalizedStringKey { cloudEnabled ? "设备 ID 或远程地址" : "远程地址" }

    var body: some View {
        DeskCard(title: "发起远程连接", icon: "arrow.up.right") {
            VStack(alignment: .leading, spacing: 11) {
                Text(addressLabel).font(.caption.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(addressLabel, text: $client.address, prompt: Text("127.0.0.1:11111"))
                    .focused($addressFocused)
                    .onSubmit(connect)
                if let target = Target(endpoint: client.address), client.isTrusted(target) {
                    LabeledContent("设备已信任") { Button("忘记设备") { client.forgetPairing(for: target) } }
                }
            }
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .disabled(client.connecting || client.active != nil)

            if !client.error.isEmpty {
                Text(client.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if client.connecting || client.active != nil {
                Text(client.status).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if client.connecting || client.active != nil {
                    Button(client.active == nil ? "取消连接" : "断开连接", action: client.disconnect)
                        .buttonStyle(.bordered)
                    if client.canShowViewer {
                        Button("打开远程窗口", action: showViewer).buttonStyle(.borderless)
                    }
                } else {
                    Button(action: connect) {
                        Label("连接", systemImage: "arrow.up.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .onChange(of: focusAddress, initial: true) { _, shouldFocus in
            guard shouldFocus else { return }
            addressFocused = true
            focusAddress = false
        }
    }

    private func connect() {
        if client.connectDirect(cloudEnabled: cloudEnabled) { showViewer() }
    }

    private func showViewer() { openWindow(id: AppWindow.viewer) }
}
