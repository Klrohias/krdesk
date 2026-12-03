import AppKit
import Observation

@MainActor @Observable
final class ViewerWindowController: NSObject {
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var windowClosed = false
    @ObservationIgnored private var previousPresentation: NSApplication.PresentationOptions?
    @ObservationIgnored private var disconnectSheet: (id: UUID, window: NSWindow)?
    private let client: ClientController
    private let fullScreenPresentation: NSApplication.PresentationOptions = [.fullScreen, .hideMenuBar, .hideDock]

    private(set) var isFullScreen = false
    private(set) var canToggleFullScreen = false

    init(client: ClientController) {
        self.client = client
    }

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        restorePresentation()
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.window = window
        windowClosed = false
        disconnectSheet = nil
        center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(windowDidEndSheet), name: NSWindow.didEndSheetNotification, object: window)
        center.addObserver(self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            center.addObserver(self, selector: #selector(mainWindowDidChange), name: name, object: window)
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.willExitFullScreenNotification,
                     NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(fullScreenDidChange), name: name, object: window)
        }

        prepare(window)
    }

    func toggleFullScreen() {
        // Let the toolbar menu or floating popover finish closing first.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.windowClosed, let window = self.window, window.attachedSheet == nil else { return }
            self.enableFullScreen(on: window)
            window.toggleFullScreen(nil)
        }
    }

    func updateSessionEnd() {
        // Allow the viewer to dismiss its quality or access-code sheet first.
        DispatchQueue.main.async { [weak self] in self?.presentSessionEnd() }
    }

    private func presentSessionEnd() {
        guard !windowClosed, let window else { return }
        let termination = client.viewerTermination
        if let sheet = disconnectSheet {
            guard sheet.id != termination?.id else { return }
            disconnectSheet = nil
            if sheet.window.sheetParent === window { window.endSheet(sheet.window) }
        }
        guard let termination, window.attachedSheet == nil else { return }
        guard let error = termination.error else {
            window.close()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "远程连接中断"
        alert.informativeText = error
        alert.addButton(withTitle: "关闭")
        disconnectSheet = (termination.id, alert.window)
        alert.beginSheetModal(for: window) { [weak self, weak window] _ in
            DispatchQueue.main.async {
                guard let self, let window, self.window === window,
                      self.disconnectSheet?.id == termination.id else { return }
                self.disconnectSheet = nil
                if self.client.viewerTermination?.id == termination.id { window.close() }
            }
        }
    }

    @objc private func windowDidEndSheet(_ notification: Notification) {
        updateSessionEnd()
    }

    private func prepare(_ window: NSWindow) {
        enableFullScreen(on: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, !self.windowClosed else { return }
            self.enableFullScreen(on: window)
            self.isFullScreen = window.styleMask.contains(.fullScreen)
            self.canToggleFullScreen = true
            self.updatePresentation(for: window)
            self.presentSessionEnd()
        }
    }

    private func enableFullScreen(on window: NSWindow) {
        if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
        var behavior = window.collectionBehavior
        behavior.subtract([.fullScreenNone, .fullScreenAuxiliary])
        behavior.insert(.fullScreenPrimary)
        if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
    }

    @objc private func fullScreenDidChange(_ notification: Notification) {
        guard !windowClosed, let window = notification.object as? NSWindow, window === self.window else { return }
        if notification.name == NSWindow.willExitFullScreenNotification {
            restorePresentation()
            return
        }
        isFullScreen = window.styleMask.contains(.fullScreen)
        updatePresentation(for: window)
    }

    @objc private func mainWindowDidChange(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window else { return }
        updatePresentation(for: window)
    }

    private func updatePresentation(for window: NSWindow) {
        guard !windowClosed, isFullScreen, window.isMainWindow else {
            restorePresentation()
            return
        }
        // Suppress the screen-edge menu bar that also reveals the native title bar.
        let current = NSApp.presentationOptions
        if current != fullScreenPresentation {
            previousPresentation = current
            NSApp.presentationOptions = fullScreenPresentation
        }
    }

    private func restorePresentation() {
        guard let previousPresentation else { return }
        self.previousPresentation = nil
        if NSApp.presentationOptions == fullScreenPresentation {
            NSApp.presentationOptions = window?.styleMask.contains(.fullScreen) == true ? previousPresentation : []
        }
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window else { return }
        if windowClosed {
            windowClosed = false
            prepare(window)
        } else {
            enableFullScreen(on: window)
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard !windowClosed, let window = notification.object as? NSWindow, window === self.window else { return }
        restorePresentation()
        windowClosed = true
        canToggleFullScreen = false
        isFullScreen = false
        disconnectSheet = nil
        client.viewerWindowClosed()
    }
}
