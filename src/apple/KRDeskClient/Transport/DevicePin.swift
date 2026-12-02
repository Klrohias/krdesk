import CryptoKit
import Foundation
import Security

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
