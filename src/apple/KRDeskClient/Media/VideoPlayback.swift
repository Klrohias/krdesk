import AVFoundation
import CoreMedia
import CoreVideo
import KRDeskCore
import VideoToolbox

enum VideoError: LocalizedError {
    case codec(OSStatus), invalidConfiguration, displayUnavailable, encodingStalled
    var errorDescription: String? {
        switch self {
        case .codec(let status): "The video codec returned error \(status)."
        case .invalidConfiguration: "The peer sent an invalid video configuration."
        case .displayUnavailable: "The desktop is unavailable."
        case .encodingStalled: "视频编码器连续无法生成关键帧。"
        }
    }
}

extension Wire.Codec {
    var fourCC: CMVideoCodecType { self == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC }
}

struct DecodedVideoImage: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

final class VideoDecoder: @unchecked Sendable {
    private let format: CMVideoFormatDescription
    private let session: VTDecompressionSession
    private var inFlight = 0
    private let queue: DispatchQueue

    init(config: Wire.VideoConfig, queue: DispatchQueue) throws {
        self.queue = queue
        format = try Self.makeFormat(config)
        let requested = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true]
        let output = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                                                  decoderSpecification: requested as CFDictionary,
                                                  imageBufferAttributes: output as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let created else { throw VideoError.codec(status) }
        session = created
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    }

    @discardableResult
    func decode(_ frame: Wire.VideoFrame, result: @escaping @Sendable (DecodedVideoImage?) -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard inFlight < 6, let sample = makeSample(frame) else { result(nil); return false }
        inFlight += 1
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: ._EnableAsynchronousDecompression,
                                                       infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            let decoded = status == noErr ? image.map(DecodedVideoImage.init(buffer:)) : nil
            self.queue.async {
                self.inFlight -= 1
                result(decoded)
            }
        }
        if status != noErr {
            inFlight -= 1
            result(nil)
        }
        return status == noErr
    }

    private func makeSample(_ frame: Wire.VideoFrame) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let size = frame.payload.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                                                blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                dataLength: size, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let write = frame.payload.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
        }
        guard write == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(clamping: frame.pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var sampleSize = size
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                                               sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &buffer)
        return status == noErr ? buffer : nil
    }

    private static func makeFormat(_ config: Wire.VideoConfig) throws -> CMVideoFormatDescription {
        guard (2...32).contains(config.parameterSets.count), config.width > 0, config.height > 0,
              config.width <= 3840, config.height <= 2160,
              config.parameterSets.allSatisfy({ (1...8192).contains($0.count) }) else {
            throw VideoError.invalidConfiguration
        }
        let data = config.parameterSets.map { $0 as NSData }
        let pointers = data.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = data.map(\.length)
        var format: CMFormatDescription?
        let status = withExtendedLifetime(data) {
            if config.codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sizes.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sizes.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
                formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw VideoError.codec(status) }
        let decoded = CMVideoFormatDescriptionGetDimensions(format)
        guard decoded.width == Int32(config.width), decoded.height == Int32(config.height) else {
            throw VideoError.invalidConfiguration
        }
        return format
    }

    deinit { VTDecompressionSessionInvalidate(session) }
}

@MainActor
func presentVideo(_ image: CVPixelBuffer, in layer: AVSampleBufferDisplayLayer) {
    var description: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &description) == noErr,
          let description else { return }
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: description,
                                                   sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
          let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
          CFArrayGetCount(attachments) > 0, let first = CFArrayGetValueAtIndex(attachments, 0) else { return }
    let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(first).takeUnretainedValue()
    CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    let renderer = layer.sampleBufferRenderer
    if renderer.requiresFlushToResumeDecoding { renderer.flush() }
    if renderer.isReadyForMoreMediaData { renderer.enqueue(sample) }
}
