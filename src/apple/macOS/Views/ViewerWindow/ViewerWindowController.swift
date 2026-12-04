import AppKit
import Observation

@MainActor @Observable
final class ViewerWindowController: NSObject {
    private enum WindowMode {
        case closed, attaching, windowed, enteringFullScreen, fullScreen, exitingFullScreen

        var isTransitioning: Bool { self == .enteringFullScreen || self == .exitingFullScreen }
    }

    private enum CloseProgress {
        case idle, awaitingConfirmation(UUID, NSWindow), ready(UUID), exitingFullScreen(UUID)

        var terminationID: UUID? {
            switch self {
            case .idle: nil
            case .awaitingConfirmation(let id, _), .ready(let id), .exitingFullScreen(let id): id
            }
        }
    }

    private let client: ClientController
    private var mode = WindowMode.closed
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var transitionWatchdog: Task<Void, Never>?
    @ObservationIgnored private var closeProgress = CloseProgress.idle
    @ObservationIgnored private var previousPresentation: NSApplication.PresentationOptions?
    private let fullScreenPresentation: NSApplication.PresentationOptions = [.fullScreen, .hideMenuBar, .hideDock]

    var isFullScreen: Bool { mode == .fullScreen || mode == .exitingFullScreen }
    var canToggleFullScreen: Bool { (mode == .windowed || mode == .fullScreen) && client.viewerTermination == nil }

    init(client: ClientController) {
        self.client = client
        super.init()
        client.viewerTerminationDidChange = { [weak self] in self?.continueClosingSoon() }
    }

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        restorePresentation()
        transitionWatchdog?.cancel()
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.window = window
        mode = .attaching
        closeProgress = .idle
        center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
        center.addObserver(self, selector: #selector(windowDidEndSheet), name: NSWindow.didEndSheetNotification, object: window)
        center.addObserver(self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification] {
            center.addObserver(self, selector: #selector(mainWindowDidChange), name: name, object: window)
        }
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                     NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            center.addObserver(self, selector: #selector(fullScreenDidChange), name: name, object: window)
        }
        prepare(window)
    }

    func toggleFullScreen() {
        // Leave the toolbar menu or floating popover before changing Spaces.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canToggleFullScreen, let window = self.window, window.attachedSheet == nil else { return }
            self.requestFullScreenChange(on: window)
        }
    }

    private func prepare(_ window: NSWindow) {
        enableFullScreen(on: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.mode == .attaching else { return }
            self.enableFullScreen(on: window)
            self.settleFullScreen(on: window)
        }
    }

    private func enableFullScreen(on window: NSWindow) {
        if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
        var behavior = window.collectionBehavior
        behavior.subtract([.fullScreenNone, .fullScreenAuxiliary])
        behavior.insert(.fullScreenPrimary)
        if window.collectionBehavior != behavior { window.collectionBehavior = behavior }
    }

    private func requestFullScreenChange(on window: NSWindow) {
        enableFullScreen(on: window)
        let next: WindowMode = window.styleMask.contains(.fullScreen) ? .exitingFullScreen : .enteringFullScreen
        beginTransition(next, on: window)
        window.toggleFullScreen(nil)
    }

    @objc private func fullScreenDidChange(_ notification: Notification) {
        guard mode != .closed, let window = notification.object as? NSWindow, window === self.window else { return }
        switch notification.name {
        case NSWindow.willEnterFullScreenNotification:
            beginTransition(.enteringFullScreen, on: window)
        case NSWindow.willExitFullScreenNotification:
            beginTransition(.exitingFullScreen, on: window)
        default:
            settleFullScreen(on: window)
        }
    }

    private func beginTransition(_ next: WindowMode, on window: NSWindow) {
        guard mode != next else { return }
        mode = next
        restorePresentation()
        transitionWatchdog?.cancel()
        // AppKit can reject a transition without posting its did-enter or did-exit notification.
        transitionWatchdog = Task { [weak self, weak window] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, let window, self.window === window, self.mode.isTransitioning else { return }
            self.settleFullScreen(on: window)
        }
    }

    private func settleFullScreen(on window: NSWindow) {
        transitionWatchdog?.cancel()
        transitionWatchdog = nil
        mode = window.styleMask.contains(.fullScreen) ? .fullScreen : .windowed
        updatePresentation(for: window)
        continueClosingSoon()
    }

    private func continueClosingSoon() {
        DispatchQueue.main.async { [weak self] in self?.continueClosing() }
    }

    private func continueClosing() {
        guard mode != .closed, let window else { return }
        let termination = client.viewerTermination
        if closeProgress.terminationID != termination?.id {
            let previous = closeProgress
            closeProgress = .idle
            if case .awaitingConfirmation(_, let sheet) = previous, sheet.sheetParent === window {
                window.endSheet(sheet)
            }
        }
        guard let termination, !mode.isTransitioning, window.attachedSheet == nil else { return }
        if case .idle = closeProgress {
            if let error = termination.error {
                present(error, terminationID: termination.id, on: window)
                return
            }
            closeProgress = .ready(termination.id)
        }
        if case .awaitingConfirmation = closeProgress { return }
        if case .ready = closeProgress, window.styleMask.contains(.fullScreen) {
            closeProgress = .exitingFullScreen(termination.id)
            requestFullScreenChange(on: window)
            return
        }
        window.close()
    }

    private func present(_ message: String, terminationID: UUID, on window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "远程连接中断"
        alert.informativeText = message
        alert.addButton(withTitle: "关闭")
        closeProgress = .awaitingConfirmation(terminationID, alert.window)
        alert.beginSheetModal(for: window) { [weak self] _ in
            guard let self, case .awaitingConfirmation(let id, _) = self.closeProgress, id == terminationID else { return }
            self.closeProgress = .ready(terminationID)
            self.continueClosingSoon()
        }
    }

    @objc private func windowDidEndSheet(_ notification: Notification) {
        continueClosingSoon()
    }

    @objc private func mainWindowDidChange(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window else { return }
        updatePresentation(for: window)
    }

    private func updatePresentation(for window: NSWindow) {
        guard mode == .fullScreen, window.isMainWindow else {
            restorePresentation()
            return
        }
        // Keep the native title bar hidden when the pointer reaches the top edge.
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
        if mode == .closed {
            mode = .attaching
            prepare(window)
        } else {
            enableFullScreen(on: window)
            continueClosingSoon()
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard mode != .closed, let window = notification.object as? NSWindow, window === self.window else { return }
        restorePresentation()
        transitionWatchdog?.cancel()
        transitionWatchdog = nil
        mode = .closed
        closeProgress = .idle
        client.viewerWindowClosed()
    }
}
