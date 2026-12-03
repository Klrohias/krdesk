import Foundation

struct CloudSession: Codable {
    struct Account: Codable { let username: String }

    let accessToken: String
    let expiresAt: String
    let account: Account

    var expiration: Date? {
        (try? Date(expiresAt, strategy: .iso8601)) ??
            (try? Date(expiresAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

struct CloudDevice: Codable, Equatable, Identifiable {
    let id: UUID
    let installationId: UUID
    let publicId: String?
    let name: String
    let platform: String
    private var p2pAvailable: Bool?
    private var p2pOnline: Bool?
    var isOnline: Bool? { p2pOnline ?? p2pAvailable }
    var supportsHosting: Bool { platform == "macos" || platform == "windows" }
    var canConnect: Bool { supportsHosting && p2pAvailable == true }

    var registration: Self {
        var device = self
        device.p2pAvailable = nil
        device.p2pOnline = nil
        return device
    }

    func preservingPresence(from previous: Self) -> Self {
        var device = self
        device.p2pAvailable = previous.p2pAvailable
        device.p2pOnline = previous.p2pOnline
        return device
    }
}

struct CloudAPI {
    struct Failure: LocalizedError {
        let status: Int
        let code: String?

        var errorDescription: String? {
            switch code {
            case "invalid_credentials": "用户名或密码错误。"
            case "invalid_credentials_format": "请检查用户名和密码格式。"
            case "unauthorized": "登录已失效，请重新登录。"
            case "rate_limited": "操作过于频繁，请稍后重试。"
            case "invalid_device_name": "设备名称须包含 1 至 80 个字符。"
            case "host_unavailable": "设备当前无法通过云平台接入，请检查设备 ID 和对方的接入设置。"
            case "invalid_target": "不能连接本机。"
            case "p2p_busy": "已有连接尝试正在进行，请稍后重试。"
            default: "云平台请求失败（HTTP \(status)）。"
            }
        }
    }

    private struct Credentials: Encodable {
        let username: String
        let password: String
    }
    private struct Registration: Encodable {
        let name: String
        let platform = "macos"
        let preserve_name = true
    }
    private struct DeviceName: Encodable { let name: String }
    private struct DeviceList: Decodable { let devices: [CloudDevice] }
    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable { let code: String }
        let error: Detail
    }

    let base: URL

    static func endpoint(_ input: String) -> URL? {
        guard var parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (scheme == "http" && isLocalHost(host)) else { return nil }
        parts.scheme = scheme
        parts.host = host
        if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        if !parts.path.hasSuffix("/api/v1") { parts.path += "/api/v1" }
        return parts.url?.standardized
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host == "[::1]" || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { part -> UInt8? in
            guard let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        guard parts.count == 4, bytes.count == 4 else { return false }
        return bytes[0] == 127 || bytes[0] == 10 ||
            (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }

    func login(username: String, password: String) async throws -> CloudSession {
        try await decode("sessions", method: "POST", body: JSONEncoder().encode(Credentials(username: username, password: password)))
    }

    func devices(token: String) async throws -> [CloudDevice] {
        let list: DeviceList = try await decode("devices", token: token)
        return list.devices
    }

    func logout(token: String) async throws {
        _ = try await request("sessions/current", method: "DELETE", token: token)
    }

    func register(installation: UUID, name: String, token: String) async throws -> CloudDevice {
        let body = try JSONEncoder().encode(Registration(name: name))
        return try await decode(installationPath(installation), method: "PUT", token: token, body: body)
    }

    func unregister(installation: UUID, token: String) async throws {
        _ = try await request(installationPath(installation), method: "DELETE", token: token)
    }

    func rename(device: UUID, name: String, token: String) async throws -> CloudDevice {
        try await decode("\(devicePath(device))/name", method: "PUT", token: token,
                         body: JSONEncoder().encode(DeviceName(name: name)))
    }

    func delete(device: UUID, token: String) async throws {
        _ = try await request(devicePath(device), method: "DELETE", token: token)
    }

    private func devicePath(_ device: UUID) -> String {
        "devices/\(device.uuidString.lowercased())"
    }

    private func installationPath(_ installation: UUID) -> String {
        "devices/installations/\(installation.uuidString.lowercased())"
    }

    func decode<T: Decodable>(_ path: String, method: String = "GET", token: String? = nil,
                              body: Data? = nil, query: [URLQueryItem] = []) async throws -> T {
        let data = try await request(path, method: method, token: token, body: body, query: query)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    func request(_ path: String, method: String, token: String?, body: Data? = nil, query: [URLQueryItem] = []) async throws -> Data {
        var url = base.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await Self.http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else {
            let detail = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
            throw Failure(status: response.statusCode, code: detail?.error.code)
        }
        return data
    }

    private static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
