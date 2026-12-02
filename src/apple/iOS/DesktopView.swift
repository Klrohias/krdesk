import KRDeskCore
import SwiftUI

struct DesktopView: View {
    let client: ClientController
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("iosRemoteInputMode") private var mode = DesktopInputMode.touch
    @AppStorage("iosRemoteKeyboardMode") private var preferredKeyboard = DesktopKeyboardMode.ime
    @AppStorage("iosRemoteMenuOnRight") private var onRight = true
    @AppStorage("iosRemoteMenuHeight") private var ballHeight = 0.45
    @State private var drawerOpen = false
    @State private var keyboard: DesktopKeyboardMode?
    @State private var showingQuality = false
    @State private var zoomReset = 0
    @State private var zoomed = false

    var body: some View {
        GeometryReader { layout in
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    DesktopCanvas(client: client, configuration: client.configuration, mode: mode,
                                  inputEnabled: scenePhase == .active && client.canInput && !drawerOpen && !showingQuality,
                                  zoomReset: zoomReset, zoomChanged: { zoomed = $0 })
                        .accessibilityIdentifier("remote-desktop")
                    if client.configuration == nil {
                        VStack(spacing: 12) {
                            if client.canShowViewer { ProgressView().tint(.white) }
                            Text(client.error.isEmpty ? client.status : client.error)
                        }
                        .padding(.horizontal, 18)
                        .allowsHitTesting(false)
                    } else if !client.error.isEmpty, !drawerOpen, keyboard == nil, !showingQuality {
                        Text(client.error)
                            .font(.caption)
                            .padding(8)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                    menu
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                if let keyboard {
                    KeyboardDock(client: client, mode: keyboard, availableHeight: layout.size.height,
                                 choose: chooseKeyboard, close: { chooseKeyboard(nil) })
                }
            }
        }
        .foregroundStyle(.white)
        .background { Color.black.ignoresSafeArea() }
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showingQuality) { quality }
        .onChange(of: client.canShowViewer, initial: true) { _, connected in
            if !connected { close() }
        }
        .onChange(of: client.canInput) { _, ready in
            if !ready { chooseKeyboard(nil) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { chooseKeyboard(nil) }
        }
    }

    private var menu: some View {
        GeometryReader { geometry in
            if drawerOpen {
                Color.black.opacity(0.52)
                    .onTapGesture { setDrawer(false) }
                    .accessibilityLabel("关闭远程菜单")
                    .accessibilityAddTraits(.isButton)
                    .transition(.opacity)
                DesktopDrawer(client: client, mode: mode, zoomed: zoomed, close: { setDrawer(false) },
                              chooseMode: chooseMode, openKeyboard: openKeyboard,
                              openQuality: { setDrawer(false); showingQuality = true }, resetZoom: resetZoom,
                              disconnect: close)
                    .frame(width: min(326, max(0, geometry.size.width - 30)))
                    .frame(maxHeight: .infinity)
                    .transition(.move(edge: onRight ? .trailing : .leading).combined(with: .opacity))
                    .frame(maxWidth: .infinity, alignment: onRight ? .trailing : .leading)
            } else if keyboard == nil && !showingQuality {
                FloatingDesktopMenu(onRight: $onRight, fraction: $ballHeight, area: geometry.size) { setDrawer(true) }
            }
        }
    }

    private var quality: some View {
        NavigationStack {
            Form {
                StreamOptions(client: client)
                if let active = client.active {
                    LabeledContent("当前画质", value: String(format: "%g Mbps · %d fps", Double(active.bitrate) / 1_000_000, active.fps))
                }
                if !client.error.isEmpty { Text(client.error).foregroundStyle(.red) }
            }
            .navigationTitle("远程画质")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { showingQuality = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func setDrawer(_ open: Bool) {
        if open { client.input(.init(.releaseAll)) }
        withAnimation(.easeInOut(duration: 0.2)) { drawerOpen = open }
    }

    private func chooseMode(_ value: DesktopInputMode) {
        guard mode != value else { return }
        client.input(.init(.releaseAll))
        mode = value
        zoomed = false
    }

    private func openKeyboard() {
        setDrawer(false)
        chooseKeyboard(client.supportsTextInput ? preferredKeyboard : .standard, remember: false)
    }

    private func chooseKeyboard(_ value: DesktopKeyboardMode?) { chooseKeyboard(value, remember: true) }

    private func chooseKeyboard(_ value: DesktopKeyboardMode?, remember: Bool) {
        guard keyboard != value else { return }
        client.input(.init(.releaseAll))
        if remember, let value { preferredKeyboard = value }
        keyboard = value
    }

    private func resetZoom() {
        zoomReset &+= 1
        zoomed = false
        setDrawer(false)
    }
}
