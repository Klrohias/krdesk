import KRDeskCore
import SwiftUI

struct ConnectView: View {
    @Bindable var client: ClientController
    let cloud: CloudModel
    let connections: RemoteConnections
    @Binding var focusAddress: Bool
    @State private var inputError: String?
    @FocusState private var addressFocused: Bool
    @Environment(\.openWindow) private var openWindow

    private var addressLabel: LocalizedStringKey { cloud.enabled ? "设备 ID 或远程地址" : "远程地址" }
    private var busy: Bool { connections.connecting || client.connecting || client.canShowViewer }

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
            .disabled(busy)

            if let inputError {
                Text(inputError).font(.callout).foregroundStyle(.red)
            } else if connections.connecting {
                Text("正在建立 P2P 连接…").font(.callout).foregroundStyle(.secondary)
            } else if !client.error.isEmpty {
                Text(client.error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if client.connecting || client.canShowViewer {
                Text(client.status).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if busy {
                    Button(client.connecting || connections.connecting ? "取消连接" : "断开连接") {
                        if connections.connecting { connections.cancelOutgoing() } else { client.disconnect() }
                    }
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
                    Button("文件传输", systemImage: "folder") { connect(service: .files) }
                        .disabled(client.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .controlSize(.large)
        }
        .onChange(of: client.address) { inputError = nil }
        .onChange(of: focusAddress, initial: true) { _, shouldFocus in
            guard shouldFocus else { return }
            addressFocused = true
            focusAddress = false
        }
    }

    private func connect() { connect(service: .desktop) }

    private func connect(service: KRService_Service) {
        guard !busy else { return }
        inputError = nil
        let value = client.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if cloud.enabled, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) {
            do {
                if try connections.connect(deviceID: value, service: service) { showViewer() }
            } catch {
                inputError = error.localizedDescription
            }
        } else if client.connectDirect(service: service) {
            showViewer()
        }
    }

    private func showViewer() { openWindow(id: AppWindow.viewer) }
}
