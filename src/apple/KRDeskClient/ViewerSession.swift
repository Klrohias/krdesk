import Foundation
import KRDeskCore
import VideoToolbox

final class ViewerSession: @unchecked Sendable {
    private let link: any SessionConnection
    private var code: String?
    private let settings: Wire.Settings
    private let codecs: [Wire.Codec]
    private var stage = Stage.transport
    private var codec: Wire.Codec?
    private var fec = false
    private var textInput = false
    private var muted = false
    private var player: AudioPlayback?
    private var audioFailed = false
    private var admissionTimeout: DispatchWorkItem?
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

    private enum Stage { case transport, welcome, authorization, active, closed }

    init(link: any SessionConnection, code: String, settings: Wire.Settings) {
        self.link = link
        self.code = code
        self.settings = settings
        codecs = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? [.h264, .hevc] : [.h264]
    }

    func start(verified: @escaping () -> Void, accepted: @escaping (Wire.Settings, Bool) -> Void,
               configured: @escaping (Wire.VideoConfig) -> Void,
               render: @escaping (DecodedVideoImage) -> Void, settings: @escaping (Wire.Result, Wire.Settings) -> Void,
               statistics: @escaping (String) -> Void, problem: @escaping (Error) -> Void,
               closed: @escaping @Sendable (Error?) -> Void) {
        self.render = render
        self.problem = problem
        let end: @Sendable (Error?) -> Void = { [weak self] error in
            guard let self, self.stage != .closed else { return }
            self.cleanUp()
            self.link.stop()
            closed(error)
        }
        link.ready = { [weak self] in
            guard let self, self.stage == .transport else { return }
            self.stage = .welcome
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, let phase = self.admissionPhase else { return }
                end(QUICError.setup(phase, nil))
            }
            self.admissionTimeout = deadline
            self.link.queue.asyncAfter(deadline: .now() + .seconds(8), execute: deadline)
            verified()
            self.link.send(.hello, Wire.Hello(codecs: self.codecs, settings: self.settings, features: ["xor8", "text-input"]))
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
                    self.textInput = welcome.features.contains("text-input")
                    self.stage = .authorization
                    self.code = nil
                    self.link.send(.authenticate, Wire.Authentication(code: code))
                case (.authorization, .authResult), (.welcome, .authResult):
                    let reply = try message.decode(Wire.Reply.self)
                    guard reply.result == .accepted else { throw ClientError.result(reply.result) }
                    guard self.stage == .authorization, let applied = try reply.appliedSettings(), applied.supportedByMac else { throw ClientError.unexpectedMessage }
                    self.stage = .active
                    self.admissionTimeout?.cancel()
                    self.admissionTimeout = nil
                    accepted(applied, self.textInput)
                    self.installTimer(statistics: statistics)
                case (.active, .videoConfig):
                    let config = try message.decode(Wire.VideoConfig.self)
                    try self.configure(config)
                    configured(config)
                    if let frame = self.pendingRecovery, frame.ref.generation == config.generation {
                        self.pendingRecovery = nil
                        self.receiveRecovery(frame)
                    }
                case (.active, .settingsResult):
                    let reply = try message.decode(Wire.Reply.self)
                    guard let applied = try reply.appliedSettings(), applied.supportedByMac else { throw ClientError.unexpectedMessage }
                    settings(reply.result, applied)
                case (.active, .status):
                    if try message.decode(Wire.Status.self).desktop == .unavailable { throw ClientError.result(.unavailable) }
                case (.active, .pong):
                    let pong = try message.decode(Wire.Clock.self)
                    if let sent = self.sentPings.removeValue(forKey: pong.sequence) {
                        self.rtt = Double(uptimeMicroseconds() - sent) / 1_000
                    }
                case (_, .close):
                    _ = try message.decode(Wire.Empty.self)
                    end(self.admissionPhase.map { QUICError.setup($0, QUICError.disconnected) })
                default: throw ClientError.unexpectedMessage
                }
            } catch {
                end(error)
            }
        }
        link.video = { [weak self] fragment, size, arrival in self?.receiveVideoShard(fragment, size: size, arrival: arrival) }
        link.audio = { [weak self] packet, arrival in self?.receiveAudio(packet, arrival: arrival) }
        link.recovery = { [weak self] frame in self?.receiveRecovery(frame) }
        link.closed = { [weak self] error in
            guard let self, self.stage != .closed else { return }
            if let phase = self.admissionPhase { end(QUICError.setup(phase, error ?? QUICError.disconnected)) }
            else { end(error) }
        }
        link.start()
    }

    private var admissionPhase: String? {
        switch stage {
        case .welcome: "远端 Welcome"
        case .authorization: "验证码认证结果"
        default: nil
        }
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

    private func receiveAudio(_ packet: Wire.AudioPacket, arrival: UInt64) {
        guard stage == .active else { return }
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
    }

    private func receiveVideoShard(_ fragment: Wire.Fragment, size: Int, arrival: UInt64) {
        guard stage == .active, fragment.ref.generation == config?.generation, !fragment.parity || fec else { return }
        if let latestSubmitted, Int32(bitPattern: fragment.ref.sequence &- latestSubmitted) <= 0 { return }
        receivedBytes += size
        if let frame = try? reassembly.receive(fragment, now: arrival) { receiveVideo(frame, arrival: arrival) }
    }

    private func receiveRecovery(_ frame: Wire.VideoFrame) {
        // Recovery streams can complete ahead of the control record accepting the session.
        if stage == .authorization {
            pendingRecovery = frame
            return
        }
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
        admissionTimeout?.cancel()
        admissionTimeout = nil
        timer?.cancel()
        timer = nil
        player = nil
        decoder = nil
        code = nil
    }
}
