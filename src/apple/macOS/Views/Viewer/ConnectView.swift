import SwiftUI

struct ConnectView: View {
    @Bindable var client: ClientController
    @Binding var focusConnectionCode: Bool
    @FocusState private var codeFocused: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        DeskCard(title: "发起远程连接", icon: "arrow.up.right") {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 10) {
                    field("远程地址") {
                        TextField("远程地址", text: $client.host, prompt: Text("IP 或主机名"))
                    }
                    field("UDP 端口") {
                        TextField("UDP 端口", text: $client.port)
                    }
                    .frame(width: 74)
                }
                field("访问验证码") {
                    SecureField("访问验证码", text: $client.code, prompt: Text("输入对方提供的验证码"))
                        .focused($codeFocused)
                        .onSubmit(connect)
                }
                if client.remembered {
                    LabeledContent("设备已信任") { Button("忘记设备", action: client.forgetPairing) }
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
                    Button(client.canShowViewer ? "断开连接" : "取消连接", action: client.disconnect)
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
        .onChange(of: focusConnectionCode, initial: true) { _, shouldFocus in
            guard shouldFocus else { return }
            codeFocused = true
            focusConnectionCode = false
        }
    }

    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            content().labelsHidden()
        }
    }

    private func connect() {
        if client.connect() { showViewer() }
    }

    private func showViewer() { openWindow(id: AppWindow.viewer) }
}
