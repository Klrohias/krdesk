import AppKit
import SwiftUI

struct HostMenu: View {
    let host: HostController
    let connections: CloudConnections
    let showInDock: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(host.status)
        if connections.idOnline { Text("ID 在线") }
        if connections.sameAccountOnline { Text("同账号设备可接入") }
        Button("打开 krdesk…", action: showMainWindow)
        Button(connections.directEnabled ? "停用 IP 直连" : "启用 IP 直连") {
            let enable = !connections.directEnabled
            connections.setDirectAccess(enable)
            if enable, !host.listening { showMainWindow() }
        }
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
