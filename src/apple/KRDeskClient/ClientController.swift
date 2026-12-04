import AVFoundation
import KRDeskCore
import Network
import Observation
import VideoToolbox

struct Target: Codable, Equatable {
    let host: String
    let port: UInt16
    var key: String { host.lowercased() + "|" + String(port) }
    var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    init?(_ address: String, port: String) {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty, host.utf8.count <= 253, !host.contains("/"),
              !host.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              let port = UInt16(port), port > 0 else { return nil }
        self.host = host
        self.port = port
    }

    init?(endpoint: String) {
        let value = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultPort = String(Wire.defaultPort)
        if value.hasPrefix("[") {
            guard let end = value.firstIndex(of: "]") else { return nil }
            let host = String(value[value.index(after: value.startIndex)..<end])
            let suffix = value[value.index(after: end)...]
            guard IPv6Address(host) != nil, suffix.isEmpty || suffix.hasPrefix(":") else { return nil }
            self.init(host, port: suffix.isEmpty ? defaultPort : String(suffix.dropFirst()))
        } else if let colon = value.lastIndex(of: ":"), IPv6Address(value) == nil {
            self.init(String(value[..<colon]), port: String(value[value.index(after: colon)...]))
        } else {
            self.init(value, port: defaultPort)
        }
        guard !host.contains("["), !host.contains("]"), !host.contains("@"),
              !host.contains("?"), !host.contains("#"), !host.contains("\\"),
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !host.contains(":") || IPv6Address(host) != nil else { return nil }
    }
}

struct RecentDevice: Codable, Identifiable {
    let target: Target
    let connectedAt: Date
    var id: String { target.key }
}

enum ClientError: LocalizedError {
    case result(Wire.Result), unexpectedMessage, serviceUnavailable, audio(Error)
    var errorDescription: String? {
        switch self {
        case .result(.invalidCode): "访问验证码不正确。"
        case .result(.throttled): "尝试次数过多，请一分钟后重试。"
        case .result(.busy): "远程设备已有连接，或正在调整画质。"
        case .result(.unavailable): "远程桌面暂不可用。"
        case .result(.unsupported): "两台设备没有共同支持的视频编码格式。"
        case .result(.invalidSettings): "远程设备无法应用此画质设置。"
        case .result, .unexpectedMessage: "远程设备发送了意外的协议消息。"
        case .serviceUnavailable: "远程端未提供此服务。文件传输需要对方选择共享文件夹。"
        case .audio(let error): "音频输出不可用（\(error.localizedDescription)）"
        }
    }
}

@MainActor
@Observable
final class ClientController {
    var host = UserDefaults.standard.string(forKey: "lastViewerHost") ?? ""
    var port = UserDefaults.standard.string(forKey: "lastViewerPort") ?? String(Wire.defaultPort)
    var code = ""
    var address = ""
    var tier = Bitrate.eight
    var customMbps = "12"
    var fps: UInt16 = 60
    private(set) var active: Wire.Settings?
    private(set) var fileTransfer: FileTransferClient?
    private(set) var primaryService = KRService_Service.desktop
    private(set) var configuration: Wire.VideoConfig?
    private(set) var supportsTextInput = false
    private(set) var connecting = false
    private(set) var changing = false
    private(set) var stats = ""
    private(set) var status = "可以连接"
    private(set) var error = ""
    private(set) var viewerTermination: ViewerTermination? {
        didSet {
            if viewerTermination != oldValue { viewerTerminationDidChange?() }
        }
    }
    @ObservationIgnored var viewerTerminationDidChange: (() -> Void)?
    private(set) var deviceConfirmation: DeviceConfirmation?
    private(set) var accessCodePrompt: AccessCodePrompt?
    private(set) var recentDevices: [RecentDevice] = ClientController.loadRecentDevices()
    var muted = false { didSet { session?.setMuted(muted) } }

    struct DeviceConfirmation {
        let address: String
        let pin: DevicePin
    }

    struct ViewerTermination: Equatable {
        let id = UUID()
        let error: String?
    }

