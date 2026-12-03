import Foundation

struct P2PInvitation: Decodable, Sendable {
    let id: UUID
    let sourceId: UUID
    let targetId: UUID
    let state: String
    let offer: P2PDescription
    let answer: P2PDescription?
}

struct CloudSignaling: Sendable, Equatable {
    let endpoint: URL
    let token: String
    let installation: UUID

    private struct Binding: Encodable { let installation_id: String }
    private struct Configuration: Decodable { let stunUrls: [String] }
    private struct Invitations: Decodable { let connections: [P2PInvitation] }
    private struct Offer: Encodable { let target_id: String; let offer: P2PDescription }
    private struct Answer: Encodable { let accept: Bool; let answer: P2PDescription? }

    var loopback: Bool {
        let host = endpoint.host() ?? ""
        let candidate = UDPCandidate(host: host, port: 1)
        return host == "localhost" || host == "::1" || host == "[::1]" || (candidate.usable && candidate.loopback)
    }

    private var api: CloudAPI { CloudAPI(base: endpoint) }

    func bind() async throws {
        _ = try await api.request("p2p/device", method: "PUT", token: token,
                                  body: JSONEncoder().encode(Binding(installation_id: installation.uuidString.lowercased())))
    }

    func stun() async throws -> [String] {
        let config: Configuration = try await api.decode("p2p/config", token: token)
        return config.stunUrls
    }

    func presence(online: Bool) async throws {
        _ = try await api.request("p2p/presence", method: online ? "PUT" : "DELETE", token: token)
    }

    func pending() async throws -> [P2PInvitation] {
        let result: Invitations = try await api.decode("p2p/connections", token: token)
        return result.connections
    }

    func offer(to device: UUID, description: P2PDescription) async throws -> P2PInvitation {
        try await api.decode("p2p/connections", method: "POST", token: token,
                             body: JSONEncoder().encode(Offer(target_id: device.uuidString.lowercased(), offer: description)))
    }

    func answer(_ id: UUID, description: P2PDescription?) async throws {
        _ = try await api.request(path(id) + "/answer", method: "PUT", token: token,
                                  body: JSONEncoder().encode(Answer(accept: description != nil, answer: description)))
    }

    func current(_ id: UUID) async throws -> P2PInvitation { try await api.decode(path(id), token: token) }
    func cancel(_ id: UUID) async throws { _ = try await api.request(path(id), method: "DELETE", token: token) }
    func consume(_ id: UUID) async throws { _ = try await api.request(path(id) + "/consume", method: "PUT", token: token) }
    private func path(_ id: UUID) -> String { "p2p/connections/\(id.uuidString.lowercased())" }
}
