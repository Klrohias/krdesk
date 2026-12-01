import AVFoundation
import CoreMedia
import CoreVideo
import KRDeskCore
import VideoToolbox

enum VideoError: LocalizedError {
    case codec(OSStatus), invalidConfiguration, displayUnavailable
    var errorDescription: String? {
        switch self {
        case .codec(let status): "The video codec returned error \(status)."
        case .invalidConfiguration: "The peer sent an invalid video configuration."
        case .displayUnavailable: "The desktop is unavailable."
        }
    }
}

extension Wire.Codec {
    var fourCC: CMVideoCodecType { self == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC }
}

struct EncodedVideoSample: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

struct DecodedVideoImage: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

final class VideoEncoder: @unchecked Sendable {
    private let session: VTCompressionSession
    let width: Int
    let height: Int
    let codec: Wire.Codec

    static var offersHEVC: Bool {
        var encoders: CFArray?
        guard VTCopyVideoEncoderList(nil, &encoders) == noErr,
              let entries = encoders as? [[String: Any]] else { return false }
        return entries.contains {
            ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == kCMVideoCodecType_HEVC &&
                ($0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == true
        }
    }

    init(width: Int, height: Int, codec: Wire.Codec, settings: Wire.Settings) throws {
        self.width = width
        self.height = height
        self.codec = codec
        var created: VTCompressionSession?
        let acceleration = kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String
        let lowLatency = kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String
        func create(_ options: [String: Bool]) -> OSStatus {
            VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                       codecType: codec.fourCC, encoderSpecification: options as CFDictionary,
                                       imageBufferAttributes: nil, compressedDataAllocator: nil,
                                       outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        var status = create([acceleration: true, lowLatency: true])
        if status != noErr { status = create([acceleration: true]) }
        guard status == noErr, let created else { throw VideoError.codec(status) }
        session = created
        let profile = codec == .h264 ? kVTProfileLevel_H264_Main_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
        try set(kVTCompressionPropertyKey_ProfileLevel, profile)
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try apply(settings)
        status = VTCompressionSessionPrepareToEncodeFrames(session)
        guard status == noErr else { throw VideoError.codec(status) }
    }

    private func apply(_ settings: Wire.Settings) throws {
        try set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: settings.bitrate))
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: settings.fps))
        // Low-latency encoders can enforce a stricter GOP policy and reject this hint.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: settings.fps * 2))
    }

    private func set(_ key: CFString, _ value: CFTypeRef) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else { throw VideoError.codec(status) }
    }

    func encode(_ pixel: CVPixelBuffer, time: CMTime, fps: UInt16, forceKeyframe: Bool,
                result: @escaping @Sendable (EncodedVideoSample?) -> Void) {
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] : [:]
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: time,
                                                     duration: CMTime(value: 1, timescale: Int32(fps)),
                                                     frameProperties: properties as CFDictionary, infoFlagsOut: nil) {
            status, _, buffer in
            result(status == noErr ? buffer.map(EncodedVideoSample.init(buffer:)) : nil)
        }
        if status != noErr { result(nil) }
    }

    func config(from sample: CMSampleBuffer, generation: UInt32) throws -> Wire.VideoConfig {
        guard let format = sample.formatDescription else { throw VideoError.invalidConfiguration }
        let parameterSets = try parameterSets(in: format, codec: codec)
        return Wire.VideoConfig(generation: generation, codec: codec, width: UInt16(width),
                                height: UInt16(height), parameterSets: parameterSets)
    }

    deinit { VTCompressionSessionInvalidate(session) }
}

func framePayload(_ buffer: CMSampleBuffer) -> Data? {
    guard let block = buffer.dataBuffer else { return nil }
    let length = CMBlockBufferGetDataLength(block)
    guard (1...Wire.maximumFrameBytes).contains(length) else { return nil }
    var data = Data(count: length)
    let status = data.withUnsafeMutableBytes { bytes in
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
    }
    return status == noErr ? data : nil
}

func isRandomAccessFrame(_ buffer: CMSampleBuffer) -> Bool {
    let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[String: Any]]
    return attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
}

private func parameterSets(in format: CMFormatDescription, codec: Wire.Codec) throws -> [Data] {
    var count = 0
    var nalHeader: Int32 = 0
    var sets: [Data] = []
    for index in 0..<32 {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status: OSStatus
        if codec == .h264 {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeader)
        } else {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeader)
        }
        guard status == noErr, let pointer, (1...8192).contains(size), (1...32).contains(count),
              nalHeader == 4 else { throw VideoError.invalidConfiguration }
        sets.append(Data(bytes: pointer, count: size))
        if sets.count == count { return sets }
    }
    throw VideoError.invalidConfiguration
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

    func decode(_ frame: Wire.VideoFrame, result: @escaping @Sendable (DecodedVideoImage?) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard inFlight < 6, let sample = makeSample(frame) else { result(nil); return }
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
