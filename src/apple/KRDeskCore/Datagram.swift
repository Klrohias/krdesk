import Foundation

extension Wire {
    public enum DatagramKind: UInt8, Sendable {
        case video = 1, videoParity, audio, pointer
    }

    public struct Pointer: Sendable {
        public let sequence: UInt32
        public let x: UInt16
        public let y: UInt16

        public init(sequence: UInt32, x: UInt16, y: UInt16) {
            self.sequence = sequence
            self.x = x
            self.y = y
        }

        public var datagram: Data {
            var data = Data([DatagramKind.pointer.rawValue])
            data.appendInteger(sequence)
            data.appendInteger(x)
            data.appendInteger(y)
            return data
        }

        public init(datagram: Data) throws {
            let bytes = Bytes(datagram)
            guard bytes.count == 9, bytes.byte(at: 0) == DatagramKind.pointer.rawValue else { throw Error.badLength }
            sequence = bytes.integer(at: 1)
            x = bytes.integer(at: 5)
            y = bytes.integer(at: 7)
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
            var data = Data([DatagramKind.audio.rawValue])
            data.appendInteger(sequence)
            data.appendInteger(pts)
            data.append(payload)
            return data
        }

        public init(datagram: Data) throws {
            let bytes = Bytes(datagram)
            guard bytes.count > 13, bytes.count <= maximumDatagramBytes,
                  bytes.byte(at: 0) == DatagramKind.audio.rawValue else { throw Error.badLength }
            sequence = bytes.integer(at: 1)
            pts = bytes.integer(at: 5)
            payload = bytes.slice(13..<bytes.count)
        }
    }
}
