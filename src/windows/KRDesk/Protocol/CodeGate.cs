using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace KRDesk.Protocol;

internal enum CodeMode { Temporary, Fixed, Either }

internal sealed class CodeGate(CodeMode mode, byte[]? fixedVerifier)
{
    private const int Rounds = 200_000;
    private readonly Lock mutex = new();
    private readonly List<(string Source, long Time)> failures = [];
    private bool active;
    private string temporary = NewCode();

    internal string Temporary { get { lock (mutex) return temporary; } }

    internal Result Admit(string code, string source, long now, bool available)
    {
        lock (mutex)
        {
            failures.RemoveAll(failure => now - failure.Time >= 60);
            if (failures.Count >= 30 || failures.Count(failure => failure.Source == source) >= 5) return Result.Throttled;
            var bytes = Encoding.UTF8.GetBytes(code);
            try
            {
                var matches = mode != CodeMode.Fixed && CryptographicOperations.FixedTimeEquals(bytes, Encoding.ASCII.GetBytes(temporary));
                if (!matches && mode != CodeMode.Temporary && fixedVerifier is { Length: 48 } && IsFixedCode(code))
                {
                    Span<byte> digest = stackalloc byte[32];
                    Rfc2898DeriveBytes.Pbkdf2(bytes, fixedVerifier.AsSpan(0, 16), digest, Rounds, HashAlgorithmName.SHA256);
                    matches = CryptographicOperations.FixedTimeEquals(digest, fixedVerifier.AsSpan(16));
                    CryptographicOperations.ZeroMemory(digest);
                }
                if (!matches)
                {
                    failures.Add((source, now));
                    return Result.InvalidCode;
                }
                if (active) return Result.Busy;
                if (!available) return Result.Unavailable;
                active = true;
                if (mode != CodeMode.Fixed)
                {
                    string next;
                    do { next = NewCode(); } while (next == temporary);
                    temporary = next;
                }
                return Result.Accepted;
            }
            finally { CryptographicOperations.ZeroMemory(bytes); }
        }
    }

    internal void Release() { lock (mutex) active = false; }

    internal static bool IsFixedCode(string code) => Encoding.UTF8.GetByteCount(code) is >= 8 and <= 64 &&
        !code.EnumerateRunes().Any(rune => Rune.GetUnicodeCategory(rune) == UnicodeCategory.Control);

    internal static byte[] MakeVerifier(string code)
    {
        if (!IsFixedCode(code)) throw new ArgumentException("固定验证码须为 8–64 个 UTF-8 字节，且不能包含控制字符。");
        var record = new byte[48];
        RandomNumberGenerator.Fill(record.AsSpan(0, 16));
        var password = Encoding.UTF8.GetBytes(code);
        try { Rfc2898DeriveBytes.Pbkdf2(password, record.AsSpan(0, 16), record.AsSpan(16), Rounds, HashAlgorithmName.SHA256); }
        finally { CryptographicOperations.ZeroMemory(password); }
        return record;
    }

    private static string NewCode() => RandomNumberGenerator.GetInt32(100_000_000).ToString("D8", CultureInfo.InvariantCulture);
}
