import SwiftUI

struct ConnectionsView: View {
    @Bindable var client: ClientController
    @State private var showingDesktop = false
    @State private var openDesktopAfterConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section("远程设备") {
                    TextField("IP 地址或主机名", text: $client.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("remote-address")
                    TextField("UDP 端口", text: $client.port)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("remote-port")
                    SecureField("访问验证码", text: $client.code)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("remote-code")
                        .onSubmit(connect)
                    if client.remembered {
                        Button("忘记设备指纹", role: .destructive, action: client.forgetPairing)
                    }
                }
                .disabled(client.connecting)

                StreamOptions(client: client)
                    .disabled(client.connecting)

                Section {
                    if client.connecting {
                        ProgressView(client.status)
                        Button("取消连接", role: .cancel, action: client.disconnect)
                    } else {
                        Button(action: connect) { Label("连接", systemImage: "arrow.up.right") }
                            .accessibilityIdentifier("connect")
                    }
                    if !client.error.isEmpty {
                        Text(client.error).foregroundStyle(.red)
                    }
                }

                if !client.recentDevices.isEmpty {
                    Section("最近连接") {
                        ForEach(client.recentDevices) { device in
                            Button {
                                _ = client.prepareConnection(to: device.target)
                            } label: {
                                Label(device.target.address, systemImage: "desktopcomputer")
                            }
                        }
                    }
                    .disabled(client.connecting)
                }
            }
            .navigationTitle("krdesk")
            .sheet(isPresented: Binding(get: { client.deviceConfirmation != nil }, set: { presented in
                if !presented { client.cancelDeviceConfirmation() }
            }), onDismiss: {
                if openDesktopAfterConfirmation {
                    openDesktopAfterConfirmation = false
                    showingDesktop = client.canShowViewer
                }
            }) {
                if let device = client.deviceConfirmation {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                LabeledContent("远程地址", value: device.address)
                                Text("请与被控端显示的 SHA-256 指纹核对。")
                                    .foregroundStyle(.secondary)
                                Text(device.pin.fingerprint)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("device-fingerprint")
                            }
                            .padding()
                        }
                        .navigationTitle("信任远程设备")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("取消", action: client.cancelDeviceConfirmation)
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("信任并连接") {
                                    openDesktopAfterConfirmation = client.confirmDevice()
                                }
                                    .accessibilityIdentifier("trust-and-connect")
                            }
                        }
                    }
                    .presentationDetents([.medium, .large])
                }
            }
            .fullScreenCover(isPresented: $showingDesktop, onDismiss: client.disconnect) {
                DesktopView(client: client) { showingDesktop = false }
            }
        }
    }

    private func connect() {
        if client.connect() { showingDesktop = true }
    }
}

struct StreamOptions: View {
    @Bindable var client: ClientController

    var body: some View {
        Section("画质") {
            Picker("码率", selection: $client.tier) {
                ForEach(ClientController.Bitrate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if client.tier == .custom {
                TextField("自定义码率（Mbps）", text: $client.customMbps)
                    .keyboardType(.decimalPad)
            }
            Picker("帧率", selection: $client.fps) {
                Text("30 fps").tag(UInt16(30))
                Text("60 fps").tag(UInt16(60))
            }
            if client.active != nil {
                Button(client.changing ? "正在应用…" : "应用到当前会话", action: client.apply)
                    .disabled(client.changing)
            }
        }
    }
}
