import Foundation

public struct CodeGate {
    public enum Mode: String, CaseIterable, Sendable {
        case temporary, fixed, either
        public var usesTemporary: Bool { self != .fixed }
        public var usesFixed: Bool { self != .temporary }
    }

    public private(set) var temporaryCode: String
    public var mode: Mode
    private var active = false
    private var failures: [String: [UInt64]] = [:]
    private var total: [UInt64] = []

    public init(mode: Mode) {
        self.mode = mode
        temporaryCode = Self.newCode()
    }

    public static func validFixedCode(_ code: String) -> Bool {
        (8...64).contains(code.utf8.count) && !code.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public mutating func rotate() {
        var next = Self.newCode()
        while next == temporaryCode { next = Self.newCode() }
        temporaryCode = next
    }

    public mutating func admit(
        _ code: String, source: String, nowSeconds: UInt64, desktopAvailable: Bool,
        matchesFixed: (String) -> Bool
    ) -> Wire.Result {
        let cutoff = nowSeconds >= 60 ? nowSeconds - 60 : nil
        if let cutoff {
            total.removeAll { $0 <= cutoff }
            failures = failures.compactMapValues {
                let recent = $0.filter { $0 > cutoff }
                return recent.isEmpty ? nil : recent
            }
        }
        guard total.count < 30, failures[source, default: []].count < 5 else { return .throttled }
        let temporary = mode.usesTemporary && Self.equal(code, temporaryCode)
        let fixed = mode.usesFixed && Self.validFixedCode(code) && !temporary && matchesFixed(code)
        guard temporary || fixed else {
            total.append(nowSeconds)
            failures[source, default: []].append(nowSeconds)
            return .invalidCode
        }
        guard !active else { return .busy }
        guard desktopAvailable else { return .unavailable }
        active = true
        if mode.usesTemporary { rotate() }
        return .accepted
    }

    public mutating func endSession() { active = false }

    private static func newCode() -> String {
        String(format: "%08d", Int.random(in: 0...99_999_999))
    }

    private static func equal(_ candidate: String, _ expected: String) -> Bool {
        let lhs = Array(candidate.utf8)
        let rhs = Array(expected.utf8)
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
