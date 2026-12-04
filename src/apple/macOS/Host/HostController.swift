import AppKit
import KRDeskCore
import Observation
import ServiceManagement

@MainActor
@Observable
final class HostController {
    var portText = String(UserDefaults.standard.object(forKey: "hostPort") as? Int ?? Int(Wire.defaultPort))
    private(set) var mode = CodeGate.Mode(rawValue: UserDefaults.standard.string(forKey: "hostCodeMode") ?? "") ?? .temporary
    private(set) var pin: DevicePin?
    private(set) var temporaryCode = ""
    private(set) var fixedConfigured = false
    private(set) var listening = false
    private(set) var connected = false
    private(set) var screenPermission = false
    private(set) var inputPermission = false
    private(set) var loginStatus = ""
    private(set) var loginEnabled = false
    private(set) var status = "远程协助已关闭"
    private(set) var error = ""
    private(set) var sharedFolder: URL?

    @ObservationIgnored private var listener: (any IncomingConnections)?
    @ObservationIgnored private var listenerID: UUID?
    @ObservationIgnored private var sessions: [UUID: HostSession] = [:]
    @ObservationIgnored private var current: UUID?
    @ObservationIgnored private var identity: DeviceIdentity?
    @ObservationIgnored private var fixed: FixedCode?
    @ObservationIgnored private var gate = CodeGate(mode: .temporary)
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var displaySleeping = false
    @ObservationIgnored private var explicitlyLocked = false
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var permissionTimer: Timer?
    @ObservationIgnored private lazy var hevc = VideoEncoder.offersHEVC

    var canControlDesktop: Bool { screenPermission && inputPermission }
    var canAcceptConnections: Bool { desktop == .available || sharedFolder != nil }
    var needsFixedCode: Bool { mode.usesFixed && !fixedConfigured }

