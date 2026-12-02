import AVFoundation
import COpus
import KRDeskCore
import os
import VideoToolbox

@main
struct MediaProbe {
    enum Failure: Error { case sample, encode, decode, audio }

    static func main() {
        do {
            try checkVideo(.h264)
            if VideoEncoder.offersHEVC { try checkVideo(.hevc) }
            else { print("HEVC hardware encoder unavailable on this machine.") }
            try checkVideoClock()
            try checkAudio()
        } catch {
            FileHandle.standardError.write(Data("Media smoke test failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func checkVideo(_ codec: Wire.Codec) throws {
        let width = 640
        let height = 480
        let encoder = try VideoEncoder(width: width, height: height, codec: codec, settings: .initial)
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
        guard status == kCVReturnSuccess, let image else { throw Failure.sample }
        CVPixelBufferLockBaseAddress(image, [])
        if let address = CVPixelBufferGetBaseAddress(image) {
            memset(address, 96, CVPixelBufferGetBytesPerRow(image) * height)
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        let encodedSample = OSAllocatedUnfairLock<EncodedVideoSample?>(initialState: nil)
        let encoded = DispatchSemaphore(value: 0)
        encoder.encode(image, time: .zero, fps: 60, forceKeyframe: true) { sample in
            encodedSample.withLock { $0 = sample }
            encoded.signal()
        }
        guard encoded.wait(timeout: .now() + 4) == .success,
              let sample = encodedSample.withLock({ $0 })?.buffer, isRandomAccessFrame(sample),
              let payload = framePayload(sample) else { throw Failure.encode }
        let config = try encoder.config(from: sample, generation: 1)
        let queue = DispatchQueue(label: "com.klrotech.krdesk.media-probe")
        let decoder = try VideoDecoder(config: config, queue: queue)
        let decoded = DispatchSemaphore(value: 0)
        let decodedImage = OSAllocatedUnfairLock<DecodedVideoImage?>(initialState: nil)
        queue.sync {
            decoder.decode(.init(ref: .init(generation: 1, sequence: 0), pts: 0, keyframe: true, payload: payload)) { output in
                decodedImage.withLock { $0 = output }
                decoded.signal()
            }
        }
        guard decoded.wait(timeout: .now() + 4) == .success, let output = decodedImage.withLock({ $0 })?.buffer,
              CVPixelBufferGetWidth(output) == width, CVPixelBufferGetHeight(output) == height else { throw Failure.decode }
        print("Verified \(codec.rawValue) VideoToolbox encode, parameter sets, and decode.")
    }

    private static func checkVideoClock() throws {
        let clock = PlaybackClock()
        clock.observeVideo(pts: 1_000_000, arrival: 2_300_000)
        clock.observeVideo(pts: 1_320_000, arrival: 2_320_000)
        guard clock.dueTime(for: 1_320_000, received: 2_320_000) == 2_365_000 else { throw Failure.decode }

        let audioClock = PlaybackClock()
        _ = audioClock.dueTime(for: 1_000_000, received: 2_000_000, observeAudio: true)
        audioClock.observeVideo(pts: 1_070_000, arrival: 2_170_000)
        guard audioClock.dueTime(for: 1_070_000, received: 2_170_000) == 2_115_000 else { throw Failure.decode }
        print("Verified a delayed video recovery frame does not pin later presentation times, and active audio remains the clock reference.")
    }

    private static func checkAudio() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960), let channels = pcm.floatChannelData
        else { throw Failure.sample }
        pcm.frameLength = 960
        for i in 0..<960 {
            channels[0][i] = 0.3 * sin(Float(i) * 0.075)
            channels[1][i] = 0.2 * sin(Float(i) * 0.125)
        }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: 960, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &sample
        )
        guard status == noErr, let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                  blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw Failure.sample }

        let encoder = try AudioEncoder()
        var packets: [Wire.AudioPacket] = []
        try encoder.consume(sample, pts: 0) { packets.append($0) }
        guard packets.map(\.pts) == [0, 10_000], let decoder = opus_decoder_create(48_000, 2, nil) else {
            throw Failure.audio
        }
        defer { opus_decoder_destroy(decoder) }
        var output = [Float](repeating: 0, count: 960)
        for packet in packets {
            let frames = packet.payload.withUnsafeBytes { bytes in
                opus_decode_float(decoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count), &output, 480, 0)
            }
            guard frames == 480, output.contains(where: { abs($0) > 0.001 }) else { throw Failure.audio }
        }
        guard opus_decode_float(decoder, nil, 0, &output, 480, 0) == 480 else { throw Failure.audio }
        print("Verified stereo PCM capture conversion, Opus 10 ms packets, decoding and packet loss concealment.")
    }
}
