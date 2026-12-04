import AppKit
import SwiftUI

struct HostMenu: View {
    let host: HostController
    let connections: RemoteConnections
    let showInDock: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("打开 krdesk…", action: showMainWindow)
        Toggle("允许远程协助", isOn: Binding(get: { connections.assistanceEnabled }, set: { enabled in
            connections.setAssistanceEnabled(enabled)
            if enabled, host.needsFixedCode || !host.canControlDesktop { showMainWindow() }
        }))
        if host.connected {
            Button("断开远程会话", action: host.disconnect)
        }
        Divider()
        Button("退出 krdesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func showMainWindow() {
        showInDock()
        openWindow(id: AppWindow.main)
        NSApp.activate()
    }
}
