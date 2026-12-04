import CoreGraphics
import KRDeskCore
import ScreenCaptureKit

@MainActor
final class DesktopCapture {
    private let stream: SCStream
    private let pipeline: CapturePipeline
    private let width: Int
    private let height: Int
    let displayID: CGDirectDisplayID

    static func start(link: any SessionConnection, codec: Wire.Codec, settings: Wire.Settings, fec: Bool, recoveryFollowup: Bool,
                      failed: @escaping @Sendable (Error) -> Void) async throws -> DesktopCapture {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first,
              display.width > 0, display.height > 0 else { throw VideoError.displayUnavailable }
        let scale = min(1, 1920.0 / Double(display.width), 1080.0 / Double(display.height))
        let width = max(2, Int(Double(display.width) * scale) / 2 * 2)
        let height = max(2, Int(Double(display.height) * scale) / 2 * 2)
        let encoder = try VideoEncoder(width: width, height: height, codec: codec, settings: settings)
        let pipeline = try CapturePipeline(link: link, encoder: encoder, settings: settings, fec: fec,
                                           recoveryFollowup: recoveryFollowup, failed: failed)
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration(width, height, settings), delegate: pipeline)
        try stream.addStreamOutput(pipeline, type: .screen, sampleHandlerQueue: pipeline.queue)
        try stream.addStreamOutput(pipeline, type: .audio, sampleHandlerQueue: pipeline.queue)
        try await stream.startCapture()
        return DesktopCapture(stream: stream, pipeline: pipeline, displayID: display.displayID, width: width, height: height)
    }

    private init(stream: SCStream, pipeline: CapturePipeline, displayID: CGDirectDisplayID, width: Int, height: Int) {
        self.stream = stream
        self.pipeline = pipeline
        self.displayID = displayID
        self.width = width
        self.height = height
    }

    func update(_ settings: Wire.Settings, codec: Wire.Codec) async throws {
        let replacement = try VideoEncoder(width: width, height: height, codec: codec, settings: settings)
        try await stream.updateConfiguration(Self.configuration(width, height, settings))
        pipeline.replaceEncoder(replacement, settings: settings)
    }

    func requestKeyframe() { pipeline.requestKeyframe() }
    func acknowledge(_ frame: Wire.FrameRef) { pipeline.acknowledge(frame) }
    func stop() {
        pipeline.stop()
        let stream = stream
        Task { try? await stream.stopCapture() }
    }

    private static func configuration(_ width: Int, _ height: Int, _ settings: Wire.Settings) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(settings.fps))
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        return config
    }
}

