import Foundation
import SwiftProtobuf

extension Wire {
    public protocol ControlPayload: Sendable {
        associatedtype Protobuf: SwiftProtobuf.Message
        static var controlTypes: [Wire.Message] { get }
        init(protobuf: Protobuf) throws
        func protobuf() throws -> Protobuf
        func validateControl() throws
    }
}

extension Wire.Settings: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.settings]

    public init(protobuf: KRDesktop_Settings) throws {
        try self.init(bitrate: protobuf.bitrate, fps: narrow(protobuf.fps))
    }

    public func protobuf() -> KRDesktop_Settings {
        .with {
            $0.bitrate = bitrate
            $0.fps = UInt32(fps)
        }
    }
}

extension Wire.ControlPayload {
    public func validateControl() throws {}
}

extension Wire.ControlPayload where Self: SwiftProtobuf.Message, Protobuf == Self {
    public init(protobuf: Self) throws {
        self = protobuf
        try validateControl()
    }

    public func protobuf() throws -> Self {
        try validateControl()
        return self
    }
}

extension KRControl_Hello: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.hello]

    public init(codecs: [Wire.Codec], settings: Wire.Settings, features: [String]) {
        self.init()
        self.codecs = codecs
        self.settings = settings.protobuf()
        self.features = features
    }

    public func requestedSettings() throws -> Wire.Settings {
        guard hasSettings else { throw Wire.Error.badMessage }
        return try .init(protobuf: settings)
    }

    public func validateControl() throws {
        if primaryService == .unspecified || primaryService == .desktop { _ = try requestedSettings() }
    }
}

extension KRControl_Welcome: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.welcome]

    public init(codec: Wire.Codec, desktop: Wire.Desktop, features: [String]) {
        self.init()
        self.codec = codec
        self.desktop = desktop
        self.features = features
    }

    public func validateControl() throws {
        if primaryService == .unspecified || primaryService == .desktop {
            guard codec == .h264 || codec == .hevc else { throw Wire.Error.unsupported }
            try desktop.validateControl()
        }
    }
}

extension KRControl_Authentication: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.authenticate]
    public init(code: String) {
        self.init()
        self.code = code
    }
}

extension KRControl_Reply: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.authResult, .settingsResult]

    public init(_ result: Wire.Result, settings: Wire.Settings? = nil) {
        self.init()
        self.result = result
        if let settings { self.settings = settings.protobuf() }
    }

    public func appliedSettings() throws -> Wire.Settings? {
        try hasSettings ? .init(protobuf: settings) : nil
    }

    public func validateControl() throws {
        guard result != .unspecified else { throw Wire.Error.badMessage }
        if case .UNRECOGNIZED = result { throw Wire.Error.badMessage }
        _ = try appliedSettings()
    }
}

extension Wire.VideoConfig: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.videoConfig]

    public init(protobuf: KRDesktop_VideoConfig) throws {
        guard protobuf.codec == .h264 || protobuf.codec == .hevc else { throw Wire.Error.unsupported }
        guard protobuf.width > 0, protobuf.height > 0 else { throw Wire.Error.badMessage }
        self.init(generation: protobuf.generation, codec: protobuf.codec, width: try narrow(protobuf.width),
                  height: try narrow(protobuf.height), parameterSets: protobuf.parameterSets)
    }

    public func protobuf() -> KRDesktop_VideoConfig {
        .with {
            $0.generation = generation
            $0.codec = codec
            $0.width = UInt32(width)
            $0.height = UInt32(height)
            $0.parameterSets = parameterSets
        }
    }
}

extension Wire.FrameRef: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.keyframeAck]

    public init(protobuf: KRDesktop_FrameRef) {
        self.init(generation: protobuf.generation, sequence: protobuf.sequence)
    }

    public func protobuf() -> KRDesktop_FrameRef {
        .with {
            $0.generation = generation
            $0.sequence = sequence
        }
    }
}

extension KRDesktop_Status: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.status]
    public init(_ desktop: Wire.Desktop) {
        self.init()
        self.desktop = desktop
    }
    public func validateControl() throws { try desktop.validateControl() }
}

extension KRControl_Clock: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.ping, .pong]
    public init(_ sequence: UInt32) {
        self.init()
        self.sequence = sequence
    }
}

extension KRService_Empty: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.keyframeRequest, .close]
}

extension Wire.Input: Wire.ControlPayload {
    public static let controlTypes: [Wire.Message] = [.input]

    public init(protobuf: KRDesktop_Input) throws {
        switch protobuf.event {
        case .key(let event) where event.hasDown:
            self.init(.key, key: try narrow(event.usage), down: event.down)
        case .button(let event) where event.hasDown && event.hasPointer && event.button <= 2:
            self.init(.button, down: event.down, button: UInt8(event.button), pointer: try .init(protobuf: event.pointer),
                      clicks: event.hasClicks ? try narrow(event.clicks) : nil)
        case .scroll(let event) where event.hasPointer:
            self.init(.scroll, pointer: try .init(protobuf: event.pointer), dx: try narrow(event.dx), dy: try narrow(event.dy))
        case .releaseAll:
            self.init(.releaseAll)
        case .text(let text) where (1...900).contains(text.utf8.count):
            self.init(.text, text: text)
        default:
            throw Wire.Error.badMessage
        }
    }

    public func protobuf() throws -> KRDesktop_Input {
        switch kind {
        case .key:
            guard let key, let down else { throw Wire.Error.badMessage }
            return .with {
                $0.key = .with { event in
                    event.usage = UInt32(key)
                    event.down = down
                }
            }
        case .button:
            guard let button, button <= 2, let down, let pointer else { throw Wire.Error.badMessage }
            return .with {
                $0.button = .with { event in
                    event.button = UInt32(button)
                    event.down = down
                    event.pointer = pointer.protobuf
                    if let clicks { event.clicks = UInt32(clicks) }
                }
            }
        case .scroll:
            guard let pointer, let dx, let dy else { throw Wire.Error.badMessage }
            return .with {
                $0.scroll = .with { event in
                    event.pointer = pointer.protobuf
                    event.dx = Int32(dx)
                    event.dy = Int32(dy)
                }
            }
        case .releaseAll:
            return .with { $0.releaseAll = .init() }
        case .text:
            guard let text, (1...900).contains(text.utf8.count) else { throw Wire.Error.badMessage }
            return .with { $0.text = text }
        }
    }
}

private extension Wire.Pointer {
    init(protobuf: KRDesktop_Pointer) throws {
        self.init(sequence: protobuf.sequence, x: try narrow(protobuf.x), y: try narrow(protobuf.y))
    }

    var protobuf: KRDesktop_Pointer {
        .with {
            $0.sequence = sequence
            $0.x = UInt32(x)
            $0.y = UInt32(y)
        }
    }
}

private extension Wire.Desktop {
    func validateControl() throws {
        guard self == .available || self == .unavailable else { throw Wire.Error.badMessage }
    }
}

private func narrow<Source: BinaryInteger, Value: FixedWidthInteger>(_ value: Source) throws -> Value {
    guard let converted = Value(exactly: value) else { throw Wire.Error.badMessage }
    return converted
}
