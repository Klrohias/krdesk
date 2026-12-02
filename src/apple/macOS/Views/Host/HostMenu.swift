import AppKit
import SwiftUI

struct HostMenu: View {
    let host: HostController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(host.status)
        Button("打开 krdesk…", action: showMainWindow)
        Button(host.listening ? "停止接入" : "开启接入") {
            if host.listening {
                host.stop()
            } else {
                host.start()
                if !host.listening { showMainWindow() }
            }
        }
        if host.connected {
            Button("断开远程会话", action: host.disconnect)
        }
        Divider()
        Button("退出 krdesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func showMainWindow() {
        openWindow(id: AppWindow.main)
        NSApp.activate()
    }
}
