import SwiftUI

@main
struct KRDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        SingleInstanceLock.enforce()
    }

    var body: some Scene {
        Window("krdesk", id: AppWindow.main) {
            MainView(host: delegate.host, client: delegate.client, cloud: delegate.cloud, cloudConnections: delegate.cloudConnections)
                .background {
                    MainWindowLifecycle(didAttach: delegate.attachMainWindow)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .defaultSize(width: 980, height: 640)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowResizability(.contentMinSize)

        Window("krdesk — 远程桌面", id: AppWindow.viewer) {
            ViewerView(client: delegate.client)
        }
        .defaultSize(width: 1000, height: 680)
        .windowResizability(.contentMinSize)

        MenuBarExtra("krdesk", systemImage: "display") {
            HostMenu(host: delegate.host)
        }
    }
}

enum AppWindow {
    static let main = "main"
    static let viewer = "viewer"
}
