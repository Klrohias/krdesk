import Foundation
import SwiftProtobuf

public enum Wire {
    public static let alpn = "krdesk/1"
    public static let controlPreface = Data(alpn.utf8)
    public static let defaultPort: UInt16 = 47321
    public static let maximumControlBytes = 65_536
    public static let maximumDatagramBytes = 1150
    public static let maximumFrameBytes = 2 * 1024 * 1024

    public enum Error: Swift.Error, Equatable {
        case badLength, badMessage, badFragment, unsupported, invalidSettings
    }

    public typealias Message = KRControl_ControlType

    public typealias Codec = KRDesktop_Codec
    public typealias Desktop = KRDesktop_Desktop
    public typealias Result = KRControl_Result
    public typealias Hello = KRControl_Hello
    public typealias Welcome = KRControl_Welcome
    public typealias Authentication = KRControl_Authentication
    public typealias Reply = KRControl_Reply
    public typealias Status = KRDesktop_Status
    public typealias Clock = KRControl_Clock
    public typealias Empty = KRService_Empty

    public struct Settings: Equatable, Sendable {
        public var bitrate: UInt32
        public var fps: UInt16

        public init(bitrate: UInt32, fps: UInt16) {
            self.bitrate = bitrate
            self.fps = fps
        }

        public static let initial = Settings(bitrate: 8_000_000, fps: 60)
        public var supportedByMac: Bool {
            (500_000...50_000_000).contains(bitrate) && (fps == 30 || fps == 60)
        }
    }

    public struct VideoConfig: Equatable, Sendable {
        public let generation: UInt32
        public let codec: Codec
        public let width: UInt16
        public let height: UInt16
        public let parameterSets: [Data]

        public init(generation: UInt32, codec: Codec, width: UInt16, height: UInt16, parameterSets: [Data]) {
            self.generation = generation
            self.codec = codec
            self.width = width
            self.height = height
            self.parameterSets = parameterSets
        }
    }

    public struct FrameRef: Equatable, Sendable {
        public let generation: UInt32
        public let sequence: UInt32
        public init(generation: UInt32, sequence: UInt32) {
            self.generation = generation
            self.sequence = sequence
        }
    }

    public enum InputKind: String, Sendable { case key, button, scroll, releaseAll, text }

    public struct Input: Sendable {
        public let kind: InputKind
        public let key: UInt16?
        public let down: Bool?
        public let button: UInt8?
        public let pointer: Pointer?
        public let dx: Int16?
        public let clicks: UInt8?
        public let dy: Int16?
        public let text: String?

        public init(_ kind: InputKind, key: UInt16? = nil, down: Bool? = nil,
                    button: UInt8? = nil, pointer: Pointer? = nil, dx: Int16? = nil, dy: Int16? = nil, clicks: UInt8? = nil, text: String? = nil) {
            self.kind = kind
            self.key = key
            self.down = down
            self.button = button
            self.pointer = pointer
            self.dx = dx
            self.clicks = clicks
            self.dy = dy
            self.text = text
        }
    }

    public struct Control: Sendable {
        public let type: Message
        public let body: Data
        public func decode<T: ControlPayload>(_ type: T.Type) throws -> T {
            guard T.controlTypes.contains(self.type) else { throw Error.badMessage }
            return try T(protobuf: T.Protobuf(serializedBytes: body))
        }
    }

    public static func control<T: ControlPayload>(_ type: Message, _ payload: T) throws -> Data {
        guard T.controlTypes.contains(type) else { throw Error.badMessage }
        let body = try payload.protobuf().serializedData()
        guard body.count <= maximumControlBytes else { throw Error.badLength }
        var result = Data([UInt8(type.rawValue)])
        result.appendInteger(UInt32(body.count))
        result.append(body)
        return result
    }

    public struct ControlReader {
        private var buffer = Data()
        public init() {}

        public mutating func receive(_ data: Data) throws -> [Control] {
            guard data.count <= maximumControlBytes + 5 else { throw Error.badLength }
            buffer.append(data)
            var records: [Control] = []
            var offset = 0
            let bytes = Bytes(buffer)
            while bytes.count - offset >= 5 {
                guard let type = Message(rawValue: Int(bytes.byte(at: offset))),
                      type != .unspecified else { throw Error.badMessage }
                if case .UNRECOGNIZED = type { throw Error.badMessage }
                let length: UInt32 = bytes.integer(at: offset + 1)
                guard length <= UInt32(maximumControlBytes) else { throw Error.badLength }
                let end = offset + 5 + Int(length)
                guard end <= bytes.count else { break }
                records.append(Control(type: type, body: bytes.slice(offset + 5..<end)))
                offset = end
            }
            if offset > 0 { buffer = bytes.slice(offset..<bytes.count) }
            return records
        }

        public var hasPartialRecord: Bool { !buffer.isEmpty }
    }
}

struct Bytes {
    let data: Data
    init(_ data: Data) { self.data = data }
    var count: Int { data.count }

    func byte(at offset: Int) -> UInt8 { data[data.startIndex + offset] }
    func slice(_ range: Range<Int>) -> Data {
        data.subdata(in: data.startIndex + range.lowerBound..<data.startIndex + range.upperBound)
    }

    func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ integer: T) {
        var bigEndian = integer.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}
