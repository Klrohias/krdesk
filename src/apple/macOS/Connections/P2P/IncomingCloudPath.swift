import Foundation

@MainActor
final class IncomingCloudPath {
    private var listener: QUICListener?
    private var ready = false
    private var failure: Error?
    private var seen = false
    var bridge: P2PBridge?
    var link: (any SessionConnection)?

    func listen(identity: DeviceIdentity) throws {
        listener = try QUICListener(port: 0, identity: identity, bindHost: "127.0.0.1",
                                    maximumUDPPayload: P2PBridge.maximumUDPPayload, accepted: { [weak self] link in
            DispatchQueue.main.async {
                guard let self, self.listener != nil, !self.seen else { link.stop(); return }
                self.seen = true
                self.link = link
            }
        }, state: { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready: self?.ready = true
                case .failed(let error): self?.failure = error
                case .waiting: break
                }
            }
        })
    }

    func waitForPort() async throws -> UInt16 {
        for _ in 0..<60 {
            if let failure { throw failure }
            if ready, let port = listener?.port, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw P2PFailure("本机 QUIC 监听启动超时。")
    }

    func waitForConnection() async throws -> any SessionConnection {
        for _ in 0..<160 {
            if let failure { throw failure }
            if let link { return link }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw P2PFailure("远程设备的 QUIC 握手超时。")
    }

    func stop() {
        listener?.stop()
        listener = nil
        bridge?.stop()
        bridge = nil
        link?.stop()
        link = nil
    }
}
