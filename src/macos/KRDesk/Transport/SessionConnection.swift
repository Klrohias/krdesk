import Foundation
import KRDeskCore

/// Application channels over a verified transport. Access callbacks on `queue` after starting.
protocol SessionConnection: AnyObject, Sendable {
    var queue: DispatchQueue { get }
    /// Stable across attempts from the same source. Used by host access-code throttling.
    var admissionSource: String { get }
    var ready: (() -> Void)? { get set }
    var control: ((Wire.Control) -> Void)? { get set }
    var video: ((Wire.Fragment, Int, UInt64) -> Void)? { get set }
    var audio: ((Wire.AudioPacket, UInt64) -> Void)? { get set }
    var pointer: ((Wire.Pointer, UInt64) -> Void)? { get set }
    var recovery: ((Wire.VideoFrame) -> Void)? { get set }
    var closed: ((Error?) -> Void)? { get set }

    func start()
    func stop(after seconds: Double)
    func send<T: Wire.ControlPayload>(_ type: Wire.Message, _ value: T)
    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool
    func sendAudio(_ audio: Wire.AudioPacket)
    func sendPointer(_ pointer: Wire.Pointer)
    func sendRecovery(_ frame: Wire.VideoFrame)
    func finishRecovery()
}

extension SessionConnection {
    func stop() { stop(after: 0) }
}

protocol DeviceIdentityProbe: AnyObject {
    func start(completion: @escaping @Sendable (Result<DevicePin, Error>) -> Void)
    func cancel()
}

protocol ViewerConnectionProvider {
    func probe(host: String, port: UInt16) throws -> any DeviceIdentityProbe
    func connect(host: String, port: UInt16, pin: DevicePin) throws -> any SessionConnection
}

protocol IncomingConnections: AnyObject {
    func stop()
}

enum IncomingConnectionState: Sendable {
    case ready, waiting(Error), failed(Error)
}
