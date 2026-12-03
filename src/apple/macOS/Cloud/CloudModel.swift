import Foundation
import Observation

@MainActor @Observable
final class CloudModel {
    private(set) var enabled: Bool
    private(set) var address: String
    private(set) var session: CloudSession?
    private(set) var devices: [CloudDevice] = []
    private(set) var loading = false
    private(set) var error: String?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var request: Task<Void, Never>?
    private let installation: UUID

    var available: Bool { enabled && endpoint != nil }
    var localDevice: CloudDevice? { devices.first { $0.installationId == installation } }
    var signaling: CloudSignaling? {
        guard available, let endpoint, let session, let expiration = session.expiration, expiration > .now else { return nil }
        let signaling = CloudSignaling(endpoint: endpoint, token: session.accessToken, installation: installation)
        return endpoint.scheme == "https" || signaling.loopback ? signaling : nil
    }

    private var endpoint: URL? { CloudAPI.endpoint(address) }

    init() {
        enabled = defaults.bool(forKey: "cloud.enabled")
        address = defaults.string(forKey: "cloud.address") ?? ""
        if let value = defaults.string(forKey: "cloud.installation"), let id = UUID(uuidString: value) {
            installation = id
        } else {
            installation = UUID()
            defaults.set(installation.uuidString, forKey: "cloud.installation")
        }
    }

    func configure(enabled: Bool, address: String) {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self.enabled != enabled || self.address != value else { return }
        self.enabled = enabled
        self.address = value
        defaults.set(enabled, forKey: "cloud.enabled")
        defaults.set(value, forKey: "cloud.address")
        restore()
    }

    func restore() {
        request?.cancel()
        request = nil
        loading = false
        session = nil
        devices = []
        error = nil
        guard available, let endpoint else { return }
        do {
            guard let data = try SecretStore.read(key(for: endpoint)) else { return }
            let saved = try JSONDecoder().decode(CloudSession.self, from: data)
            if let expiration = saved.expiration, expiration > .now {
                session = saved
                refresh()
            } else {
                try SecretStore.remove(key(for: endpoint))
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func login(username: String, password: String) {
        guard session == nil else { return }
        let hostName = (Host.current().localizedName ?? "").unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
        let name = String(String.UnicodeScalarView(hostName.prefix(80))).trimmingCharacters(in: .whitespacesAndNewlines)
        perform { api in
            let signedIn = try await api.login(username: username, password: password)
            try Task.checkCancellation()
            guard let expiration = signedIn.expiration, expiration > .now else { throw URLError(.badServerResponse) }
            try await api.register(installation: self.installation, name: name.isEmpty ? "Mac" : name, token: signedIn.accessToken)
            try Task.checkCancellation()
            try SecretStore.write(JSONEncoder().encode(signedIn), account: self.key(for: api.base))
            self.session = signedIn
            try await self.loadDevices(api, token: signedIn.accessToken)
        }
    }

    func refresh() {
        guard let session else { return }
        perform { api in try await self.loadDevices(api, token: session.accessToken) }
    }

    func logout() {
        guard let session else { return }
        perform { api in
            try await api.unregister(installation: self.installation, token: session.accessToken)
            try Task.checkCancellation()
            self.devices.removeAll { $0.installationId == self.installation }
            try await api.logout(token: session.accessToken)
            try Task.checkCancellation()
            try self.clearSession(endpoint: api.base)
        }
    }

    func rename(_ device: CloudDevice, to name: String) {
        guard let session else { return }
        perform { api in
            let updated = try await api.rename(device: device.id, name: name, token: session.accessToken)
            try Task.checkCancellation()
            if let index = self.devices.firstIndex(where: { $0.id == updated.id }) {
                self.devices[index] = updated
            }
        }
    }

    private func loadDevices(_ api: CloudAPI, token: String) async throws {
        let result = try await api.devices(token: token)
        try Task.checkCancellation()
        devices = result
    }

    private func clearSession(endpoint: URL) throws {
        session = nil
        devices = []
        try SecretStore.remove(key(for: endpoint))
    }

    private func key(for endpoint: URL) -> String { "cloud-session-v1:\(endpoint.absoluteString)" }

    private func perform(_ operation: @escaping @MainActor (CloudAPI) async throws -> Void) {
        guard available, let endpoint, !loading else { return }
        loading = true
        error = nil
        request = Task {
            defer {
                if !Task.isCancelled {
                    loading = false
                    request = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await operation(CloudAPI(base: endpoint))
            } catch {
                guard !Task.isCancelled else { return }
                if let failure = error as? CloudAPI.Failure, failure.status == 401, session != nil {
                    do { try clearSession(endpoint: endpoint) }
                    catch { self.error = error.localizedDescription; return }
                }
                self.error = error.localizedDescription
            }
        }
    }
}
