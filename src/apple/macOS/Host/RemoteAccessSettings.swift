import Foundation

struct RemoteAccessSettings: Codable {
    enum Mode: String, CaseIterable, Codable {
        case ipAndID, ip, id

        var title: String {
            switch self {
            case .ipAndID: "IP + ID"
            case .ip: "IP"
            case .id: "ID"
            }
        }
    }

    var assistanceEnabled: Bool
    var mode: Mode
    var sameAccountEnabled: Bool

    func assistanceMode(cloudSignedIn: Bool) -> Mode {
        cloudSignedIn ? mode : .ip
    }

    private struct PreviousAccess: Decodable {
        enum CloudAccess: String, Decodable { case disabled, sameAccount, assistance }
        let direct: Bool
        let assistance: Bool?
        let sameAccount: Bool?
        let cloud: CloudAccess?
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        if let data = defaults.data(forKey: "incomingAccess") {
            let decoder = JSONDecoder()
            if let saved = try? decoder.decode(Self.self, from: data) { return saved }
            if let previous = try? decoder.decode(PreviousAccess.self, from: data) {
                let usesID = previous.assistance ?? (previous.cloud == .assistance)
                let sameAccount = previous.sameAccount ?? (previous.cloud == .sameAccount || previous.cloud == .assistance)
                let mode: Mode = usesID ? (previous.direct ? .ipAndID : .id) : .ip
                return Self(assistanceEnabled: previous.direct || usesID, mode: mode, sameAccountEnabled: sameAccount)
            }
        }
        return Self(assistanceEnabled: defaults.bool(forKey: "hostEnabled"), mode: .ip,
                    sameAccountEnabled: defaults.bool(forKey: "cloud.hosting"))
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "incomingAccess") }
    }
}
