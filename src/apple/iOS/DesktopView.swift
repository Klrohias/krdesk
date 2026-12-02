import KRDeskCore
import SwiftUI

struct DesktopView: View {
    let client: ClientController
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var showingKeyboard = false
    @State private var showingQuality = false

    var body: some View {
        VStack(spacing: 0) {
            controls
            ZStack {
                Color.black
                DesktopCanvas(client: client, configuration: client.configuration)
                if client.configuration == nil {
                    VStack(spacing: 12) {
                        if client.canShowViewer { ProgressView().tint(.white) }
                        Text(client.error.isEmpty ? client.status : client.error)
                    }
                    .padding()
                    .allowsHitTesting(false)
                }
            }
            .background(alignment: .bottomLeading) {
                if showingKeyboard, client.canInput, client.supportsTextInput {
                    RemoteKeyboard(client: client)
                        .frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
            }
            if showingKeyboard {
                keyboardControls
            } else if !client.error.isEmpty, client.configuration != nil {
                Text(client.error)
                    .font(.caption)
                    .padding(8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background { Color.black.ignoresSafeArea() }
        .sheet(isPresented: $showingQuality) {
            NavigationStack {
                Form {
                    StreamOptions(client: client)
                    if let active = client.active {
                        LabeledContent("当前画质", value: String(format: "%g Mbps · %d fps",
                                                                 Double(active.bitrate) / 1_000_000, active.fps))
                    }
                    if !client.error.isEmpty {
                        Text(client.error).foregroundStyle(.red)
                    }
                }
                .navigationTitle("远程画质")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showingQuality = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: client.canShowViewer, initial: true) { _, connected in
            if !connected { close() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { showingKeyboard = false }
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(client.target?.address ?? "远程桌面")
                    .font(.subheadline.weight(.semibold))
                Text(client.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            tool("键盘", icon: showingKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                showingKeyboard.toggle()
            }
            .disabled(!client.canInput)
            tool(client.muted ? "恢复远程声音" : "静音",
                 icon: client.muted ? "speaker.slash" : "speaker.wave.2") {
                client.muted.toggle()
            }
            tool("远程画质", icon: "slider.horizontal.3") {
                showingKeyboard = false
                showingQuality = true
            }
            .disabled(client.active == nil)
            tool("断开连接", icon: "xmark.circle.fill", action: close)
                .foregroundStyle(.red)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.white.opacity(0.10))
        .environment(\.colorScheme, .dark)
    }

    private var keyboardControls: some View {
        VStack(spacing: 0) {
            if !client.supportsTextInput {
                Text("被控端未启用文本输入")
                    .font(.caption)
                    .padding(.top, 6)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    key("Esc", usage: 41)
                    key("Tab", usage: 43)
                    key("⌫", usage: 42)
                    key("Return", usage: 40)
                    key("←", usage: 80)
                    key("↑", usage: 82)
                    key("↓", usage: 81)
                    key("→", usage: 79)
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .scrollIndicators(.hidden)
        }
        .background(.white.opacity(0.10))
        .environment(\.colorScheme, .dark)
    }

    private func tool(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 40, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func key(_ title: String, usage: UInt16) -> some View {
        Button(title) { client.tapKey(usage) }
    }
}
