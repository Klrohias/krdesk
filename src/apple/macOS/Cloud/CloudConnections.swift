import CryptoKit
import Foundation
import KRDeskCore
import Observation

@MainActor @Observable
final class CloudConnections {
    enum AccessMode: CaseIterable {
        case ipAndID, ip, id

        var title: String {
            switch self {
            case .ipAndID: "IP + ID"
            case .ip: "仅 IP"
            case .id: "仅 ID"
            }
        }
    }

    private struct IncomingAccess: Codable {
        private struct PreviousAccess: Decodable {
            enum CloudAccess: String, Decodable { case disabled, sameAccount, assistance }
            let direct: Bool
            let cloud: CloudAccess
        }

        var direct: Bool
        var sameAccount: Bool
        var assistance: Bool

        static func load() -> Self {
            let defaults = UserDefaults.standard
            if let data = defaults.data(forKey: "incomingAccess") {
                let decoder = JSONDecoder()
                if let saved = try? decoder.decode(Self.self, from: data) { return saved }
                if let previous = try? decoder.decode(PreviousAccess.self, from: data) {
                    return Self(direct: previous.direct, sameAccount: previous.cloud != .disabled,
                                assistance: previous.cloud == .assistance)
                }
            }
            return Self(direct: defaults.bool(forKey: "hostEnabled"),
                        sameAccount: defaults.bool(forKey: "cloud.hosting"), assistance: false)
        }