private final class CapturePipeline: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.klrotech.krdesk.capture", qos: .userInteractive)
    private let link: any SessionConnection
    private let audio: AudioEncoder
    private let fec: Bool
    private let recoveryFollowup: Bool
    private let failed: @Sendable (Error) -> Void
    private let origin = CMClockGetTime(CMClockGetHostTimeClock())
    private var encoder: VideoEncoder
    private var settings: Wire.Settings
    private var generation: UInt32 = 1
    private var sequence: UInt32 = 0
    private var active = true
    private var encoding = false
    private var needsKeyframe = true
    private var sentConfig = false
    private var lastTimestamp: UInt64 = 0
    private var latest: CVPixelBuffer?
    private var waiting: Wire.FrameRef?
    private var recoveryAttempts = 0

    init(link: any SessionConnection, encoder: VideoEncoder, settings: Wire.Settings, fec: Bool, recoveryFollowup: Bool,
         failed: @escaping @Sendable (Error) -> Void) throws {
        self.link = link
        self.encoder = encoder
        self.settings = settings
        self.fec = fec
        self.recoveryFollowup = recoveryFollowup
        self.failed = failed
        audio = try AudioEncoder()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard active, sample.isValid else { return }
        if type == .audio {
            guard let pts = relative(sample.presentationTimeStamp) else { return }
            do { try audio.consume(sample, pts: pts, output: link.sendAudio) }
            catch { fail(error) }
        } else if type == .screen {
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
            let raw = attachments?.first?[.status] as? Int
            let status = raw.flatMap(SCFrameStatus.init(rawValue:))
            if status == .suspended || status == .stopped || status == .blank {
                fail(VideoError.displayUnavailable)
            } else if status == .complete || status == .started {
                guard let image = sample.imageBuffer, let pts = relative(sample.presentationTimeStamp) else { return }
                latest = image
                encode(image, pts: pts)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in self?.fail(error) }
    }

    func replaceEncoder(_ encoder: VideoEncoder, settings: Wire.Settings) {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.encoder = encoder
            self.settings = settings
            self.generation &+= 1
            self.sequence = 0
            self.sentConfig = false
            self.encoding = false
            self.waiting = nil
            self.recoveryAttempts = 0
            self.needsKeyframe = true
            self.link.finishRecovery()
            self.encodeLatest()
        }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self, self.active, self.waiting == nil else { return }
            self.needsKeyframe = true
            self.encodeLatest()
        }
    }

    func acknowledge(_ ref: Wire.FrameRef) {
        queue.async { [weak self] in
            guard let self, self.waiting == ref else { return }
            self.waiting = nil
            self.recoveryAttempts = 0
            self.link.finishRecovery()
            if self.recoveryFollowup { self.primeDecoder(after: ref) }
        }
    }

    func stop() {
        queue.async { [self] in
            active = false
            latest = nil
        }
    }

    private func encodeLatest() {
        guard let latest, let time = relative(CMClockGetTime(CMClockGetHostTimeClock())) else { return }
        encode(latest, pts: time)
    }

    private func primeDecoder(after ref: Wire.FrameRef) {
        let end = ref.sequence &+ 5
        let interval = 1_000_000 / Int(settings.fps)
        // A static desktop may provide no further capture callbacks after a recovery frame.
        for index in 1...4 {
            queue.asyncAfter(deadline: .now() + .microseconds(index * interval)) { [weak self] in
                guard let self, self.active, self.generation == ref.generation, !self.needsKeyframe,
                      Int32(bitPattern: self.sequence &- end) < 0 else { return }
                self.encodeLatest()
            }
        }
    }

    private func encode(_ image: CVPixelBuffer, pts: UInt64) {
        guard active, !encoding, waiting == nil else { return }
        encoding = true
        let encoder = encoder
        let mark = generation
        let forced = needsKeyframe
        let pts = max(pts, lastTimestamp + 1)
        lastTimestamp = pts
        let time = CMTime(value: Int64(pts), timescale: 1_000_000)
        encoder.encode(image, time: time, fps: settings.fps, forceKeyframe: forced) { [weak self] sample in
            guard let self else { return }
            self.queue.async {
                guard self.generation == mark, self.active else { return }
                self.encoding = false
                self.output(sample?.buffer, pts: pts, forced: forced)
            }
        }
    }

    private func output(_ sample: CMSampleBuffer?, pts: UInt64, forced: Bool) {
        guard let sample, let payload = framePayload(sample) else {
            needsKeyframe = true
            retryKeyframe()
            return
        }
        let keyframe = isRandomAccessFrame(sample)
        if needsKeyframe && !forced { encodeLatest(); return }
        if forced && !keyframe { retryKeyframe(); return }
        if !sentConfig {
            do { link.send(.videoConfig, try encoder.config(from: sample, generation: generation)); sentConfig = true }
            catch { fail(error); return }
        }

        let ref = Wire.FrameRef(generation: generation, sequence: sequence)
        let frame = Wire.VideoFrame(ref: ref, pts: pts, keyframe: keyframe, payload: payload)
        sequence &+= 1
        if forced {
            recoveryAttempts = 0
            needsKeyframe = false
            waiting = ref
            link.sendRecovery(frame)
            queue.asyncAfter(deadline: .now() + .milliseconds(850)) { [weak self] in
                guard let self, self.active, self.waiting == ref else { return }
                self.waiting = nil
                self.needsKeyframe = true
                self.link.finishRecovery()
                self.scheduleKeyframeRetry()
            }
        } else {
            let accepted = link.sendVideo(frame, fec: fec) { [weak self] in self?.requestKeyframe() }
            if !accepted { needsKeyframe = true; encodeLatest() }
        }
    }

    private func retryKeyframe() {
        recoveryAttempts += 1
        guard recoveryAttempts <= 4 else { fail(VideoError.encodingStalled); return }
        scheduleKeyframeRetry()
    }

    private func scheduleKeyframeRetry() {
        queue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self, self.active, self.needsKeyframe else { return }
            self.encodeLatest()
        }
    }

    private func fail(_ error: Error) {
        guard active else { return }
        active = false
        latest = nil
        failed(error)
    }

    private func relative(_ time: CMTime) -> UInt64? {
        let value = CMTimeConvertScale(time - origin, timescale: 1_000_000, method: .default)
        guard value.isNumeric else { return nil }
        return UInt64(max(0, value.value))
    }
}
