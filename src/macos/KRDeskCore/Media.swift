import Foundation

extension Wire {
    public struct VideoFrame: Equatable, Sendable {
        public let ref: FrameRef
        public let pts: UInt64
        public let keyframe: Bool
        public let payload: Data

        public init(ref: FrameRef, pts: UInt64, keyframe: Bool, payload: Data) {
            self.ref = ref
            self.pts = pts
            self.keyframe = keyframe
            self.payload = payload
        }

        public static let recoveryHeaderBytes = 21

        public func recoveryRecord() -> Data {
            var record = Data([1])
            record.appendInteger(ref.generation)
            record.appendInteger(ref.sequence)
            record.appendInteger(pts)
            record.appendInteger(UInt32(payload.count))
            record.append(payload)
            return record
        }

        public init(recoveryRecord record: Data) throws {
            let bytes = Bytes(record)
            guard bytes.count >= Self.recoveryHeaderBytes, bytes.byte(at: 0) == 1 else { throw Error.badMessage }
            let length: UInt32 = bytes.integer(at: 17)
            guard (1...UInt32(maximumFrameBytes)).contains(length),
                  Int(length) == bytes.count - Self.recoveryHeaderBytes else { throw Error.badLength }
            ref = FrameRef(generation: bytes.integer(at: 1), sequence: bytes.integer(at: 5))
            pts = bytes.integer(at: 9)
            keyframe = true
            payload = bytes.slice(Self.recoveryHeaderBytes..<bytes.count)
        }
    }

    public struct AudioPacket: Equatable, Sendable {
        public let sequence: UInt32
        public let pts: UInt64
        public let payload: Data

        public init(sequence: UInt32, pts: UInt64, payload: Data) {
            self.sequence = sequence
            self.pts = pts
            self.payload = payload
        }

        public var datagram: Data {
            var data = Data([3])
            data.appendInteger(sequence)
            data.appendInteger(pts)
            data.append(payload)
            return data
        }

        public init(datagram: Data) throws {
            let bytes = Bytes(datagram)
            guard bytes.count > 13, bytes.count <= maximumDatagramBytes,
                  bytes.byte(at: 0) == 3 else { throw Error.badLength }
            sequence = bytes.integer(at: 1)
            pts = bytes.integer(at: 5)
            payload = bytes.slice(13..<bytes.count)
        }
    }

    public struct Fragment: Equatable, Sendable {
        public static let headerBytes = 26
        public static let groupSize = 8
        public let ref: FrameRef
        public let pts: UInt64
        public let keyframe: Bool
        public let frameSize: Int
        public let shardSize: Int
        public let index: Int
        public let parity: Bool
        public let payload: Data

        public var count: Int { (frameSize + shardSize - 1) / shardSize }

        init(frame: VideoFrame, shardSize: Int, index: Int, parity: Bool, payload: Data) {
            ref = frame.ref
            pts = frame.pts
            keyframe = frame.keyframe
            frameSize = frame.payload.count
            self.shardSize = shardSize
            self.index = index
            self.parity = parity
            self.payload = payload
        }

        public var datagram: Data {
            var data = Data([parity ? 2 : 1, keyframe ? 1 : 0])
            data.appendInteger(ref.generation)
            data.appendInteger(ref.sequence)
            data.appendInteger(pts)
            data.appendInteger(UInt32(frameSize))
            data.appendInteger(UInt16(shardSize))
            data.appendInteger(UInt16(index))
            data.append(payload)
            return data
        }

        public init(datagram: Data) throws {
            let bytes = Bytes(datagram)
            guard bytes.count > Self.headerBytes, bytes.count <= maximumDatagramBytes,
                  (1...2).contains(bytes.byte(at: 0)), bytes.byte(at: 1) <= 1 else { throw Error.badFragment }
            parity = bytes.byte(at: 0) == 2
            keyframe = bytes.byte(at: 1) == 1
            ref = FrameRef(generation: bytes.integer(at: 2), sequence: bytes.integer(at: 6))
            pts = bytes.integer(at: 10)
            frameSize = Int(bytes.integer(at: 18) as UInt32)
            shardSize = Int(bytes.integer(at: 22) as UInt16)
            index = Int(bytes.integer(at: 24) as UInt16)
            guard (1...maximumFrameBytes).contains(frameSize),
                  (256...(maximumDatagramBytes - Self.headerBytes)).contains(shardSize) else { throw Error.badFragment }
            let count = (frameSize + shardSize - 1) / shardSize
            let expected: Int
            if parity {
                guard index < (count + Self.groupSize - 1) / Self.groupSize else { throw Error.badFragment }
                expected = shardSize
            } else {
                guard index < count else { throw Error.badFragment }
                expected = min(shardSize, frameSize - index * shardSize)
            }
            guard bytes.count - Self.headerBytes == expected else { throw Error.badFragment }
            payload = bytes.slice(Self.headerBytes..<bytes.count)
        }