    func launch() {
        gate.mode = mode
        temporaryCode = gate.temporaryCode
        refreshPermissions()
        refreshLogin()
        installPresenceObservers()
        if let bookmark = UserDefaults.standard.data(forKey: "sharedFilesFolder") {
            var stale = false
            sharedFolder = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                    relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        do {
            fixed = try FixedCode.load()
            fixedConfigured = fixed != nil
        } catch { self.error = error.localizedDescription }
    }

    func chooseSharedFolder() {
        guard !connected else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = sharedFolder
        panel.prompt = "共享"
        guard panel.runModal() == .OK, let url = panel.url, !connected else { return }
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark)
            UserDefaults.standard.set(bookmark, forKey: "sharedFilesFolder")
            sharedFolder = url
            error = ""
        } catch { self.error = error.localizedDescription }
    }

    func clearSharedFolder() {
        guard !connected else { return }
        UserDefaults.standard.removeObject(forKey: "sharedFilesFolder")
        sharedFolder = nil
    }

    func start() {
        guard listener == nil else { return }
        error = ""
        refreshPermissions()
        guard canControlDesktop || sharedFolder != nil else { return }
        guard let port = UInt16(portText), port >= 1024 else {
            error = "请输入 1024 至 65535 之间的 UDP 端口。"
            return
        }
        guard !needsFixedCode else {
            error = "请先在远程协助中设置固定验证码。"
            return
        }
        do {
            let identity = try self.identity ?? DeviceIdentity.load()
            self.identity = identity
            pin = identity.pin
            let id = UUID()
            listenerID = id
            listener = try QUICListener(port: port, identity: identity, accepted: { [weak self] link in
                DispatchQueue.main.async {
                    guard let self, self.listenerID == id else { link.stop(); return }
                    self.accept(link)
                }
            }, state: { [weak self] state in
                DispatchQueue.main.async {
                    guard let self, self.listenerID == id else { return }
                    self.changed(state, port: port)
                }
            })
            status = "正在启动 IP 远程协助…"
            listening = true
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.checkPresence() }
            }
        } catch {
            listenerID = nil
            self.error = error.localizedDescription
        }
    }

    func stop(error: Error? = nil) {
        listenerID = nil
        listener?.stop()
        listener = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
        let open = sessions.values.filter { !$0.isCloud }
        for session in open {
            if let error { session.terminate(error: error) }
            else { session.disconnect() }
        }
        listening = false
        if !connected { updateInactiveStatus() }
    }

    func disconnect() {
        if let current { sessions[current]?.disconnect() }
    }

    func setMode(_ requested: CodeGate.Mode) {
        error = ""
        guard !requested.usesFixed || fixed != nil else {
            error = "请先保存固定验证码。"
            return
        }
        if requested.usesTemporary && !mode.usesTemporary {
            gate.rotate()
            temporaryCode = gate.temporaryCode
        }
        gate.mode = requested
        mode = requested
        UserDefaults.standard.set(requested.rawValue, forKey: "hostCodeMode")
    }

    func saveFixed(_ value: String) {
        error = ""
        guard CodeGate.validFixedCode(value) else {
            error = IdentityError.invalidCode.localizedDescription
            return
        }
        do {
            fixed = try FixedCode.save(value)
            fixedConfigured = true
        } catch { self.error = error.localizedDescription }
    }

    func requestScreenPermission() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        refreshPermissions()
        if !screenPermission { openPrivacy("ScreenCapture") }
    }

    func requestInputPermission() {
        if !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
        refreshPermissions()
        if !inputPermission { openPrivacy("Accessibility") }
    }

    func refreshPermissions() {
        let screen = CGPreflightScreenCaptureAccess()
        let input = CGPreflightPostEventAccess()
        if screenPermission != screen { screenPermission = screen }
        if inputPermission != input { inputPermission = input }
        if !listening, !connected { updateInactiveStatus() }
    }

    private func updateInactiveStatus() {
        let next = (canControlDesktop || sharedFolder != nil) ? "IP 远程协助未就绪" : "等待 macOS 授权"
        if status != next { status = next }
    }

    func refreshLogin() {
        switch SMAppService.mainApp.status {
        case .enabled: loginEnabled = true; loginStatus = ""
        case .requiresApproval: loginEnabled = false; loginStatus = "请在系统设置中批准登录项。"
        case .notRegistered: loginEnabled = false; loginStatus = ""
        case .notFound: loginEnabled = false; loginStatus = "系统找不到此应用的登录项。"
        @unknown default: loginEnabled = false; loginStatus = "登录项不可用。"
        }
    }

    func setLogin(_ enabled: Bool) {
        error = ""
        do {
            if enabled {
                if SMAppService.mainApp.status == .notRegistered { try SMAppService.mainApp.register() }
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            self.error = error.localizedDescription
            if enabled { SMAppService.openSystemSettingsLoginItems() }
        }
        refreshLogin()
    }

    var desktop: Wire.Desktop {
        guard !suspended, !displaySleeping, !explicitlyLocked, screenPermission, inputPermission,
              let state = CGSessionCopyCurrentDictionary() as? [String: Any],
              state[kCGSessionOnConsoleKey as String] as? Bool == true,
              state[kCGSessionLoginDoneKey as String] as? Bool == true else { return .unavailable }
        return .available
    }

    func negotiate(_ hello: Wire.Hello) -> Wire.Codec? {
        if hevc && hello.codecs.contains(.hevc) { return .hevc }
        return hello.codecs.contains(.h264) ? .h264 : nil
    }

    func admit(_ code: String, from source: String, for id: UUID) -> Wire.Result {
        if let current, sessions[current]?.isCloud == true { return .busy }
        refreshPermissions()
        let fixed = fixed
        let result = gate.admit(code, source: source, nowSeconds: uptimeMicroseconds() / 1_000_000,
                                desktopAvailable: serviceAvailable(for: id),
                                matchesFixed: { fixed?.matches($0) == true })
        if result == .accepted {
            current = id
            connected = true
            temporaryCode = gate.temporaryCode
            status = sessions[id]?.isCloud == true ? "云平台远程会话已连接" : "远程会话已连接"
        }
        return result
    }

    func admitCloud(for id: UUID) -> Wire.Result {
        refreshPermissions()
        guard current == nil else { return .busy }
        guard serviceAvailable(for: id), sessions[id]?.isCloud == true else { return .unavailable }
        current = id
        connected = true
        status = "云平台远程会话已连接"
        return .accepted
    }

    private func serviceAvailable(for id: UUID) -> Bool {
        guard let session = sessions[id] else { return false }
        return session.requiresDesktop ? desktop == .available : sharedFolder != nil
    }

    func ended(_ id: UUID, error: Error? = nil) {
        sessions.removeValue(forKey: id)
        guard current == id else { return }
        current = nil
        connected = false
        gate.endSession()
        if let error { self.error = error.localizedDescription }
        if listening { updateListeningStatus() } else { updateInactiveStatus() }
    }

    func accept(_ link: any SessionConnection, cloud: CloudAdmission? = nil) {
        guard sessions.count < 8 else { link.stop(); return }
        let session = HostSession(link: link, host: self, cloud: cloud)
        sessions[session.id] = session
        session.start()
    }

    func stopCloud(unavailable: Bool = false, assistance: Bool? = nil) {
        for session in sessions.values.filter({ $0.isCloud && (assistance == nil || $0.isAssistance == assistance) }) {
            if unavailable { session.desktopUnavailable() } else { session.disconnect() }
        }
    }

    private func changed(_ state: IncomingConnectionState, port: UInt16) {
        switch state {
        case .ready:
            UserDefaults.standard.set(Int(port), forKey: "hostPort")
            updateListeningStatus()
        case .failed(let error):
            stop(error: error)
            self.error = "UDP \(port): \(error.localizedDescription)"
        case .waiting(let error):
            self.error = "UDP \(port): \(error.localizedDescription)"
        }
    }

    private func checkPresence() {
        refreshPermissions()
        if let current, sessions[current]?.requiresDesktop == true, desktop == .unavailable {
            sessions[current]?.desktopUnavailable()
        }
        if listening, !connected { updateListeningStatus() }
    }

    private func updateListeningStatus() {
        status = canAcceptConnections ? "等待连接 · UDP \(portText)" : "等待本机桌面可用"
    }

    private func installPresenceObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observe(NSWorkspace.sessionDidResignActiveNotification, center: workspace) { $0.suspended = true }
        observe(NSWorkspace.sessionDidBecomeActiveNotification, center: workspace) { $0.suspended = false }
        observe(NSWorkspace.willSleepNotification, center: workspace) { $0.suspended = true }
        observe(NSWorkspace.didWakeNotification, center: workspace) { $0.suspended = false }
        observe(NSWorkspace.screensDidSleepNotification, center: workspace) { $0.displaySleeping = true }
        observe(NSWorkspace.screensDidWakeNotification, center: workspace) { $0.displaySleeping = false }
        // Supplemental lock signal. The Quartz console and capture state also gate access.
        observe(Notification.Name("com.apple.screenIsLocked"), center: distributed) { $0.explicitlyLocked = true }
        observe(Notification.Name("com.apple.screenIsUnlocked"), center: distributed) { $0.explicitlyLocked = false }
    }

    private func observe(_ name: Notification.Name, center: NotificationCenter,
                         _ change: @escaping @MainActor (HostController) -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                change(self)
                self.checkPresence()
            }
        }
        observers.append((center, observer))
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
