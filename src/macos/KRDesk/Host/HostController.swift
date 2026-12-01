import AppKit
import KRDeskCore
import Network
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
    private(set) var status = "接入未开启"
    private(set) var error = ""

    @ObservationIgnored private var listener: QUICListener?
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

    func launch() {
        gate.mode = mode
        temporaryCode = gate.temporaryCode
        refreshPermissions()
        refreshLogin()
        installPresenceObservers()
        do {
            fixed = try FixedCode.load()
            fixedConfigured = fixed != nil
        } catch { self.error = error.localizedDescription }

        if UserDefaults.standard.bool(forKey: "hostEnabled") { start() }
    }

    func start() {
        guard listener == nil else { return }
        error = ""
        refreshPermissions()
        guard canControlDesktop else { return }
        guard let port = UInt16(portText), port >= 1024 else {
            error = "请输入 1024 至 65535 之间的 UDP 端口。"
            return
        }
        guard !mode.usesFixed || fixed != nil else {
            error = "请先在设置中保存固定验证码。"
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
            status = "正在开启接入…"
            listening = true
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.checkPresence() }
            }
        } catch {
            listenerID = nil
            self.error = error.localizedDescription
        }
    }

    func stop(persist: Bool = true) {
        listenerID = nil
        listener?.stop()
        listener = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
        let open = Array(sessions.values)
        for session in open { session.terminate() }
        listening = false
        updateInactiveStatus()
        if persist { UserDefaults.standard.set(false, forKey: "hostEnabled") }
    }

    func disconnect() {
        if let current { sessions[current]?.terminate() }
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
        if !listening { updateInactiveStatus() }
    }

    private func updateInactiveStatus() {
        let next = canControlDesktop ? "接入未开启" : "等待 macOS 授权"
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
        refreshPermissions()
        let fixed = fixed
        let result = gate.admit(code, source: source, nowSeconds: uptimeMicroseconds() / 1_000_000,
                                desktopAvailable: desktop == .available && listener != nil,
                                matchesFixed: { fixed?.matches($0) == true })
        if result == .accepted {
            current = id
            connected = true
            temporaryCode = gate.temporaryCode
            status = "远程会话已连接"
        }
        return result
    }

    func ended(_ id: UUID, error: Error? = nil) {
        sessions.removeValue(forKey: id)
        guard current == id else { return }
        current = nil
        connected = false
        gate.endSession()
        if let error { self.error = error.localizedDescription }
        if listening { updateListeningStatus() }
    }

    private func accept(_ link: QUICLink) {
        guard sessions.count < 8 else { link.stop(); return }
        let session = HostSession(link: link, host: self)
        sessions[session.id] = session
        session.start()
    }

    private func changed(_ state: NWListener.State, port: UInt16) {
        switch state {
        case .ready:
            UserDefaults.standard.set(true, forKey: "hostEnabled")
            UserDefaults.standard.set(Int(port), forKey: "hostPort")
            updateListeningStatus()
        case .failed(let error):
            self.error = "UDP \(port): \(error.localizedDescription)"
            stop(persist: false)
        case .waiting(let error):
            self.error = "UDP \(port): \(error.localizedDescription)"
        default: break
        }
    }

    private func checkPresence() {
        refreshPermissions()
        if let current, desktop == .unavailable {
            sessions[current]?.desktopUnavailable()
        }
        if listening, !connected { updateListeningStatus() }
    }

    private func updateListeningStatus() {
        status = desktop == .available ? "等待连接 · UDP \(portText)" : "等待本机桌面可用"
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

@MainActor
private final class HostSession {
    let id = UUID()
    private let link: QUICLink
    private weak var host: HostController?
    private var stage = Stage.hello
    private var capture: DesktopCapture?
    private var injector: InputInjector?
    private var codec = Wire.Codec.h264
    private var settings = Wire.Settings.initial
    private var fec = false
    private var updating = false

    private enum Stage { case hello, code, active, closed }

    init(link: QUICLink, host: HostController) {
        self.link = link
        self.host = host
    }

    func start() {
        let controlCapacity = DispatchSemaphore(value: 24)
        link.control = { [weak self, weak link] message in
            guard controlCapacity.wait(timeout: .now()) == .success else { link?.stop(); return }
            let address = link?.peerAddress ?? "unknown"
            DispatchQueue.main.async {
                defer { controlCapacity.signal() }
                self?.receive(message, address: address)
            }
        }
        var lastMovement: UInt64 = 0
        link.datagram = { [weak self] bytes, now in
            guard now - lastMovement >= 3_000, let pointer = try? Wire.Pointer(datagram: bytes) else { return }
            lastMovement = now
            DispatchQueue.main.async {
                guard let self, self.stage == .active, self.host?.desktop == .available else { return }
                self.injector?.move(pointer)
            }
        }
        link.closed = { [weak self] error in
            DispatchQueue.main.async { self?.terminate(error: error) }
        }
        link.start()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.stage == .hello || self.stage == .code else { return }
            self.terminate()
        }
    }

    func desktopUnavailable() {
        link.send(.status, Wire.Status(.unavailable))
        terminate(delay: 0.25)
    }

    func terminate(error: Error? = nil, delay: Double = 0) {
        guard stage != .closed else { return }
        stage = .closed
        injector?.releaseAll()
        injector = nil
        capture?.stop()
        capture = nil
        link.stop(after: delay)
        host?.ended(id, error: error)
    }

    private func receive(_ message: Wire.Control, address: String) {
        guard let host, stage != .closed else { return }
        do {
            switch (stage, message.type) {
            case (.hello, .hello):
                let hello = try message.decode(Wire.Hello.self)
                guard hello.settings.supportedByMac, let codec = host.negotiate(hello) else {
                    link.send(.authResult, Wire.Reply(hello.settings.supportedByMac ? .unsupported : .invalidSettings))
                    terminate(delay: 0.25)
                    return
                }
                self.codec = codec
                settings = hello.settings
                fec = hello.features.contains("xor8")
                stage = .code
                link.send(.welcome, Wire.Welcome(codec: codec, desktop: host.desktop, features: fec ? ["xor8"] : []))
            case (.code, .authenticate):
                let auth = try message.decode(Wire.Authentication.self)
                let result = host.admit(auth.code, from: address, for: id)
                link.send(.authResult, Wire.Reply(result, settings: result == .accepted ? settings : nil))
                guard result == .accepted else { terminate(delay: 0.25); return }
                stage = .active
                startCapture()
            case (.active, .settings):
                update(try message.decode(Wire.Settings.self))
            case (.active, .keyframeRequest):
                _ = try message.decode(Wire.Empty.self)
                capture?.requestKeyframe()
            case (.active, .keyframeAck):
                capture?.acknowledge(try message.decode(Wire.FrameRef.self))
            case (.active, .input):
                guard message.body.count <= 1024 else { throw Wire.Error.badLength }
                if host.desktop == .available { injector?.receive(try message.decode(Wire.Input.self)) }
            case (.active, .ping):
                link.send(.pong, try message.decode(Wire.Clock.self))
            case (_, .close):
                terminate()
            default:
                throw Wire.Error.badMessage
            }
        } catch { terminate(error: stage == .active ? error : nil) }
    }

    private func startCapture() {
        let codec = codec
        let settings = settings
        let link = link
        let fec = fec
        Task { [weak self] in
            do {
                let capture = try await DesktopCapture.start(link: link, codec: codec, settings: settings, fec: fec) {
                    [weak self] error in
                    DispatchQueue.main.async {
                        self?.link.send(.status, Wire.Status(.unavailable))
                        self?.terminate(error: error, delay: 0.25)
                    }
                }
                guard let self, self.stage == .active, self.host?.desktop == .available else { capture.stop(); return }
                self.capture = capture
                self.injector = InputInjector(display: capture.displayID)
            } catch {
                self?.link.send(.status, Wire.Status(.unavailable))
                self?.terminate(error: error, delay: 0.25)
            }
        }
    }

    private func update(_ requested: Wire.Settings) {
        guard requested.supportedByMac else { link.send(.settingsResult, Wire.Reply(.invalidSettings, settings: settings)); return }
        guard !updating, let capture else { link.send(.settingsResult, Wire.Reply(.busy, settings: settings)); return }
        if requested == settings { link.send(.settingsResult, Wire.Reply(.accepted, settings: settings)); return }
        updating = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.updating = false }
            do {
                try await capture.update(requested, codec: self.codec)
                guard self.stage == .active else { return }
                self.settings = requested
                self.link.send(.settingsResult, Wire.Reply(.accepted, settings: requested))
            } catch {
                self.link.send(.settingsResult, Wire.Reply(.invalidSettings, settings: self.settings))
            }
        }
    }
}
