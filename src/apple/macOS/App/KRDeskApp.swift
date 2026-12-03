import SwiftUI

@main
struct KRDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        SingleInstanceLock.enforce()
    }

    var body: some Scene {
        Window("krdesk", id: AppWindow.main) {
            if #available(macOS 15.0, *) {
                main.windowFullScreenBehavior(.disabled)
            } else {
                main
            }
        }
        .defaultSize(width: 980, height: 640)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowResizability(.contentMinSize)

        Window("krdesk — 远程桌面", id: AppWindow.viewer) {
            if #available(macOS 15.0, *) {
                viewer
                    .windowResizeBehavior(.enabled)
                    .windowFullScreenBehavior(.enabled)
            } else {
                viewer
            }
        }
        .defaultSize(width: 1000, height: 680)
        .windowResizability(.contentMinSize)

        MenuBarExtra("krdesk", systemImage: "display") {
            HostMenu(host: delegate.host, connections: delegate.cloudConnections, showInDock: delegate.showInDock)
        }
    }

    private var main: some View {
        MainView(host: delegate.host, client: delegate.client, cloud: delegate.cloud, cloudConnections: delegate.cloudConnections)
            .background {
                WindowAttachment(didAttach: delegate.attachMainWindow)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    private var viewer: some View {
        ViewerView(client: delegate.client, window: delegate.viewerWindow)
            .background {
                WindowAttachment(didAttach: delegate.attachViewerWindow)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

enum AppWindow {
    static let main = "main"
    static let viewer = "viewer"
}
