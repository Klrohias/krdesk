import AppKit
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let host = HostController()
    let client = ClientController()
    let cloud = CloudModel()
    lazy var connections = RemoteConnections(cloud: cloud, host: host, client: client)
    lazy var viewerWindow = ViewerWindowController(client: client)

    private weak var mainWindow: NSWindow?
    private weak var remoteWindow: NSWindow?
    private var hideInitialWindow = false
    private var finishedLaunching = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        hideInitialWindow = launchedAsLoginItem
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(windowVisibilityDidChange), name: name, object: nil)
        }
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
        connections.start()
        finishedLaunching = true
        scheduleInitialWindowClose()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        host.refreshPermissions()
        if finishedLaunching { connections.refreshAssistance() }
        host.refreshLogin()
        cloud.refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // SwiftUI reopens the main scene when there are no remaining windows.
        showInDock()
        if !hasFrontWindow, let minimized = appWindows.first(where: \.isMiniaturized) {
            if sender.isHidden { sender.unhide(nil) }
            minimized.deminiaturize(nil)
            minimized.makeKeyAndOrderFront(nil)
            return false
        }
        return true
    }

    func applicationDidHide(_ notification: Notification) {
        updateDockVisibility()
    }

    func applicationDidUnhide(_ notification: Notification) {
        updateDockVisibility()
    }

    func applicationWillTerminate(_ notification: Notification) {
        connections.shutdown()
        client.disconnect()
        host.stop()
    }

    func attachMainWindow(_ window: NSWindow) {
        if #available(macOS 15.0, *), mainWindow !== window {
            let center = NotificationCenter.default
            if let mainWindow {
                center.removeObserver(self, name: NSWindow.didUpdateNotification, object: mainWindow)
            }
            // SwiftUI may install its toolbar after the window is attached.
            center.addObserver(self, selector: #selector(mainWindowDidUpdate), name: NSWindow.didUpdateNotification, object: window)
            lockToolbarDisplayMode(on: window)
        }
        mainWindow = window
        if #unavailable(macOS 15.0) {
            var behavior = window.collectionBehavior
            behavior.subtract([.fullScreenPrimary, .fullScreenAuxiliary, .fullScreenAllowsTiling])
            behavior.formUnion([.fullScreenNone, .fullScreenDisallowsTiling])
            window.collectionBehavior = behavior
        }
        if !hideInitialWindow { showInDock() }
        scheduleInitialWindowClose()
    }

    @available(macOS 15.0, *)
    @objc private func mainWindowDidUpdate(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        lockToolbarDisplayMode(on: window)
    }

    @available(macOS 15.0, *)
    private func lockToolbarDisplayMode(on window: NSWindow) {
        if let toolbar = window.toolbar, toolbar.allowsDisplayModeCustomization {
            toolbar.allowsDisplayModeCustomization = false
        }
    }

    func attachViewerWindow(_ window: NSWindow) {
        remoteWindow = window
        showInDock()
        viewerWindow.attach(window)
    }

    private var appWindows: [NSWindow] { [mainWindow, remoteWindow].compactMap { $0 } }

    private var hasFrontWindow: Bool {
        !NSApp.isHidden && appWindows.contains { $0.isVisible && !$0.isMiniaturized }
    }

    func showInDock() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }

    private func updateDockVisibility() {
        let policy: NSApplication.ActivationPolicy = hasFrontWindow ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    @objc private func windowVisibilityDidChange(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow || window === remoteWindow else { return }
        // Read visibility after AppKit has finished closing or minimizing the window.
        DispatchQueue.main.async { [weak self] in self?.updateDockVisibility() }
    }

    private func scheduleInitialWindowClose() {
        guard finishedLaunching, hideInitialWindow, let mainWindow else { return }
        hideInitialWindow = false
        DispatchQueue.main.async { [weak mainWindow] in mainWindow?.close() }
    }
}
