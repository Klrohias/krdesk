import AVFoundation
import COpus
import CoreMedia
import KRDeskCore

final class AudioEncoder {
    private let encoder: OpaquePointer
    private var pending: [Float] = []
    private var nextPTS: UInt64?
    private var sequence: UInt32 = 0

    init() throws {
        var status: Int32 = 0
        guard let encoder = opus_encoder_create(48_000, 2, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &status)
        else { throw AudioError.codec }
        self.encoder = encoder
        krdesk_opus_set_bitrate(encoder, 128_000)
    }

    func consume(_ sample: CMSampleBuffer, pts: UInt64, output: (Wire.AudioPacket) -> Void) throws {
        guard let description = sample.formatDescription?.audioStreamBasicDescription,
              description.mSampleRate == 48_000, description.mChannelsPerFrame == 2,
              description.mFormatID == kAudioFormatLinearPCM, description.mBitsPerChannel == 32,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              (1...48_000).contains(sample.numSamples) else { throw AudioError.format }
        let samples = sample.numSamples
        let expected = (nextPTS ?? pts) + UInt64(pending.count / 2) * 1_000_000 / 48_000
        if nextPTS == nil || abs(Int64(expected) - Int64(pts)) > 25_000 {
            pending.removeAll(keepingCapacity: true)
            nextPTS = pts
        }

        try sample.withAudioBufferList { buffers, _ in
            if buffers.count == 1, buffers[0].mDataByteSize >= samples * 2 * MemoryLayout<Float>.size,
               let address = buffers[0].mData {
                let source = UnsafeBufferPointer(start: address.assumingMemoryBound(to: Float.self), count: samples * 2)
                pending.append(contentsOf: source)
            } else if buffers.count == 2, buffers.allSatisfy({ $0.mDataByteSize >= samples * MemoryLayout<Float>.size }),
                      let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                      let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<samples {
                    pending.append(left[i])
                    pending.append(right[i])
                }
            } else {
                throw AudioError.format
            }
        }

        let sampleCount = 960
        var offset = 0
        while pending.count - offset >= sampleCount, let time = nextPTS {
            var encoded = Data(count: 256)
            let size = encoded.withUnsafeMutableBytes { destination in
                pending.withUnsafeBufferPointer { source in
                    opus_encode_float(encoder, source.baseAddress!.advanced(by: offset), 480,
                                      destination.bindMemory(to: UInt8.self).baseAddress!, 256)
                }
            }
            if size > 0 {
                encoded.count = Int(size)
                output(.init(sequence: sequence, pts: time, payload: encoded))
            }
            nextPTS = time + 10_000
            sequence &+= 1
            offset += sampleCount
        }
        if offset > 0 { pending.removeFirst(offset) }
    }

    deinit { opus_encoder_destroy(encoder) }
}
