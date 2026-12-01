import CommonCrypto
import CryptoKit
import Foundation
import Security

enum IdentityError: LocalizedError {
    case keychain(OSStatus), certificate, derivation, invalidCode

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error (\(status))."
        case .certificate: "Could not create the device identity."
        case .derivation: "Could not verify the fixed code."
        case .invalidCode: "固定验证码须为 8 至 64 个 UTF-8 字节，且不能包含控制字符。"
        }
    }
}

enum SecretStore {
    private static let service = "com.krdesk.desktop"

    static func read(_ account: String) throws -> Data? {
        var query = attributes(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess else { throw IdentityError.keychain(result) }
        return item as? Data
    }

    static func write(_ data: Data, account: String) throws {
        let query = attributes(for: account)
        let value = [kSecValueData as String: data]
        let update = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw IdentityError.keychain(update) }
        let result = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        guard result == errSecSuccess else { throw IdentityError.keychain(result) }
    }

    private static func attributes(for account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

struct FixedCode {
    private let record: Data
    private static let account = "fixed-code-v1"
    private static let saltLength = 16
    private static let digestLength = 32
    private static let rounds: UInt32 = 200_000

    static func load() throws -> FixedCode? {
        guard let record = try SecretStore.read(account) else { return nil }
        guard record.count == saltLength + digestLength else { throw IdentityError.derivation }
        return FixedCode(record: record)
    }

    static func save(_ code: String) throws -> FixedCode {
        var salt = Data(count: saltLength)
        let random = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltLength, $0.baseAddress!) }
        guard random == errSecSuccess else { throw IdentityError.derivation }
        let record = try salt + derive(code, salt: salt)
        try SecretStore.write(record, account: account)
        return FixedCode(record: record)
    }

    func matches(_ candidate: String) -> Bool {
        guard let digest = try? Self.derive(candidate, salt: record.prefix(Self.saltLength)) else { return false }
        return zip(record.suffix(Self.digestLength), digest).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func derive(_ code: String, salt: Data) throws -> Data {
        let password = Data(code.utf8)
        var digest = Data(count: digestLength)
        let status = digest.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { saltBytes in
                password.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.bindMemory(to: Int8.self).baseAddress, password.count,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                         output.bindMemory(to: UInt8.self).baseAddress, digestLength)
                }
            }
        }
        guard status == kCCSuccess else { throw IdentityError.derivation }
        return digest
    }
}

struct DevicePin: Equatable, Sendable {
    private static let prefix = "krdesk:v1:"
    let digest: Data

    init(publicKey: P256.Signing.PublicKey) {
        digest = Data(SHA256.hash(data: publicKey.derRepresentation))
    }

    init?(storageValue: String) {
        let text = storageValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(Self.prefix) else { return nil }
        let encoded = String(text.dropFirst(Self.prefix.count))
        guard encoded.count == 43,
              let bytes = Data(base64Encoded: encoded.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="), bytes.count == 32 else { return nil }
        digest = bytes
        guard self.storageValue == text else { return nil }
    }

    var storageValue: String {
        Self.prefix + digest.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(trust: SecTrust) {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              let key = SecCertificateCopyKey(leaf),
              let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let publicKey = try? P256.Signing.PublicKey(x963Representation: bytes) else { return nil }
        self.init(publicKey: publicKey)
    }

    var fingerprint: String {
        let groups = stride(from: 0, to: digest.count, by: 2).map { offset in
            String(format: "%02X%02X", Int(digest[offset]), Int(digest[offset + 1]))
        }
        return groups.prefix(8).joined(separator: " ") + "\n" + groups.dropFirst(8).joined(separator: " ")
    }
}

struct DeviceIdentity {
    let identity: SecIdentity
    let pin: DevicePin

    static func load() throws -> DeviceIdentity {
        let account = "device-p256-v1"
        let key: P256.Signing.PrivateKey
        if let data = try SecretStore.read(account) {
            key = try P256.Signing.PrivateKey(rawRepresentation: data)
        } else {
            key = P256.Signing.PrivateKey()
            try SecretStore.write(key.rawRepresentation, account: account)
        }
        return try make(key)
    }

    static func make(_ key: P256.Signing.PrivateKey) throws -> DeviceIdentity {
        let certificateData = try SelfSignedCertificate.make(key)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        guard let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, attributes as CFDictionary, nil),
              let cert = SecCertificateCreateWithData(nil, certificateData as CFData),
              let identity = SecIdentityCreate(nil, cert, privateKey) else { throw IdentityError.certificate }
        return DeviceIdentity(identity: identity, pin: DevicePin(publicKey: key.publicKey))
    }
}

// A single self-signed TLS server certificate profile. CryptoKit signs the TBSCertificate.
private enum SelfSignedCertificate {
    static func make(_ key: P256.Signing.PrivateKey) throws -> Data {
        let algorithm = sequence(field(0x06, Data([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])))
        let name = sequence(field(0x31, sequence(field(0x06, Data([0x55, 0x04, 0x03])),
                                                  field(0x0c, Data("krdesk".utf8)))))
        let now = Date()
        let validity = sequence(time(now.addingTimeInterval(-86_400)), time(now.addingTimeInterval(31_536_000)))
        var serial = Data(SHA256.hash(data: key.publicKey.derRepresentation).prefix(16))
        serial[0] = (serial[0] & 0x3f) | 0x40
        let version = field(0xa0, field(0x02, Data([2])))
        let tbs = sequence(version, field(0x02, serial), algorithm, name, validity, name, key.publicKey.derRepresentation)
        let signature = try key.signature(for: tbs).derRepresentation
        return sequence(tbs, algorithm, field(0x03, Data([0]) + signature))
    }

    private static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        let value = formatter.string(from: date)
        if value.hasPrefix("20"), value < "20500000000000Z" {
            return field(0x17, Data(value.dropFirst(2).utf8))
        }
        return field(0x18, Data(value.utf8))
    }

    private static func sequence(_ fields: Data...) -> Data {
        field(0x30, fields.reduce(into: Data()) { $0.append($1) })
    }

    private static func field(_ tag: UInt8, _ bytes: Data) -> Data {
        var encoded = Data([tag])
        if bytes.count < 128 {
            encoded.append(UInt8(bytes.count))
        } else if bytes.count <= 255 {
            encoded.append(contentsOf: [0x81, UInt8(bytes.count)])
        } else {
            encoded.append(contentsOf: [0x82, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)])
        }
        encoded.append(bytes)
        return encoded
    }
}
