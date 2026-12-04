import Foundation
import KRDeskCore

@MainActor
final class HostSession {
    let id = UUID()
    private let link: any SessionConnection
    private let cloud: CloudAdmission?
    var isCloud: Bool { cloud != nil }
    var isAssistance: Bool { cloud?.codeSource != nil }
    private weak var host: HostController?
    private var stage = Stage.hello
    private var capture: DesktopCapture?
    private var pendingCaptureAck: Wire.FrameRef?
    private var injector: InputInjector?
    private var codec = Wire.Codec.h264
    private var settings = Wire.Settings.initial
    private var fec = false
    private var textInput = false
    private var recoveryFollowup = false
    private var updating = false
    private var primaryService = KRService_Service.desktop
    private var negotiatedServices: Set<KRService_Service> = []
    var requiresDesktop: Bool { primaryService == .desktop }

    private enum Stage { case hello, code, active, closed }

    init(link: any SessionConnection, host: HostController, cloud: CloudAdmission? = nil) {
        self.link = link
        self.host = host
        self.cloud = cloud
    }

    func start() {
        let controlCapacity = DispatchSemaphore(value: 24)
        link.control = { [weak self, weak link] message in
            guard controlCapacity.wait(timeout: .now()) == .success else { link?.stop(); return }
            let address = link?.admissionSource ?? "unknown"
            DispatchQueue.main.async {
                defer { controlCapacity.signal() }
                self?.receive(message, address: address)
            }
        }
        var lastMovement: UInt64 = 0
        link.pointer = { [weak self] pointer, now in
            guard now - lastMovement >= 3_000 else { return }
            lastMovement = now
            DispatchQueue.main.async {
                guard let self, self.stage == .active, self.host?.desktop == .available else { return }
                self.injector?.move(pointer)
            }
        }
        link.closed = { [weak self] error in
            DispatchQueue.main.async { self?.terminate(error: error) }
        }
        link.start()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.stage == .hello || self.stage == .code else { return }
            self.terminate()
        }
    }

    func desktopUnavailable() {
        link.send(.status, Wire.Status(.unavailable))
        terminate(gracefully: true)
    }

    func disconnect() {
        guard stage != .closed else { return }
        link.send(.close, Wire.Empty())
        terminate(gracefully: true)
    }

    func terminate(error: Error? = nil, gracefully: Bool = false) {
        guard stage != .closed else { return }
        stage = .closed
        injector?.releaseAll()
        injector = nil
        capture?.stop()
        capture = nil
        link.stop(gracefully: gracefully)
        host?.ended(id, error: error)
    }

    private func receive(_ message: Wire.Control, address: String) {
        guard let host, stage != .closed else { return }
        do {
            switch (stage, message.type) {
            case (.hello, .hello):
                let hello = try message.decode(Wire.Hello.self)
                primaryService = hello.primaryService == .unspecified ? .desktop : hello.primaryService
                if host.sharedFolder != nil, primaryService == .files || hello.services.contains(.files) {
                    negotiatedServices.insert(.files)
                }
                if primaryService != .desktop, !negotiatedServices.contains(primaryService) {
                    link.send(.authResult, Wire.Reply(.unsupported))
                    terminate(gracefully: true)
                    return
                }
                if primaryService == .desktop {
                    let requested = try hello.requestedSettings()
                    guard requested.supportedByMac, let codec = host.negotiate(hello) else {
                        link.send(.authResult, Wire.Reply(requested.supportedByMac ? .unsupported : .invalidSettings))
                        terminate(gracefully: true)
                        return
                    }
                    self.codec = codec
                    settings = requested
                }
                fec = hello.features.contains("xor8")
                textInput = hello.features.contains("text-input")
                recoveryFollowup = hello.features.contains("recovery-followup")
                var features = fec ? ["xor8"] : []
                if textInput { features.append("text-input") }
                if recoveryFollowup { features.append("recovery-followup") }
                stage = .code
                var welcome = primaryService == .desktop
                    ? Wire.Welcome(codec: codec, desktop: host.desktop, features: features)
                    : Wire.Welcome()
                welcome.primaryService = hello.primaryService
                welcome.services = negotiatedServices.sorted { $0.rawValue < $1.rawValue }
                link.send(.welcome, welcome)
            case (.code, .authenticate):
                let auth = try message.decode(Wire.Authentication.self)
                var handlers: [KRService_Service: ServiceHandler] = [:]
                if negotiatedServices.contains(.files), let folder = host.sharedFolder {
                    handlers[.files] = SharedFiles(root: folder).serve
                }
                let result: Wire.Result
                if negotiatedServices.contains(.files), handlers[.files] == nil {
                    result = .unavailable
                } else if let cloud {
                    if !cloud.matches(auth) {
                        result = .invalidCode
                    } else if let source = cloud.codeSource {
                        result = host.admit(auth.code, from: source, for: id)
                    } else {
                        result = host.admitCloud(for: id)
                    }
                } else {
                    result = auth.cloudSession.isEmpty && auth.cloudProof.isEmpty
                        ? host.admit(auth.code, from: address, for: id) : .invalidCode
                }
                if result == .accepted { link.registerServices(handlers) }
                link.send(.authResult, Wire.Reply(result, settings: result == .accepted && primaryService == .desktop ? settings : nil))
                guard result == .accepted else { terminate(gracefully: true); return }
                stage = .active
                if primaryService == .desktop { startCapture() }
            case (.active, .settings) where primaryService == .desktop:
                update(try message.decode(Wire.Settings.self))
            case (.active, .keyframeRequest) where primaryService == .desktop:
                _ = try message.decode(Wire.Empty.self)
                capture?.requestKeyframe()
            case (.active, .keyframeAck) where primaryService == .desktop:
                let ref = try message.decode(Wire.FrameRef.self)
                if let capture { capture.acknowledge(ref) }
                else { pendingCaptureAck = ref }
            case (.active, .input) where primaryService == .desktop:
                guard message.body.count <= 1024 else { throw Wire.Error.badLength }
                let input = try message.decode(Wire.Input.self)
                guard input.kind != .text || textInput else { throw Wire.Error.unsupported }
                if host.desktop == .available { injector?.receive(input) }
            case (.active, .ping):
                link.send(.pong, try message.decode(Wire.Clock.self))
            case (_, .close):
                _ = try message.decode(Wire.Empty.self)
                terminate()
            default:
                throw Wire.Error.badMessage
            }
        } catch { terminate(error: stage == .active ? error : nil) }
    }

    private func startCapture() {
        let codec = codec
        let settings = settings
        let link = link
        let fec = fec
        let recoveryFollowup = recoveryFollowup
        Task { [weak self] in
            do {
                let capture = try await DesktopCapture.start(link: link, codec: codec, settings: settings,
                                                             fec: fec, recoveryFollowup: recoveryFollowup) {
                    [weak self] error in
                    DispatchQueue.main.async {
                        self?.link.send(.status, Wire.Status(.unavailable))
                        self?.terminate(error: error, gracefully: true)
                    }
                }
                guard let self, self.stage == .active, self.host?.desktop == .available else { capture.stop(); return }
                self.capture = capture
                // Capture can send its first frame before startCapture returns.
                if let ref = self.pendingCaptureAck {
                    self.pendingCaptureAck = nil
                    capture.acknowledge(ref)
                }
                self.injector = InputInjector(display: capture.displayID)
            } catch {
                self?.link.send(.status, Wire.Status(.unavailable))
                self?.terminate(error: error, gracefully: true)
            }
        }
    }

    private func update(_ requested: Wire.Settings) {
        guard requested.supportedByMac else { link.send(.settingsResult, Wire.Reply(.invalidSettings, settings: settings)); return }
        guard !updating, let capture else { link.send(.settingsResult, Wire.Reply(.busy, settings: settings)); return }
        if requested == settings { link.send(.settingsResult, Wire.Reply(.accepted, settings: settings)); return }
        updating = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.updating = false }
            do {
                try await capture.update(requested, codec: self.codec)
                guard self.stage == .active else { return }
                self.settings = requested
                self.link.send(.settingsResult, Wire.Reply(.accepted, settings: requested))
            } catch {
                self.link.send(.settingsResult, Wire.Reply(.invalidSettings, settings: self.settings))
            }
        }
    }
}

struct CloudAdmission: Sendable {
    let invitation: String
    let proof: String
    let codeSource: String?
    let permitted: @MainActor @Sendable () -> Bool

    @MainActor
    func matches(_ auth: Wire.Authentication) -> Bool {
        let expected = Array(proof.utf8)
        let supplied = Array(auth.cloudProof.utf8)
        return permitted() && (codeSource != nil || auth.code.isEmpty) && auth.cloudSession == invitation && expected.count == supplied.count &&
            zip(expected, supplied).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
