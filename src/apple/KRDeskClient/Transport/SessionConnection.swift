import Foundation
import KRDeskCore

protocol SessionConnection: AnyObject, Sendable {
    var queue: DispatchQueue { get }
    var admissionSource: String { get }
    var ready: (() -> Void)? { get set }
    var control: ((Wire.Control) -> Void)? { get set }
    var video: ((Wire.Fragment, Int, UInt64) -> Void)? { get set }
    var audio: ((Wire.AudioPacket, UInt64) -> Void)? { get set }
    var pointer: ((Wire.Pointer, UInt64) -> Void)? { get set }
    var recovery: ((Wire.VideoFrame) -> Void)? { get set }
    var closed: ((Error?) -> Void)? { get set }

    func start()
    func stop(gracefully: Bool)
    func send<T: Wire.ControlPayload>(_ type: Wire.Message, _ value: T)
    func sendVideo(_ frame: Wire.VideoFrame, fec: Bool, rejected: @escaping @Sendable () -> Void) -> Bool
    func sendAudio(_ audio: Wire.AudioPacket)
    func sendPointer(_ pointer: Wire.Pointer)
    func sendRecovery(_ frame: Wire.VideoFrame)
    func finishRecovery()
    func registerServices(_ handlers: [KRService_Service: ServiceHandler])
    func openService(_ service: KRService_Service) async throws -> ServiceStream
}

extension SessionConnection {
    func stop() { stop(gracefully: false) }
}

protocol DeviceIdentityProbe: AnyObject {
    func start(completion: @escaping @Sendable (Result<DevicePin, Error>) -> Void)
    func cancel()
}

protocol ViewerConnectionProvider {
    func probe(host: String, port: UInt16) throws -> any DeviceIdentityProbe
    func connect(host: String, port: UInt16, pin: DevicePin) throws -> any SessionConnection
}
