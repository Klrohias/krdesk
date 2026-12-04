import AVFoundation
import CoreMedia
import CoreVideo
import KRDeskCore
import VideoToolbox

struct EncodedVideoSample: @unchecked Sendable {
    let buffer: CMSampleBuffer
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
