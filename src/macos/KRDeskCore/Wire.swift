import Foundation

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

    public enum Message: UInt8, Sendable {
        case hello = 1, welcome, authenticate, authResult, settings, settingsResult
        case videoConfig, keyframeRequest, keyframeAck, input, status, ping, pong, close
    }

    public enum Codec: String, Codable, Sendable, CaseIterable { case h264, hevc }
    public enum Desktop: String, Codable, Sendable { case available, unavailable }
    public enum Result: String, Codable, Sendable {
        case accepted, invalidCode, throttled, busy, unavailable, unsupported, invalidSettings
    }

    public struct Settings: Codable, Equatable, Sendable {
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

    public struct Hello: Codable, Sendable {
        public let codecs: [Codec]
        public let settings: Settings
        public let features: [String]

        public init(codecs: [Codec], settings: Settings, features: [String]) {
            self.codecs = codecs
            self.settings = settings
            self.features = features
        }
    }

    public struct Welcome: Codable, Sendable {
        public let codec: Codec
        public let desktop: Desktop
        public let features: [String]

        public init(codec: Codec, desktop: Desktop, features: [String]) {
            self.codec = codec
            self.desktop = desktop
            self.features = features
        }
    }

    public struct Authentication: Codable, Sendable {
        public let code: String
        public init(code: String) { self.code = code }
    }

    public struct Reply: Codable, Sendable {
        public let result: Result
        public let settings: Settings?
        public init(_ result: Result, settings: Settings? = nil) {
            self.result = result
            self.settings = settings
        }
    }

    public struct VideoConfig: Codable, Equatable, Sendable {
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

    public struct FrameRef: Codable, Equatable, Sendable {
        public let generation: UInt32
        public let sequence: UInt32
        public init(generation: UInt32, sequence: UInt32) {
            self.generation = generation
            self.sequence = sequence
        }
    }

    public struct Status: Codable, Sendable {
        public let desktop: Desktop
        public init(_ desktop: Desktop) { self.desktop = desktop }
    }

    public struct Clock: Codable, Sendable {
        public let sequence: UInt32
        public init(_ sequence: UInt32) { self.sequence = sequence }
    }

    public struct Empty: Codable, Sendable { public init() {} }

    public enum InputKind: String, Codable, Sendable { case key, button, scroll, releaseAll }

    public struct Input: Codable, Sendable {
        public let kind: InputKind
        public let key: UInt16?
        public let down: Bool?
        public let button: UInt8?
        public let pointer: Pointer?
        public let dx: Int16?
        public let clicks: UInt8?
        public let dy: Int16?

        public init(_ kind: InputKind, key: UInt16? = nil, down: Bool? = nil,
                    button: UInt8? = nil, pointer: Pointer? = nil, dx: Int16? = nil, dy: Int16? = nil, clicks: UInt8? = nil) {
            self.kind = kind
            self.key = key
            self.down = down
            self.button = button
            self.pointer = pointer
            self.dx = dx
            self.clicks = clicks
            self.dy = dy
        }
    }

    public struct Pointer: Codable, Sendable {
        public let sequence: UInt32
        public let x: UInt16
        public let y: UInt16

        public init(sequence: UInt32, x: UInt16, y: UInt16) {
            self.sequence = sequence
            self.x = x
            self.y = y
        }

        public var datagram: Data {
            var data = Data([4])
            data.appendInteger(sequence)
            data.appendInteger(x)
            data.appendInteger(y)
            return data
        }

        public init(datagram: Data) throws {
            let bytes = Bytes(datagram)
            guard bytes.count == 9, bytes.byte(at: 0) == 4 else { throw Error.badLength }
            sequence = bytes.integer(at: 1)
            x = bytes.integer(at: 5)
            y = bytes.integer(at: 7)
        }
    }

    public struct Control: Sendable {
        public let type: Message
        public let body: Data
        public func decode<T: Decodable>(_ type: T.Type) throws -> T {
            try JSONDecoder().decode(type, from: body)
        }
    }

    public static func control<T: Encodable>(_ type: Message, _ payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(payload)
        guard body.count <= maximumControlBytes else { throw Error.badLength }
        var result = Data([type.rawValue])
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
                guard let type = Message(rawValue: bytes.byte(at: offset)) else { throw Error.badMessage }
                let length: UInt32 = bytes.integer(at: offset + 1)
                guard (2...UInt32(maximumControlBytes)).contains(length) else { throw Error.badLength }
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
