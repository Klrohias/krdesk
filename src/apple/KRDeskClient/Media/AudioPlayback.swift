import AVFoundation
import COpus
import CoreMedia
import KRDeskCore

enum AudioError: LocalizedError {
    case codec, format
    var errorDescription: String? { self == .codec ? "Could not initialize Opus audio." : "The system audio format is unsupported." }
}

final class PlaybackClock {
    private static let playoutDelay: Int64 = 45_000
    private var offset: Int64?
    private var lastAudioPTS: UInt64?
    private var lastAudioArrival: UInt64?

    func observeVideo(pts: UInt64, arrival: UInt64) {
        guard pts < UInt64(Int64.max / 2) else { return }
        if let lastAudioArrival, arrival <= lastAudioArrival + 500_000 { return }
        let observed = Int64(arrival) - Int64(pts) + Self.playoutDelay
        guard let offset, (0...100_000).contains(observed - offset) else {
            // With no audio to follow, track shifts in video arrival time directly.
            offset = observed
            return
        }
        self.offset = min(observed, offset + 100)
    }

    func dueTime(for pts: UInt64, received: UInt64, observeAudio: Bool = false) -> UInt64? {
        guard pts < UInt64(Int64.max / 2) else { return nil }
        let local = Int64(received)
        let remote = Int64(pts)
        let observed = local - remote + Self.playoutDelay
        if offset == nil { offset = observed }
        guard var offset else { return nil }
        if observeAudio, lastAudioPTS.map({ pts > $0 }) ?? true {
            lastAudioPTS = pts
            lastAudioArrival = received
            let error = observed - offset
            // Slew the shared clock so device clock drift never adds an unbounded buffer.
            offset += max(-150, min(100, error / 32))
            self.offset = offset
        }
        let due = remote + offset
        guard due >= 0, due <= local + 200_000 else { return nil }
        return UInt64(due)
    }
}

final class AudioPlayback {
    private let decoder: OpaquePointer
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2,
                                       interleaved: false)!
    private let queue: DispatchQueue
    private let clock: PlaybackClock
    private var timer: DispatchSourceTimer?
    private var packets: [UInt32: Wire.AudioPacket] = [:]
    private var expected: UInt32?
    private var due: UInt64 = 0
    private var consecutiveMissing = 0

    init(queue: DispatchQueue, clock: PlaybackClock) throws {
        self.queue = queue
        self.clock = clock
        var status: Int32 = 0
        guard let decoder = opus_decoder_create(48_000, 2, &status) else { throw AudioError.codec }
        self.decoder = decoder
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func receive(_ packet: Wire.AudioPacket, now: UInt64) {
        if let expected, packet.sequence &- expected > 24 { return }
        guard packets.count < 12, let time = clock.dueTime(for: packet.pts, received: now, observeAudio: true) else { return }
        if expected == nil {
            expected = packet.sequence
            due = max(time, now + 18_000)
            consecutiveMissing = 0
        }
        packets[packet.sequence] = packet
    }

    func setMuted(_ muted: Bool) { player.volume = muted ? 0 : 1 }

    private func tick() {
        let now = uptimeMicroseconds()
        guard let sequence = expected, due <= now + 16_000 else { return }
        if due + 40_000 < now {
            packets.removeAll()
            expected = nil
            player.stop()
            player.play()
            return
        }
        let packet = packets.removeValue(forKey: sequence)
        consecutiveMissing = packet == nil ? consecutiveMissing + 1 : 0
        if consecutiveMissing > 10 {
            expected = nil
            packets.removeAll()
            return
        }
        if let packet, let target = clock.dueTime(for: packet.pts, received: now) {
            let correction = max(-200, min(200, Int64(target) - Int64(due)))
            due = UInt64(clamping: Int64(due) + correction)
        }
        schedule(packet, time: max(due, now + 3_000))
        expected = sequence &+ 1
        due += 10_000
    }

    private func schedule(_ packet: Wire.AudioPacket?, time: UInt64) {
        var decoded = [Float](repeating: 0, count: 960)
        let count = decoded.withUnsafeMutableBufferPointer { destination -> Int32 in
            if let packet {
                let size = Int32(packet.payload.count)
                return packet.payload.withUnsafeBytes { payload in
                    let bytes = payload.bindMemory(to: UInt8.self).baseAddress!
                    guard krdesk_opus_packet_samples(bytes, size) == 480 else {
                        return opus_decode_float(decoder, nil, 0, destination.baseAddress!, 480, 0)
                    }
                    return opus_decode_float(decoder, bytes, size, destination.baseAddress!, 480, 0)
                }
            }
            return opus_decode_float(decoder, nil, 0, destination.baseAddress!, 480, 0)
        }
        guard count == 480, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = 480
        for i in 0..<480 {
            channels[0][i] = decoded[i * 2]
            channels[1][i] = decoded[i * 2 + 1]
        }
        let hostTime = AVAudioTime.hostTime(forSeconds: Double(time) / 1_000_000)
        player.scheduleBuffer(buffer, at: AVAudioTime(hostTime: hostTime), options: [], completionHandler: nil)
    }

    deinit {
        timer?.cancel()
        player.stop()
        engine.stop()
        opus_decoder_destroy(decoder)
    }
}