    struct AccessCodePrompt {
        let address: String
        var isDeviceID = false
        var error: String?
        var submitting = false
    }

    private struct PendingConnection {
        let target: Target
        let code: String?
        let settings: Wire.Settings
        var service = KRService_Service.desktop
    }

    private struct DirectConnection {
        let target: Target
        let settings: Wire.Settings
        let pin: DevicePin
        let service: KRService_Service
        var credentialKey: String { Self.credentialKey(for: target, pin: pin) }

        static func credentialKey(for target: Target, pin: DevicePin) -> String {
            "viewer-code-v1:\(target.key):\(pin.storageValue)"
        }
    }

    private struct CloudAssistance {
        let deviceID: String
        let credentialKey: String
        let settings: Wire.Settings
        let service: KRService_Service
        let connect: @MainActor () async throws -> (any SessionConnection, Wire.Authentication)
    }

    private enum CodeSource { case supplied, entered, saved }

    enum Bitrate: String, CaseIterable {
        case two = "2 Mbps", eight = "8 Mbps", twenty = "20 Mbps", custom = "自定义"
        var bps: UInt32? {
            switch self {
            case .two: 2_000_000
            case .eight: 8_000_000
            case .twenty: 20_000_000
            case .custom: nil
            }
        }
    }

    @ObservationIgnored private var session: ViewerSession?
    private var cloudSession = false
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var fingerprintProbe: (any DeviceIdentityProbe)?
    private let connectionProvider: any ViewerConnectionProvider
    private var pendingConnection: PendingConnection?
    private var codeConnection: DirectConnection?
    @ObservationIgnored private var assistance: CloudAssistance?
    @ObservationIgnored private var assistanceTask: Task<Void, Never>?
    @ObservationIgnored private var codeToRemember: String?
    let layer = AVSampleBufferDisplayLayer()

    var target: Target? { Target(host, port: port) }
    var remembered: Bool { target.map(isTrusted) == true }
    var canInput: Bool { active != nil && configuration != nil }
    var canShowViewer: Bool { pendingConnection == nil && (connecting || active != nil || fileTransfer != nil) }

    init(connectionProvider: any ViewerConnectionProvider = DirectQUICConnections()) {
        self.connectionProvider = connectionProvider
        address = target?.address ?? host
        layer.videoGravity = .resizeAspect
    }

    func prepareConnection(to target: Target) -> Bool {
        guard !connecting, session == nil else { return false }
        host = target.host
        port = String(target.port)
        address = target.address
        code = ""
        error = ""
        return true
    }

    func connect() -> Bool {
        guard !connecting, session == nil else { return false }
        error = ""
        guard let target else { error = "请输入有效的远程地址和 UDP 端口。"; return false }
        guard let settings = requested() else { return false }
        guard (1...64).contains(code.utf8.count) else { error = "请输入对方提供的有效验证码。"; return false }
        let request = PendingConnection(target: target, code: code, settings: settings)
        code = ""
        return prepareDirectConnection(request)
    }

    func connectDirect(service: KRService_Service = .desktop) -> Bool {
        guard !connecting, session == nil else { return false }
        error = ""
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = Target(endpoint: value) else {
            error = "请输入有效的远程地址，例如 127.0.0.1:11111。"
            return false
        }
        guard let settings = settings(for: service) else { return false }
        address = target.address
        return prepareDirectConnection(PendingConnection(target: target, code: nil, settings: settings, service: service))
    }