        func save() {
            if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "incomingAccess") }
        }
    }

    private var access = IncomingAccess.load()
    var directEnabled: Bool { access.direct }
    var sameAccountEnabled: Bool { access.sameAccount }
    private var announcedAccess: CloudSignaling.HostAccess?
    private(set) var connecting = false
    private(set) var viewerDeviceID: UUID?
    private(set) var viewerError: String?
    private(set) var hostError: String?
    private let cloud: CloudModel
    private let host: HostController
    private let client: ClientController
    private var context: CloudSignaling?

    var accessMode: AccessMode {
        if access.assistance { return directEnabled ? .ipAndID : .id }
        return .ip
    }
    var canUseDeviceID: Bool { cloud.signaling != nil && cloud.localDevice?.publicId != nil }
    var idEnabled: Bool { canUseDeviceID && access.assistance }
    var idOnline: Bool { idEnabled && announcedAccess?.assistance == true }
    var sameAccountOnline: Bool { cloud.signaling != nil && sameAccountEnabled && announcedAccess?.sameAccount == true }

    private var hostAccess: CloudSignaling.HostAccess {
        CloudSignaling.HostAccess(sameAccount: sameAccountEnabled, assistance: idEnabled)
    }

    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var hostTask: Task<Void, Never>?
    @ObservationIgnored private var hostShutdown: Task<Void, Never>?
    @ObservationIgnored private var incoming: Task<Void, Never>?
    @ObservationIgnored private var incomingInvitation: P2PInvitation?
    @ObservationIgnored private var outgoing: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    init(cloud: CloudModel, host: HostController, client: ClientController) {
        self.cloud = cloud
        self.host = host
        self.client = client
    }

    func start() {
        guard monitor == nil else { return }
        restoreDirectAccess()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                self?.reconcile()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func restoreDirectAccess() {
        if directEnabled { host.start() }
    }

    func setDirectAccess(_ enabled: Bool) {
        access.direct = enabled
        access.save()
        if enabled { host.start() } else { host.stop() }
    }

    func setSameAccountAccess(_ enabled: Bool) {
        access.sameAccount = enabled
        access.save()
        if !enabled { revokeCloudAccess(assistance: false) }
        reconcile()
    }

    func setAccessMode(_ mode: AccessMode) {
        guard mode == .ip || canUseDeviceID else { return }
        access.assistance = mode != .ip
        setDirectAccess(mode != .id)
        if !access.assistance { revokeCloudAccess(assistance: true) }
        reconcile()
    }

    private func revokeCloudAccess(assistance: Bool) {
        if incomingInvitation?.isAssistance == assistance { cancelIncoming() }
        host.stopCloud(assistance: assistance)
    }

    func shutdown() {
        monitor?.cancel()
        monitor = nil
        stopHosting()
        cancelOutgoing()
        client.disconnectCloud()
    }

    func cancelOutgoing() {
        generation = UUID()
        outgoing?.cancel()
        outgoing = nil
        connecting = false
    }

    func connect(_ device: CloudDevice, openViewer: @escaping @MainActor () -> Void) {
        guard let api = cloud.signaling, device.canConnect, cloud.localDevice?.id != device.id,
              !connecting, !client.connecting, !client.canShowViewer else { return }
        connecting = true
        viewerDeviceID = device.id
        viewerError = nil
        let generation = UUID()
        self.generation = generation
        outgoing = Task {
            defer {
                if generation == self.generation { connecting = false; outgoing = nil }
            }
            do {
                let (link, authentication) = try await makeViewerLink(to: .registered(device.id), api: api)
                if client.connectCloud(link, authentication: authentication) {
                    openViewer()
                } else {
                    viewerError = client.error.isEmpty ? "已有远程连接正在使用。" : client.error
                }
            } catch {
                if !Task.isCancelled { viewerError = error.localizedDescription }
            }
        }
    }

    func connect(deviceID: String) throws -> Bool {
        guard deviceID.utf8.count == 9, deviceID.first != "0", deviceID.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw P2PFailure("请输入 9 位设备 ID。")
        }
        guard let api = cloud.signaling else { throw P2PFailure("请先登录支持直连的云平台。") }
        guard cloud.localDevice?.publicId != nil else { throw P2PFailure("本机尚未取得设备 ID，请刷新设备列表并确认云平台已升级。") }
        guard cloud.localDevice?.publicId != deviceID else { throw P2PFailure("不能连接本机。") }
        guard !connecting else { throw P2PFailure("已有连接尝试正在进行。") }
        return client.connectAssistance(deviceID: deviceID, endpoint: api.endpoint) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.makeViewerLink(to: .assistance(deviceID), api: api)
        }
    }

    private func makeViewerLink(to target: CloudSignaling.Target, api: CloudSignaling) async throws -> (any SessionConnection, Wire.Authentication) {
        guard cloud.signaling == api else { throw P2PFailure("云平台登录已变更，请重新连接。") }
        try await api.bind()
        let socket = try P2PSocket()
        let password = Self.secret()
        let local = try await socket.gather(stun: api.stun(), allowLoopback: api.loopback)
        let offer = try await api.offer(to: target, description: P2PDescription(password: password, candidates: local, pin: nil))
        var prepared = false
        defer { if !prepared { Task { try? await api.cancel(offer.id) } } }
        guard offer.isAssistance == target.isAssistance else { throw P2PFailure("云平台返回了不匹配的验证方式。") }
        let answer = try await waitForAnswer(offer.id, api: api)
        guard let text = answer.pin, let pin = DevicePin(storageValue: "krdesk:v1:" + text) else {
            throw P2PFailure("云平台返回的远程设备身份无效。")
        }
        let checks = P2PChecks(id: offer.id, offer: password, answer: answer.password)
        let remote = try await checks.probe(socket, candidates: answer.candidates, host: false, allowLoopback: api.loopback)
        try Task.checkCancellation()
        guard cloud.signaling == api else { throw P2PFailure("云平台登录已变更，请重新连接。") }
        let bridge = try P2PBridge(socket: socket, remote: remote, hostPort: nil, checks: checks)
        let link = try QUICLink(host: "127.0.0.1", port: bridge.port, pin: pin, maximumUDPPayload: P2PBridge.maximumUDPPayload)
        link.transportCleanup = { bridge.stop() }
        var authentication = Wire.Authentication()
        authentication.cloudSession = offer.id.uuidString.lowercased()
        authentication.cloudProof = checks.authorization
        prepared = true
        return (link, authentication)
    }

    private func reconcile() {
        let current = cloud.signaling
        if context != current {
            stopHosting()
            if context != nil {
                cancelOutgoing()
                client.disconnectCloud()
            }
            context = current
        }
        let access = hostAccess
        if access.enabled, current != nil { host.refreshPermissions() }
        guard access.enabled, let api = current, host.desktop == .available else {
            if hostTask != nil { stopHosting(unavailable: access.enabled && current != nil) }
            return
        }
        if hostTask == nil {
            let previous = hostShutdown
            hostTask = Task {
                await previous?.value
                if !Task.isCancelled { await hostLoop(api) }
            }
        }
    }

    private func stopHosting(unavailable: Bool = false) {
        if let hostTask {
            hostTask.cancel()
            hostShutdown = hostTask
        }
        hostTask = nil
        cancelIncoming()
        host.stopCloud(unavailable: unavailable)
        announcedAccess = nil
        hostError = nil
    }

    private func cancelIncoming() {
        incoming?.cancel()
        incoming = nil
        incomingInvitation = nil
    }

    private func hostLoop(_ api: CloudSignaling) async {
        var lastPresence: ContinuousClock.Instant?
        var stun: [String]?
        while !Task.isCancelled {
            do {
                if stun == nil {
                    try await api.bind()
                    stun = try await api.stun()
                }
                let access = hostAccess
                guard access.enabled else { stopHosting(); break }
                if announcedAccess != access || (lastPresence.map { $0.duration(to: .now) >= .seconds(10) } ?? true) {
                    try await api.announce(access)
                    try Task.checkCancellation()
                    announcedAccess = access
                    lastPresence = .now
                }
                let invitations = try await api.pending(includeAssistance: access.assistance)
                try Task.checkCancellation()
                hostError = nil
                for invitation in invitations {
                    try Task.checkCancellation()
                    if invitation.id == incomingInvitation?.id { continue }
                    if !hostAccess.permits(invitation) || incoming != nil || host.connected {
                        try? await api.answer(invitation, description: nil)
                    } else if let stun {
                        incomingInvitation = invitation
                        incoming = Task { await accept(invitation, api: api, stun: stun) }
                    }
                }
                try await Task.sleep(for: .seconds(2))
            } catch {
                guard !Task.isCancelled else { break }
                if let failure = error as? CloudAPI.Failure, [401, 403, 404].contains(failure.status) {
                    host.stopCloud()
                }
                hostError = error.localizedDescription
                announcedAccess = nil
                stun = nil
                lastPresence = nil
                try? await Task.sleep(for: .seconds(3))
            }
        }
        await Task { try? await api.withdraw() }.value
    }

    private func accept(_ invitation: P2PInvitation, api: CloudSignaling, stun: [String]) async {
        defer {
            if !Task.isCancelled, incomingInvitation?.id == invitation.id {
                incoming = nil
                incomingInvitation = nil
            }
        }
        let attempt = IncomingCloudPath()
        var admitted = false
        defer { if !admitted { attempt.stop() } }
        do {
            let identity = try DeviceIdentity.make(P256.Signing.PrivateKey())
            let socket = try P2PSocket()
            let password = Self.secret()
            let candidates = try await socket.gather(stun: stun, allowLoopback: api.loopback)
            let checks = P2PChecks(id: invitation.id, offer: invitation.offer.password, answer: password)
            let pin = String(identity.pin.storageValue.dropFirst("krdesk:v1:".count))
            try attempt.listen(identity: identity)
            let port = try await attempt.waitForPort()
            try await api.answer(invitation, description: P2PDescription(password: password, candidates: candidates, pin: pin))
            let remote = try await checks.probe(socket, candidates: invitation.offer.candidates, host: true, allowLoopback: api.loopback)
            attempt.bridge = try P2PBridge(socket: socket, remote: remote, hostPort: port, checks: checks)
            let link = try await attempt.waitForConnection()
            try await api.consume(invitation.id)
            try Task.checkCancellation()
            guard cloud.signaling == api, hostAccess.permits(invitation), host.desktop == .available else { link.stop(); return }
            guard let quic = link as? QUICLink else { link.stop(); throw P2PFailure("无法创建云平台 QUIC 会话。") }
            attempt.link = nil
            quic.transportCleanup = { Task { @MainActor in attempt.stop() } }
            let authorization = CloudAdmission(invitation: invitation.id.uuidString.lowercased(), proof: checks.authorization,
                                               codeSource: invitation.isAssistance ? "cloud:\(invitation.sourceId.uuidString)" : nil,
                                               permitted: { [weak self] in
                guard let self, self.cloud.signaling == api else { return false }
                return self.hostAccess.permits(invitation)
            })
            host.accept(quic, cloud: authorization)
            admitted = true
        } catch {
            if !Task.isCancelled {
                hostError = error.localizedDescription
                try? await api.cancel(invitation.id)
            }
        }
    }

    private func waitForAnswer(_ id: UUID, api: CloudSignaling) async throws -> P2PDescription {
        let deadline = ContinuousClock.now + .seconds(29)
        while ContinuousClock.now < deadline {
            let invitation = try await api.current(id)
            switch invitation.state {
            case "accepted":
                if let answer = invitation.answer { return answer }
                throw P2PFailure("云平台返回了无效的连接应答。")
            case "pending": try await Task.sleep(for: .seconds(2))
            default: throw P2PFailure("远程设备当前无法接入。")
            }
        }
        throw P2PFailure("等待远程设备应答超时。")
    }

    private static func secret() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
private final class IncomingCloudPath {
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
