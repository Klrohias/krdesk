import AppKit
import Carbon
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let host = HostController()
    let client = ClientController()
    let cloud = CloudModel()
    lazy var cloudConnections = CloudConnections(cloud: cloud, host: host, client: client)

    private weak var mainWindow: NSWindow?
    private var hideInitialWindow = false
    private var finishedLaunching = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        hideInitialWindow = launchedAsLoginItem
    }

    private var launchedAsLoginItem: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let loginItem = AEKeyword(keyAELaunchedAsLogInItem)
        return event?.paramDescriptor(forKeyword: loginItem) != nil ||
            event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == loginItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hideInitialWindow = hideInitialWindow || launchedAsLoginItem
        host.launch()
        cloud.restore()
        cloudConnections.start()
        finishedLaunching = true
        scheduleInitialWindowClose()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        host.refreshPermissions()
        host.refreshLogin()
        cloud.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cloudConnections.shutdown()
        client.disconnect()
        host.stop(persist: false)
    }

    func attachMainWindow(_ window: NSWindow) {
        mainWindow = window
        scheduleInitialWindowClose()
    }

    private func scheduleInitialWindowClose() {
        guard finishedLaunching, hideInitialWindow, let mainWindow else { return }
        hideInitialWindow = false
        DispatchQueue.main.async { [weak mainWindow] in mainWindow?.close() }
    }
}

struct MainWindowLifecycle: NSViewRepresentable {
    let didAttach: (NSWindow) -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(didAttach: didAttach) }

    func updateNSView(_ view: ObserverView, context: Context) {}

    final class ObserverView: NSView {
        let didAttach: (NSWindow) -> Void

        init(didAttach: @escaping (NSWindow) -> Void) {
            self.didAttach = didAttach
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(didAttach:)") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { didAttach(window) }
        }
    }
}