    private func prepareDirectConnection(_ request: PendingConnection) -> Bool {
        let target = request.target
        if let pin = storedPin(for: target) { return startSession(request, pin: pin) }
        do {
            let probe = try connectionProvider.probe(host: target.host, port: target.port)
            let id = UUID()
            epoch = id
            pendingConnection = request
            fingerprintProbe = probe
            connecting = true
            status = "正在读取设备指纹…"
            probe.start { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    self.fingerprintProbe = nil
                    switch result {
                    case .success(let pin):
                        self.status = "等待确认设备…"
                        self.deviceConfirmation = DeviceConfirmation(address: target.address, pin: pin)
                    case .failure(let error):
                        self.reset()
                        self.error = error.localizedDescription
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
        return false
    }

    func confirmDevice() -> Bool {
        guard let deviceConfirmation, let pendingConnection else { return false }
        self.deviceConfirmation = nil
        self.pendingConnection = nil
        return startSession(pendingConnection, pin: deviceConfirmation.pin)
    }

    func cancelDeviceConfirmation() {
        if deviceConfirmation != nil { disconnect() }
    }

    private func startSession(_ request: PendingConnection, pin: DevicePin) -> Bool {
        let direct = DirectConnection(target: request.target, settings: request.settings, pin: pin, service: request.service)
        if let code = request.code { return startDirectSession(direct, code: code, source: .supplied) }
        if let code = Self.savedCode(for: direct.credentialKey) {
            return startDirectSession(direct, code: code, source: .saved)
        }
        requestAccessCode(for: direct)
        return true
    }

    func submitAccessCode(_ code: String, remember: Bool) {
        guard accessCodePrompt?.submitting == false, (1...64).contains(code.utf8.count) else { return }
        accessCodePrompt?.submitting = true
        accessCodePrompt?.error = nil
        codeToRemember = remember ? code : nil
        if let assistance {
            startAssistance(assistance, code: code, source: .entered)
        } else if let direct = codeConnection {
            _ = startDirectSession(direct, code: code, source: .entered)
        }
    }

    func cancelAccessCodePrompt() {
        if accessCodePrompt != nil { disconnect() }
    }

    private func requestAccessCode(for direct: DirectConnection, error: String? = nil) {
        viewerTermination = nil
        primaryService = direct.service
        codeConnection = direct
        accessCodePrompt = AccessCodePrompt(address: direct.target.address, error: error)
        connecting = true
        status = "等待输入访问验证码…"
    }

    private func startDirectSession(_ direct: DirectConnection, code: String, source: CodeSource) -> Bool {
        let target = direct.target
        do {
            let link = try connectionProvider.connect(host: target.host, port: target.port, pin: direct.pin)
            installSession(link, authentication: Wire.Authentication(code: code), settings: direct.settings,
                           service: direct.service, direct: direct, codeSource: source)
            return true
        } catch {
            finishConnection(error: error)
            return false
        }
    }

    func connectCloud(_ link: any SessionConnection, authentication: Wire.Authentication, service: KRService_Service = .desktop) -> Bool {
        guard !connecting, session == nil, let settings = settings(for: service) else { link.stop(); return false }
        error = ""
        cloudSession = true
        installSession(link, authentication: authentication, settings: settings, service: service)
        return true
    }

    func connectAssistance(deviceID: String, endpoint: URL, service: KRService_Service = .desktop,
                           connect: @escaping @MainActor () async throws -> (any SessionConnection, Wire.Authentication)) -> Bool {
        guard !connecting, session == nil, let settings = settings(for: service) else { return false }
        error = ""
        let request = CloudAssistance(deviceID: deviceID, credentialKey: "viewer-assistance-v1:\(endpoint.absoluteString):\(deviceID)",
                                      settings: settings, service: service, connect: connect)
        viewerTermination = nil
        cloudSession = true
        primaryService = service
        connecting = true
        if let code = Self.savedCode(for: request.credentialKey) {
            startAssistance(request, code: code, source: .saved)
        } else {
            promptForAssistance(request)
        }
        return true
    }

    private func promptForAssistance(_ request: CloudAssistance, error: String? = nil) {
        assistance = request
        cloudSession = true
        primaryService = request.service
        connecting = true
        accessCodePrompt = AccessCodePrompt(address: request.deviceID, isDeviceID: true, error: error)
        status = "等待输入访问验证码…"
    }

    private func startAssistance(_ request: CloudAssistance, code: String, source: CodeSource) {
        let id = UUID()
        epoch = id
        status = "正在建立 P2P 连接…"
        assistanceTask = Task {
            do {
                let (link, invitationAuth) = try await request.connect()
                guard epoch == id, !Task.isCancelled else { link.stop(); return }
                assistanceTask = nil
                var authentication = invitationAuth
                authentication.code = code
                installSession(link, authentication: authentication, settings: request.settings,
                               service: request.service, assistance: request, codeSource: source)
            } catch {
                guard epoch == id, !Task.isCancelled else { return }
                finishConnection(error: error)
            }
        }
    }

    func disconnectCloud() {
        if cloudSession { disconnect() }
    }

    private func installSession(_ link: any SessionConnection, authentication: Wire.Authentication,
                                settings: Wire.Settings, service: KRService_Service = .desktop,
                                direct: DirectConnection? = nil, assistance: CloudAssistance? = nil,
                                codeSource: CodeSource = .supplied) {
        let id = UUID()
        let credentialKey = direct?.credentialKey ?? assistance?.credentialKey
        viewerTermination = nil
        epoch = id
        primaryService = service
        let viewer = ViewerSession(link: link, authentication: authentication, settings: settings, service: service)
        session = viewer
        connecting = true
        status = "正在验证设备…"
        viewer.start(verified: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                if let direct { self.remember(direct.pin, for: direct.target) }
            }
        }, accepted: { [weak self] actual, textInput, services in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                self.active = actual
                self.fileTransfer = services.contains(.files) ? FileTransferClient(connection: link) : nil
                self.supportsTextInput = textInput
                if let direct { self.recordConnection(to: direct.target) }
                if let credentialKey, let code = self.codeToRemember {
                    do { try Self.saveCode(code, for: credentialKey) }
                    catch { self.error = "无法记住访问验证码（\(error.localizedDescription)）。" }
                }
                self.codeToRemember = nil
                self.codeConnection = nil
                self.assistance = nil
                self.accessCodePrompt = nil
                self.connecting = false
                self.status = service == .desktop ? "正在等待画面…" : "文件传输已连接"
            }
        }, configured: { [weak self] config in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                self.layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
                self.configuration = config
                self.status = "\(config.width) × \(config.height) · \(config.codec == .h264 ? "H.264" : "HEVC")"
            }
        }, render: { [weak self] pixel in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                presentVideo(pixel.buffer, in: self.layer)
            }
        }, settings: { [weak self] result, actual in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                self.changing = false
                self.active = actual
                if result != .accepted { self.error = ClientError.result(result).localizedDescription }
            }
        }, statistics: { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                self.stats = text
            }
        }, problem: { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                self.error = error.localizedDescription
            }
        }, closed: { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.epoch == id else { return }
                if let credentialKey, codeSource != .supplied, self.active == nil,
                   case .result(.invalidCode)? = error as? ClientError {
                    if codeSource == .saved { try? Self.removeCode(for: credentialKey) }
                    self.reset(keepingCodePrompt: true)
                    if let direct { self.requestAccessCode(for: direct, error: error?.localizedDescription) }
                    if let assistance { self.promptForAssistance(assistance, error: error?.localizedDescription) }
                    return
                }
                self.finishConnection(error: error)
            }
        })
        viewer.setMuted(muted)
    }

    func apply() {
        guard let session, active != nil, !changing, let requested = requested() else { return }
        changing = true
        error = ""
        session.changeSettings(requested)
    }

    func disconnect() {
        session?.stop()
        finishConnection()
    }

    func viewerWindowClosed() {
        if canShowViewer { disconnect() }
        viewerTermination = nil
    }

    private func finishConnection(error: Error? = nil) {
        let wasShowingViewer = canShowViewer
        let message = error?.localizedDescription
        reset()
        if let message { self.error = message }
        if wasShowingViewer { viewerTermination = ViewerTermination(error: message) }
    }

    func input(_ input: Wire.Input) { if canInput { session?.input(input) } }
    func pointer(_ pointer: Wire.Pointer) { if canInput { session?.pointer(pointer) } }

    func commitText(_ text: String) {
        guard canInput, supportsTextInput else { return }
        var chunk = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            let length = scalar.utf8.count
            if bytes + length > 900 {
                input(.init(.text, text: String(chunk)))
                chunk.removeAll(keepingCapacity: true)
                bytes = 0
            }
            chunk.append(scalar)
            bytes += length
        }
        if !chunk.isEmpty { input(.init(.text, text: String(chunk))) }
    }

    func forgetPairing() {
        guard let target else { return }
        forgetPairing(for: target)
    }

    func isTrusted(_ target: Target) -> Bool { storedPin(for: target) != nil }

    func forgetPairing(for target: Target) {
        if let pin = storedPin(for: target) {
            do { try Self.removeCode(for: DirectConnection.credentialKey(for: target, pin: pin)) }
            catch {
                self.error = "无法删除已记住的访问验证码（\(error.localizedDescription)）。"
                return
            }
        }
        savedPins.removeValue(forKey: target.key)
        error = ""
    }

    private static func savedCode(for key: String) -> String? {
        #if os(macOS)
        guard let data = try? SecretStore.read(key), let code = String(data: data, encoding: .utf8),
              (1...64).contains(data.count) else { return nil }
        return code
        #else
        return nil
        #endif
    }

    private static func saveCode(_ code: String, for key: String) throws {
        #if os(macOS)
        try SecretStore.write(Data(code.utf8), account: key)
        #endif
    }

    private static func removeCode(for key: String) throws {
        #if os(macOS)
        try SecretStore.remove(key)
        #endif
    }

    private var savedPins = UserDefaults.standard.dictionary(forKey: "viewerPins") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(savedPins, forKey: "viewerPins") }
    }

    private func storedPin(for target: Target) -> DevicePin? {
        savedPins[target.key].flatMap(DevicePin.init(storageValue:))
    }

    private func remember(_ pin: DevicePin, for target: Target) {
        if savedPins[target.key] != pin.storageValue { savedPins[target.key] = pin.storageValue }
        UserDefaults.standard.set(target.host, forKey: "lastViewerHost")
        UserDefaults.standard.set(String(target.port), forKey: "lastViewerPort")
    }

    private static let recentDevicesKey = "recentViewerDevices"
    private static let recentDevicesLimit = 30

    private static func loadRecentDevices() -> [RecentDevice] {
        guard let data = UserDefaults.standard.data(forKey: recentDevicesKey),
              let devices = try? PropertyListDecoder().decode([RecentDevice].self, from: data) else { return [] }
        return devices
    }

    private func recordConnection(to target: Target) {
        recentDevices.removeAll { $0.target.key == target.key }
        recentDevices.insert(RecentDevice(target: target, connectedAt: .now), at: 0)
        if recentDevices.count > Self.recentDevicesLimit {
            recentDevices.removeLast(recentDevices.count - Self.recentDevicesLimit)
        }
        if let data = try? PropertyListEncoder().encode(recentDevices) {
            UserDefaults.standard.set(data, forKey: Self.recentDevicesKey)
        }
    }

    private func requested() -> Wire.Settings? {
        var bitrate = tier.bps
        if bitrate == nil, let number = Double(customMbps), number.isFinite, (0.5...50).contains(number) {
            bitrate = UInt32((number * 1_000_000).rounded())
        }
        guard let bitrate else { error = "请输入 0.5 至 50 Mbps 之间的码率。"; return nil }
        return Wire.Settings(bitrate: bitrate, fps: fps)
    }

    private func settings(for service: KRService_Service) -> Wire.Settings? {
        service == .desktop ? requested() : .initial
    }

    private func reset(keepingCodePrompt: Bool = false) {
        epoch = UUID()
        fingerprintProbe?.cancel()
        fingerprintProbe = nil
        pendingConnection = nil
        deviceConfirmation = nil
        codeConnection = nil
        assistance = nil
        assistanceTask?.cancel()
        assistanceTask = nil
        if !keepingCodePrompt { accessCodePrompt = nil }
        codeToRemember = nil
        session = nil
        cloudSession = false
        active = nil
        fileTransfer = nil
        primaryService = .desktop
        supportsTextInput = false
        configuration = nil
        connecting = false
        changing = false
        status = "连接已断开"
        stats = ""
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}