        public static func packetize(_ frame: VideoFrame, limit: Int, fec: Bool) throws -> [Data] {
            let shardSize = min(limit, maximumDatagramBytes) - headerBytes
            guard shardSize >= 256, (1...maximumFrameBytes).contains(frame.payload.count) else {
                throw Error.badLength
            }
            let bytes = Bytes(frame.payload)
            let count = (bytes.count + shardSize - 1) / shardSize
            var packets: [Data] = []
            packets.reserveCapacity(count + (fec ? (count + groupSize - 1) / groupSize : 0))
            for start in stride(from: 0, to: count, by: groupSize) {
                let end = min(start + groupSize, count)
                var parity = fec ? Data(repeating: 0, count: shardSize) : Data()
                for index in start..<end {
                    let payload = bytes.slice(index * shardSize..<min((index + 1) * shardSize, bytes.count))
                    packets.append(Fragment(frame: frame, shardSize: shardSize, index: index,
                                            parity: false, payload: payload).datagram)
                    if fec { xor(payload, into: &parity) }
                }
                if fec {
                    packets.append(Fragment(frame: frame, shardSize: shardSize, index: start / groupSize,
                                            parity: true, payload: parity).datagram)
                }
            }
            return packets
        }
    }

    public struct Reassembler {
        private struct Incomplete {
            let first: Fragment
            let arrival: UInt64
            var data: [Int: Data] = [:]
            var parity: [Int: Data] = [:]

            mutating func add(_ fragment: Fragment) throws -> VideoFrame? {
                guard fragment.pts == first.pts, fragment.keyframe == first.keyframe,
                      fragment.frameSize == first.frameSize, fragment.shardSize == first.shardSize else {
                    throw Error.badFragment
                }
                let group = fragment.parity ? fragment.index : fragment.index / Fragment.groupSize
                if fragment.parity {
                    if parity[fragment.index] == nil { parity[fragment.index] = fragment.payload }
                } else if data[fragment.index] == nil {
                    data[fragment.index] = fragment.payload
                }

                if var recovered = parity[group] {
                    let start = group * Fragment.groupSize
                    let indexes = start..<min(first.count, start + Fragment.groupSize)
                    let missing = indexes.filter { data[$0] == nil }
                    if missing.count == 1, let index = missing.first {
                        // Remove the alias before mutating the parity buffer.
                        parity.removeValue(forKey: group)
                        for i in indexes {
                            if let shard = data[i] { xor(shard, into: &recovered) }
                        }
                        let size = min(first.shardSize, first.frameSize - index * first.shardSize)
                        data[index] = Data(recovered.prefix(size))
                    }
                }
                guard data.count == first.count else { return nil }
                var payload = Data(capacity: first.frameSize)
                for i in 0..<first.count {
                    guard let part = data[i] else { throw Error.badFragment }
                    payload.append(part)
                }
                return VideoFrame(ref: first.ref, pts: first.pts, keyframe: first.keyframe, payload: payload)
            }
        }

        private var frames: [UInt32: Incomplete] = [:]
        private var recent: Set<UInt32> = []
        private var order: [UInt32] = []
        private let expiry: UInt64
        private var generation: UInt32?
        public private(set) var discarded = 0

        public init(expiryMicroseconds: UInt64 = 55_000) { expiry = expiryMicroseconds }

        public mutating func reset(generation: UInt32) {
            self.generation = generation
            frames.removeAll()
            recent.removeAll()
            order.removeAll()
        }

        public mutating func purge(now: UInt64) {
            let expired = frames.compactMap { sequence, frame in
                now >= frame.arrival && now - frame.arrival > expiry ? sequence : nil
            }
            for sequence in expired { discard(sequence) }
        }

        public mutating func receive(_ fragment: Fragment, now: UInt64) throws -> VideoFrame? {
            guard fragment.ref.generation == generation, !recent.contains(fragment.ref.sequence) else { return nil }
            purge(now: now)
            let sequence = fragment.ref.sequence
            guard !recent.contains(sequence) else { return nil }
            if frames[sequence] == nil {
                let memoryLimit = 8 * 1024 * 1024
                func allocatedSize(_ frame: Fragment) -> Int {
                    frame.frameSize + ((frame.count + Fragment.groupSize - 1) / Fragment.groupSize) * frame.shardSize
                }
                var committed = frames.values.reduce(0) { $0 + allocatedSize($1.first) }
                while (frames.count >= 8 || committed + allocatedSize(fragment) > memoryLimit),
                      let oldest = frames.min(by: { $0.value.arrival < $1.value.arrival }) {
                    committed -= allocatedSize(oldest.value.first)
                    discard(oldest.key)
                }
                frames[sequence] = Incomplete(first: fragment, arrival: now)
            }
            if let complete = try frames[sequence]?.add(fragment) {
                frames.removeValue(forKey: sequence)
                remember(sequence)
                return complete
            }
            return nil
        }

        private mutating func discard(_ sequence: UInt32) {
            frames.removeValue(forKey: sequence)
            remember(sequence)
            discarded += 1
        }

        private mutating func remember(_ sequence: UInt32) {
            recent.insert(sequence)
            order.append(sequence)
            if order.count > 128 { recent.remove(order.removeFirst()) }
        }
    }
}

private func xor(_ source: Data, into destination: inout Data) {
    let count = source.count
    destination.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
        source.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset + 8 <= count {
                let value = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                let current = target.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                target.storeBytes(of: current ^ value, toByteOffset: offset, as: UInt64.self)
                offset += 8
            }
            while offset < count {
                target[offset] ^= bytes[offset]
                offset += 1
            }
        }
    }
}
