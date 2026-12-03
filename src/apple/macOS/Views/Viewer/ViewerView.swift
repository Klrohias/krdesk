import SwiftUI

struct ViewerView: View {
    let client: ClientController
    @State private var showingStreamSettings = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                ViewerCanvas(client: client, configuration: client.configuration)
                if client.configuration == nil {
                    VStack(spacing: 10) {
                        if (client.connecting && client.accessCodePrompt == nil) || client.active != nil {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                        Text(client.error.isEmpty ? client.status : client.error).foregroundStyle(.white)
                    }
                    .padding()
                    .allowsHitTesting(false)
                }
            }
            HStack {
                Text(client.status)
                Spacer()
                if let active = client.active {
                    Text(String(format: "%g Mbps · %d fps", Double(active.bitrate) / 1_000_000, active.fps))
                }
                if client.configuration != nil, !client.error.isEmpty { Text(client.error).foregroundStyle(.red) }
                Text(client.stats)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
        }
        .frame(minWidth: 750, minHeight: 340)
        .tint(DeskStyle.accent)
        .toolbar {
            ToolbarItem {
                Button {
                    client.muted.toggle()
                } label: {
                    Label(client.muted ? "恢复远程声音" : "静音",
                          systemImage: client.muted ? "speaker.slash" : "speaker.wave.2")
                }
            }
            ToolbarItem {
                Button {
                    showingStreamSettings.toggle()
                } label: {
                    Label("远程画质", systemImage: "slider.horizontal.3")
                }
                .disabled(client.active == nil)
                .popover(isPresented: $showingStreamSettings, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) { StreamControls(client: client) }
                        .padding()
                        .frame(width: 300)
                }
            }
            ToolbarItem {
                Button("断开连接", systemImage: "xmark.circle", action: client.disconnect)
                    .disabled(client.active == nil && !client.connecting)
            }
        }
        .sheet(isPresented: Binding(get: { client.accessCodePrompt != nil }, set: { presented in
            if !presented { client.cancelAccessCodePrompt() }
        })) {
            AccessCodeSheet(client: client)
        }
        .onDisappear(perform: client.disconnect)
    }
}

private struct AccessCodeSheet: View {
    let client: ClientController
    @State private var code = ""
    @State private var remember = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        if let prompt = client.accessCodePrompt {
            VStack(alignment: .leading, spacing: 14) {
                Text("输入访问验证码").font(.title2.bold())
                LabeledContent("远程地址", value: prompt.address)
                SecureField("访问验证码", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .focused($codeFocused)
                    .onSubmit(submit)
                    .disabled(prompt.submitting)
                Toggle("记住验证码", isOn: $remember)
                    .toggleStyle(.checkbox)
                    .disabled(prompt.submitting)
                if let error = prompt.error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                HStack {
                    if prompt.submitting { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("取消", role: .cancel, action: client.cancelAccessCodePrompt)
                        .keyboardShortcut(.cancelAction)
                    Button("连接", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(prompt.submitting || !(1...64).contains(code.utf8.count))
                }
            }
            .padding(24)
            .frame(width: 385)
            .tint(DeskStyle.accent)
            .onChange(of: prompt.submitting, initial: true) { _, submitting in
                if !submitting { codeFocused = true }
            }
        }
    }

    private func submit() {
        guard client.accessCodePrompt?.submitting == false, (1...64).contains(code.utf8.count) else { return }
        client.submitAccessCode(code, remember: remember)
        code = ""
    }
}
