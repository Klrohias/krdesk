import KRDeskCore
import SwiftUI

struct ViewerView: View {
    let client: ClientController
    let window: ViewerWindowController
    @State private var showingFloatingMenu = false
    @State private var showingStreamSettings = false
    @State private var showingFiles = false
    @State private var showingConnectionInfo = false

    private var desktopSession: Bool { client.primaryService == .desktop }

    var body: some View {
        ZStack {
            Color.black
            if client.primaryService == .files, let files = client.fileTransfer {
                FileBrowserView(client: files)
            } else if desktopSession {
                ViewerCanvas(client: client, configuration: client.configuration)
            }
            if client.canShowViewer, client.configuration == nil, (desktopSession || client.fileTransfer == nil) {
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
        .overlay(alignment: .topLeading) {
            if showingConnectionInfo { connectionInfo }
        }
        .overlay {
            if window.isFullScreen {
                FloatingViewerMenu(isPresented: $showingFloatingMenu, onOpen: releaseRemoteInput) {
                    VStack(alignment: .leading, spacing: 12) { menuItems }
                        .buttonStyle(.plain)
                        .padding(14)
                }
            }
        }
        .frame(minWidth: 750, minHeight: 340)
        .navigationTitle(desktopSession ? "krdesk — 远程桌面" : "krdesk — 文件传输")
        .tint(DeskStyle.accent)
        .toolbar {
            if !window.isFullScreen {
                ToolbarItem {
                    Menu { menuItems } label: { Label("会话菜单", systemImage: "ellipsis") }
                        .menuIndicator(.hidden)
                }
            }
        }
        .toolbar(window.isFullScreen ? .hidden : .automatic, for: .windowToolbar)
        .onChange(of: window.isFullScreen) { _, isFullScreen in
            if !isFullScreen { showingFloatingMenu = false }
        }
        .onChange(of: client.viewerTermination, initial: true) { _, termination in
            if termination != nil {
                showingFloatingMenu = false
                showingStreamSettings = false
                showingFiles = false
            }
        }
        .sheet(isPresented: $showingFiles) {
            if let files = client.fileTransfer {
                VStack(spacing: 0) {
                    FileBrowserView(client: files)
                    Button("完成") { showingFiles = false }
                        .keyboardShortcut(.cancelAction)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding()
                }
                .frame(minWidth: 550, minHeight: 380)
            }
        }
        .sheet(isPresented: $showingStreamSettings) {
            VStack(alignment: .leading, spacing: 16) {
                Text("远程画质").font(.headline)
                StreamControls(client: client).disabled(client.active == nil)
                Button("完成") { showingStreamSettings = false }
                    .keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(20)
            .frame(width: 320)
        }
        .sheet(isPresented: Binding(get: { client.accessCodePrompt != nil }, set: { presented in
            if !presented { client.cancelAccessCodePrompt() }
        })) {
            AccessCodeSheet(client: client)
        }
    }

    @ViewBuilder private var menuItems: some View {
        if desktopSession {
            Button {
                showingFloatingMenu = false
                client.muted.toggle()
            } label: {
                Label(client.muted ? "恢复远程声音" : "静音", systemImage: client.muted ? "speaker.slash" : "speaker.wave.2")
            }
            Button("远程画质", systemImage: "slider.horizontal.3") {
                showingFloatingMenu = false
                releaseRemoteInput()
                showingStreamSettings = true
            }
            .disabled(client.active == nil)
            if client.fileTransfer != nil {
                Button("文件传输", systemImage: "folder") {
                    showingFloatingMenu = false
                    releaseRemoteInput()
                    showingFiles = true
                }
            }
        }
        Toggle("查看连接信息", isOn: Binding(get: { showingConnectionInfo }, set: {
            showingConnectionInfo = $0
            showingFloatingMenu = false
        }))
        Button(window.isFullScreen ? "退出全屏" : "进入全屏",
               systemImage: window.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
            showingFloatingMenu = false
            releaseRemoteInput()
            window.toggleFullScreen()
        }
        .disabled(!window.canToggleFullScreen)
        Divider()
        Button("断开连接", systemImage: "xmark.circle", role: .destructive) {
            showingFloatingMenu = false
            client.disconnect()
        }
        .disabled(!client.canShowViewer)
    }

    private var connectionInfo: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(client.status)
            if let active = client.active {
                Text(String(format: "%g Mbps · %d fps", Double(active.bitrate) / 1_000_000, active.fps))
            }
            if !client.stats.isEmpty { Text(client.stats) }
            if client.configuration != nil, !client.error.isEmpty { Text(client.error).foregroundStyle(.red) }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.72), in: .rect(cornerRadius: 8))
        .padding(12)
        .allowsHitTesting(false)
    }

    private func releaseRemoteInput() { client.input(.init(.releaseAll)) }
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
                LabeledContent(prompt.isDeviceID ? "设备 ID" : "远程地址", value: prompt.address)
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
