import AVFoundation
import KRDeskCore
import Observation
import VideoToolbox

struct Target: Equatable {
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
}

enum ClientError: LocalizedError {
    case result(Wire.Result), unexpectedMessage, audio(Error)
    var errorDescription: String? {
        switch self {
        case .result(.invalidCode): "访问验证码不正确。"
        case .result(.throttled): "尝试次数过多，请一分钟后重试。"
        case .result(.busy): "远程设备已有连接，或正在调整画质。"
        case .result(.unavailable): "远程桌面暂不可用。"
        case .result(.unsupported): "两台设备没有共同支持的视频编码格式。"
        case .result(.invalidSettings): "远程设备无法应用此画质设置。"
        case .result(.accepted), .unexpectedMessage: "远程设备发送了意外的协议消息。"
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
    var tier = Bitrate.eight
    var customMbps = "12"
    var fps: UInt16 = 60
    private(set) var active: Wire.Settings?
    private(set) var configuration: Wire.VideoConfig?
    private(set) var connecting = false
    private(set) var changing = false
    private(set) var stats = ""
    private(set) var status = "可以连接"
    private(set) var error = ""
    private(set) var deviceConfirmation: DeviceConfirmation?
    var muted = false { didSet { session?.setMuted(muted) } }

    struct DeviceConfirmation {
        let address: String
        let pin: DevicePin
    }

    private struct PendingConnection {
        let target: Target
        let code: String
        let settings: Wire.Settings
    }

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
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var fingerprintProbe: DeviceFingerprintProbe?
    private var pendingConnection: PendingConnection?
    let layer = AVSampleBufferDisplayLayer()

    var target: Target? { Target(host, port: port) }
    var remembered: Bool { target.flatMap { storedPin(for: $0) } != nil }
    var canInput: Bool { active != nil && configuration != nil }
    var canShowViewer: Bool { pendingConnection == nil && (connecting || active != nil) }

    init() { layer.videoGravity = .resizeAspect }

    func connect() -> Bool {
        guard !connecting, session == nil else { return false }
        error = ""
        guard let target else { error = "请输入有效的远程地址和 UDP 端口。"; return false }
        guard let settings = requested() else { return false }
        guard (1...64).contains(code.utf8.count) else { error = "请输入对方提供的有效验证码。"; return false }
        let request = PendingConnection(target: target, code: code, settings: settings)
        code = ""
        if let pin = storedPin(for: target) { return startSession(request, pin: pin) }
        do {
            let probe = try DeviceFingerprintProbe(host: target.host, port: target.port)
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
        let target = request.target
        do {
            let link = try QUICLink(host: target.host, port: target.port, pin: pin)
            let id = UUID()
            epoch = id
            let viewer = ViewerSession(link: link, code: request.code, settings: request.settings)
            session = viewer
            connecting = true
            status = "正在验证设备…"
            viewer.start(verified: { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    self.remember(pin, for: target)
                }
            }, accepted: { [weak self] actual in
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    self.active = actual
                    self.connecting = false
                    self.status = "正在等待画面…"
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
            }, settings: { [weak self] reply in
                DispatchQueue.main.async {
                    guard let self, self.epoch == id else { return }
                    self.changing = false
                    if let actual = reply.settings { self.active = actual }
                    if reply.result != .accepted { self.error = ClientError.result(reply.result).localizedDescription }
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
                    self.reset()
                    if let error { self.error = error.localizedDescription }
                }
            })
            viewer.setMuted(muted)
            return true
        } catch {
            reset()
            self.error = error.localizedDescription
            return false
        }
    }

    func apply() {
        guard let session, active != nil, !changing, let requested = requested() else { return }
        changing = true
        error = ""
        session.changeSettings(requested)
    }

    func disconnect() {
        session?.stop()
        reset()
    }

    func input(_ input: Wire.Input) { if canInput { session?.input(input) } }
    func pointer(_ pointer: Wire.Pointer) { if canInput { session?.pointer(pointer) } }

    func forgetPairing() {
        guard let target else { return }
        savedPins.removeValue(forKey: target.key)
        error = ""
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

    private func requested() -> Wire.Settings? {
        var bitrate = tier.bps
        if bitrate == nil, let number = Double(customMbps), number.isFinite, (0.5...50).contains(number) {
            bitrate = UInt32((number * 1_000_000).rounded())
        }
        guard let bitrate else { error = "请输入 0.5 至 50 Mbps 之间的码率。"; return nil }
        return Wire.Settings(bitrate: bitrate, fps: fps)
    }

    private func reset() {
        epoch = UUID()
        fingerprintProbe?.cancel()
        fingerprintProbe = nil
        pendingConnection = nil
        deviceConfirmation = nil
        session = nil
        active = nil
        configuration = nil
        connecting = false
        changing = false
        status = "连接已断开"
        stats = ""
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}

private final class ViewerSession: @unchecked Sendable {
    private let link: QUICLink
    private var code: String?
    private let settings: Wire.Settings
    private let codecs: [Wire.Codec]
    private var stage = Stage.welcome
    private var codec: Wire.Codec?
    private var fec = false
    private var muted = false
    private var player: AudioPlayback?
    private var audioFailed = false
    private var sentPings: [UInt32: UInt64] = [:]
    private var pingSequence: UInt32 = 0
    private var rtt: Double?
    private var timer: DispatchSourceTimer?
    private let clock = PlaybackClock()
    private var config: Wire.VideoConfig?
    private var decoder: VideoDecoder?
    private var reassembly = Wire.Reassembler()
    private var readyFrames: [UInt32: (Wire.VideoFrame, UInt64)] = [:]
    private var pendingRecovery: Wire.VideoFrame?
    private var expected: UInt32?
    private var latestSubmitted: UInt32?
    private var awaitingRecovery = false
    private var recoverySequence: UInt32?
    private var lastPresented: UInt32?
    private var keyframeRequest: UInt64 = 0
    private var shown = 0
    private var receivedBytes = 0
    private var statsUpdated = uptimeMicroseconds()
    private var lastPing: UInt64 = 0
    private var displayBacklog = 0
    private var render: ((DecodedVideoImage) -> Void)?
    private var problem: ((Error) -> Void)?

    private enum Stage { case welcome, authorization, active, closed }

    init(link: QUICLink, code: String, settings: Wire.Settings) {
        self.link = link
        self.code = code
        self.settings = settings
        codecs = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? [.h264, .hevc] : [.h264]
    }

    func start(verified: @escaping () -> Void, accepted: @escaping (Wire.Settings) -> Void,
               configured: @escaping (Wire.VideoConfig) -> Void,
               render: @escaping (DecodedVideoImage) -> Void, settings: @escaping (Wire.Reply) -> Void,
               statistics: @escaping (String) -> Void, problem: @escaping (Error) -> Void,
               closed: @escaping (Error?) -> Void) {
        self.render = render
        self.problem = problem
        link.ready = { [weak self] in
            guard let self else { return }
            verified()
            self.link.send(.hello, Wire.Hello(codecs: self.codecs, settings: self.settings, features: ["xor8"]))
        }
        link.control = { [weak self] message in
            guard let self, self.stage != .closed else { return }
            do {
                switch (self.stage, message.type) {
                case (.welcome, .welcome):
                    let welcome = try message.decode(Wire.Welcome.self)
                    guard let code = self.code, self.codecs.contains(welcome.codec) else { throw ClientError.unexpectedMessage }
                    self.codec = welcome.codec
                    self.fec = welcome.features.contains("xor8")
                    self.stage = .authorization
                    self.code = nil
                    self.link.send(.authenticate, Wire.Authentication(code: code))
                case (.authorization, .authResult), (.welcome, .authResult):
                    let reply = try message.decode(Wire.Reply.self)
                    guard reply.result == .accepted else { throw ClientError.result(reply.result) }
                    guard self.stage == .authorization, let applied = reply.settings else { throw ClientError.unexpectedMessage }
                    self.stage = .active
                    accepted(applied)
                    self.installTimer(statistics: statistics)
                case (.active, .videoConfig):
                    let config = try message.decode(Wire.VideoConfig.self)
                    try self.configure(config)
                    configured(config)
                    if let frame = self.pendingRecovery, frame.ref.generation == config.generation {
                        self.pendingRecovery = nil
                        self.receiveRecovery(frame)
                    }
                case (.active, .settingsResult): settings(try message.decode(Wire.Reply.self))
                case (.active, .status):
                    if try message.decode(Wire.Status.self).desktop == .unavailable { throw ClientError.result(.unavailable) }
                case (.active, .pong):
                    let pong = try message.decode(Wire.Clock.self)
                    if let sent = self.sentPings.removeValue(forKey: pong.sequence) {
                        self.rtt = Double(uptimeMicroseconds() - sent) / 1_000
                    }
                case (_, .close):
                    self.link.stop()
                default: throw ClientError.unexpectedMessage
                }
            } catch {
                self.cleanUp()
                self.link.stop()
                closed(error)
            }
        }
        link.datagram = { [weak self] bytes, arrival in self?.receiveDatagram(bytes, arrival: arrival) }
        link.recovery = { [weak self] frame in self?.receiveRecovery(frame) }
        link.closed = { [weak self] error in
            guard let self, self.stage != .closed else { return }
            self.cleanUp()
            closed(error)
        }
        link.start()
    }

    func changeSettings(_ settings: Wire.Settings) { link.send(.settings, settings) }
    func input(_ input: Wire.Input) { link.send(.input, input) }
    func pointer(_ pointer: Wire.Pointer) { link.sendPointer(pointer) }
    func stop() {
        link.send(.close, Wire.Empty())
        link.stop(after: 0.2)
        link.queue.async { [self] in cleanUp() }
    }
    func setMuted(_ muted: Bool) {
        link.queue.async { [weak self] in
            self?.muted = muted
            self?.player?.setMuted(muted)
        }
    }

    private func configure(_ config: Wire.VideoConfig) throws {
        guard codec == config.codec, config.generation > self.config?.generation ?? 0 else {
            throw ClientError.unexpectedMessage
        }
        decoder = try VideoDecoder(config: config, queue: link.queue)
        self.config = config
        reassembly.reset(generation: config.generation)
        readyFrames.removeAll()
        expected = nil
        latestSubmitted = nil
        lastPresented = nil
        awaitingRecovery = false
        recoverySequence = nil
    }

    private func receiveDatagram(_ bytes: Data, arrival: UInt64) {
        guard stage == .active else { return }
        if bytes.first == 3 {
            guard let packet = try? Wire.AudioPacket(datagram: bytes) else { return }
            if player == nil, !audioFailed {
                do {
                    player = try AudioPlayback(queue: link.queue, clock: clock)
                    player?.setMuted(muted)
                } catch {
                    audioFailed = true
                    problem?(ClientError.audio(error))
                }
            }
            player?.receive(packet, now: arrival)
        } else {
            guard let fragment = try? Wire.Fragment(datagram: bytes), fragment.ref.generation == config?.generation,
                  !fragment.parity || fec else { return }
            if let latestSubmitted, Int32(bitPattern: fragment.ref.sequence &- latestSubmitted) <= 0 { return }
            receivedBytes += bytes.count
            if let frame = try? reassembly.receive(fragment, now: arrival) { receiveVideo(frame, arrival: arrival) }
        }
    }

    private func receiveRecovery(_ frame: Wire.VideoFrame) {
        guard stage == .active else { return }
        guard config?.generation == frame.ref.generation else {
            if frame.ref.generation > config?.generation ?? 0 { pendingRecovery = frame }
            return
        }
        if let latestSubmitted, Int32(bitPattern: frame.ref.sequence &- latestSubmitted) <= 0 { return }
        readyFrames.removeAll()
        expected = nil
        awaitingRecovery = true
        recoverySequence = frame.ref.sequence
        submit(frame, reliable: true)
    }

    private func receiveVideo(_ frame: Wire.VideoFrame, arrival: UInt64) {
        guard !awaitingRecovery else { return }
        if frame.keyframe && (expected == nil || frame.ref.sequence != expected) {
            readyFrames.removeAll()
            expected = frame.ref.sequence &+ 1
            submit(frame, reliable: false)
        } else if let expected, frame.ref.sequence &- expected < 8 {
            readyFrames[frame.ref.sequence] = (frame, arrival)
            drain()
        } else if expected == nil || (expected.map { frame.ref.sequence &- $0 < UInt32(Int32.max) } ?? false) {
            requestRecovery(now: arrival)
        }
    }

    private func drain() {
        while let sequence = expected, let (frame, _) = readyFrames.removeValue(forKey: sequence) {
            expected = sequence &+ 1
            submit(frame, reliable: false)
        }
    }

    private func submit(_ frame: Wire.VideoFrame, reliable: Bool) {
        latestSubmitted = frame.ref.sequence
        decoder?.decode(frame) { [weak self] image in
            guard let self, self.stage == .active, self.config?.generation == frame.ref.generation else { return }
            guard let image else {
                if reliable && self.recoverySequence == frame.ref.sequence {
                    self.awaitingRecovery = false
                    self.recoverySequence = nil
                }
                self.requestRecovery(now: uptimeMicroseconds())
                return
            }
            if reliable, self.recoverySequence == frame.ref.sequence {
                self.awaitingRecovery = false
                self.recoverySequence = nil
                self.expected = frame.ref.sequence &+ 1
                self.link.send(.keyframeAck, frame.ref)
            }
            self.schedule(image, frame: frame)
        }
    }

    private func schedule(_ image: DecodedVideoImage, frame: Wire.VideoFrame) {
        let now = uptimeMicroseconds()
        guard displayBacklog < 8, let due = clock.dueTime(for: frame.pts, received: now),
              frame.keyframe || due + 35_000 >= now else { return }
        displayBacklog += 1
        link.queue.asyncAfter(deadline: .now() + .microseconds(Int(due > now ? due - now : 0))) { [weak self] in
            guard let self else { return }
            self.displayBacklog -= 1
            guard self.stage == .active, self.config?.generation == frame.ref.generation else { return }
            if let last = self.lastPresented, Int32(bitPattern: frame.ref.sequence &- last) <= 0 { return }
            self.lastPresented = frame.ref.sequence
            self.shown += 1
            self.render?(image)
        }
    }

    private func requestRecovery(now: UInt64) {
        if awaitingRecovery { return }
        expected = nil
        readyFrames.removeAll()
        if now - keyframeRequest >= 200_000 {
            keyframeRequest = now
            link.send(.keyframeRequest, Wire.Empty())
        }
    }

    private func installTimer(statistics: @escaping (String) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: link.queue)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: .milliseconds(15), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in
            guard let self, self.stage == .active else { return }
            let now = uptimeMicroseconds()
            self.reassembly.purge(now: now)
            if let arrival = self.readyFrames.values.map(\.1).min(), now - arrival > 55_000 { self.requestRecovery(now: now) }
            if now - self.lastPing > 2_000_000 {
                self.lastPing = now
                self.pingSequence &+= 1
                self.sentPings = self.sentPings.filter { now - $0.value < 8_000_000 }
                self.sentPings[self.pingSequence] = now
                self.link.send(.ping, Wire.Clock(self.pingSequence))
            }
            let elapsed = now - self.statsUpdated
            if elapsed >= 1_000_000 {
                let seconds = Double(elapsed) / 1_000_000
                let received = Double(self.receivedBytes) * 8 / Double(elapsed)
                let rtt = self.rtt.map { String(format: " · %.0f ms RTT", $0) } ?? ""
                statistics(String(format: "%.0f fps · %.1f Mbps received", Double(self.shown) / seconds, received) + rtt)
                self.shown = 0
                self.receivedBytes = 0
                self.statsUpdated = now
            }
        }
        timer.resume()
    }

    private func cleanUp() {
        stage = .closed
        timer?.cancel()
        timer = nil
        player = nil
        decoder = nil
        code = nil
    }
}
