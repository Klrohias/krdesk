import Foundation

struct P2PInvitation: Decodable, Sendable {
    let id: UUID
    let sourceId: UUID
    let targetId: UUID
    let state: String
    let offer: P2PDescription
    let answer: P2PDescription?
    private let requiresCode: Bool?
    var isAssistance: Bool { requiresCode == true }
}

struct CloudSignaling: Sendable, Equatable {
    struct HostAccess: Encodable, Equatable, Sendable {
        let sameAccount: Bool
        let assistance: Bool

        var enabled: Bool { sameAccount || assistance }

        func permits(_ invitation: P2PInvitation) -> Bool {
            invitation.isAssistance ? assistance : sameAccount
        }

        private enum CodingKeys: String, CodingKey {
            case sameAccount = "allow_same_account"
            case assistance = "allow_assistance"
        }
    }

    enum Target: Sendable {
        case registered(UUID), assistance(String)

        var isAssistance: Bool {
            if case .assistance = self { return true }
            return false
        }
    }

    let endpoint: URL
    let token: String
    let installation: UUID

    private struct Binding: Encodable { let installation_id: String }
    private struct Configuration: Decodable { let stunUrls: [String] }
    private struct Invitations: Decodable { let connections: [P2PInvitation] }
    private struct Offer: Encodable {
        let target_id: String?
        let target_public_id: String?
        let offer: P2PDescription
    }
    private struct Answer: Encodable {
        let accept: Bool
        let answer: P2PDescription?
        let requires_code: Bool
    }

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

    func announce(_ access: HostAccess) async throws {
        _ = try await api.request("p2p/presence", method: "PUT", token: token, body: JSONEncoder().encode(access))
    }

    func withdraw() async throws {
        _ = try await api.request("p2p/presence", method: "DELETE", token: token)
    }

    func pending(includeAssistance: Bool) async throws -> [P2PInvitation] {
        let result: Invitations = try await api.decode("p2p/connections", token: token,
                                                      query: includeAssistance ? [URLQueryItem(name: "include_assistance", value: "true")] : [])
        return result.connections
    }

    func offer(to target: Target, description: P2PDescription) async throws -> P2PInvitation {
        let offer: Offer = switch target {
        case .registered(let id): Offer(target_id: id.uuidString.lowercased(), target_public_id: nil, offer: description)
        case .assistance(let id): Offer(target_id: nil, target_public_id: id, offer: description)
        }
        return try await api.decode("p2p/connections", method: "POST", token: token,
                                    body: JSONEncoder().encode(offer))
    }

    func answer(_ invitation: P2PInvitation, description: P2PDescription?) async throws {
        _ = try await api.request(path(invitation.id) + "/answer", method: "PUT", token: token,
                                  body: JSONEncoder().encode(Answer(accept: description != nil, answer: description,
                                                                  requires_code: invitation.isAssistance)))
    }

    func current(_ id: UUID) async throws -> P2PInvitation { try await api.decode(path(id), token: token) }
    func cancel(_ id: UUID) async throws { _ = try await api.request(path(id), method: "DELETE", token: token) }
    func consume(_ id: UUID) async throws { _ = try await api.request(path(id) + "/consume", method: "PUT", token: token) }
    private func path(_ id: UUID) -> String { "p2p/connections/\(id.uuidString.lowercased())" }
}
