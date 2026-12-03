import Foundation
import Observation

@MainActor @Observable
final class CloudModel {
    private struct DeviceSnapshot: Codable {
        let username: String
        let devices: [CloudDevice]
    }

    private(set) var enabled: Bool
    private(set) var address: String
    private(set) var session: CloudSession?
    private(set) var loading = false
    private(set) var error: String?
    private var deviceList: [CloudDevice]?
    private var refreshingDevices = false

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var request: Task<Void, Never>?
    private let installation: UUID

    var available: Bool { enabled && endpoint != nil }
    var isMutating: Bool { loading && !refreshingDevices }
    var devices: [CloudDevice] { deviceList ?? [] }
    var hasDeviceList: Bool { deviceList != nil }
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
        refreshingDevices = false
        session = nil
        deviceList = nil
        error = nil
        guard available, let endpoint else { return }
        do {
            guard let data = try SecretStore.read(key(for: endpoint)) else { return }
            let saved = try JSONDecoder().decode(CloudSession.self, from: data)
            if let expiration = saved.expiration, expiration > .now {
                activate(saved, endpoint: endpoint)
                refresh()
            } else {
                try clearSession(endpoint: endpoint)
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
            let local = try await api.register(installation: self.installation, name: name.isEmpty ? "Mac" : name, token: signedIn.accessToken)
            try Task.checkCancellation()
            try SecretStore.write(JSONEncoder().encode(signedIn), account: self.key(for: api.base))
            self.activate(signedIn, endpoint: api.base)
            self.updateDevices([local] + self.devices.filter { $0.installationId != self.installation }, endpoint: api.base, session: signedIn)
            try await self.loadDevices(api, session: signedIn)
        }
    }

    func refresh() {
        guard let session else { return }
        perform(refreshingDevices: true) { api in try await self.loadDevices(api, session: session) }
    }

    func logout() {
        guard let session else { return }
        perform { api in
            try await api.unregister(installation: self.installation, token: session.accessToken)
            try Task.checkCancellation()
            if let devices = self.deviceList {
                self.updateDevices(devices.filter { $0.installationId != self.installation }, endpoint: api.base, session: session)
            }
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
            if var devices = self.deviceList, let index = devices.firstIndex(where: { $0.id == updated.id }) {
                devices[index] = updated.preservingPresence(from: devices[index])
                self.updateDevices(devices, endpoint: api.base, session: session)
            }
        }
    }

    func delete(_ device: CloudDevice) {
        guard let session else { return }
        perform { api in
            try await api.delete(device: device.id, token: session.accessToken)
            try Task.checkCancellation()
            if let devices = self.deviceList {
                self.updateDevices(devices.filter { $0.id != device.id }, endpoint: api.base, session: session)
            }
        }
    }

    private func activate(_ session: CloudSession, endpoint: URL) {
        self.session = session
        guard let data = defaults.data(forKey: devicesKey(for: endpoint)),
              let snapshot = try? JSONDecoder().decode(DeviceSnapshot.self, from: data),
              snapshot.username == session.account.username else { return }
        deviceList = snapshot.devices.map(\.registration)
    }

    private func loadDevices(_ api: CloudAPI, session: CloudSession) async throws {
        do {
            let result = try await api.devices(token: session.accessToken)
            try Task.checkCancellation()
            updateDevices(result, endpoint: api.base, session: session)
        } catch {
            if !Task.isCancelled { deviceList = deviceList?.map(\.registration) }
            throw error
        }
    }

    private func updateDevices(_ devices: [CloudDevice], endpoint: URL, session: CloudSession) {
        let registrations = devices.map(\.registration)
        let previousRegistrations = deviceList?.map(\.registration)
        if deviceList != devices { deviceList = devices }
        guard previousRegistrations != registrations else { return }
        let snapshot = DeviceSnapshot(username: session.account.username, devices: registrations)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: devicesKey(for: endpoint))
        }
    }

    private func clearSession(endpoint: URL) throws {
        session = nil
        deviceList = nil
        defaults.removeObject(forKey: devicesKey(for: endpoint))
        try SecretStore.remove(key(for: endpoint))
    }

    private func key(for endpoint: URL) -> String { "cloud-session-v1:\(endpoint.absoluteString)" }
    private func devicesKey(for endpoint: URL) -> String { "cloud-devices-v1:\(endpoint.absoluteString)" }

    private func perform(refreshingDevices: Bool = false, _ operation: @escaping @MainActor (CloudAPI) async throws -> Void) {
        guard available, let endpoint else { return }
        if loading {
            guard self.refreshingDevices, !refreshingDevices else { return }
            request?.cancel()
        }
        self.refreshingDevices = refreshingDevices
        loading = true
        error = nil
        request = Task {
            defer {
                if !Task.isCancelled {
                    loading = false
                    self.refreshingDevices = false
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
