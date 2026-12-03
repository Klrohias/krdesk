using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace KRDesk.Protocol;

internal enum CodeMode { Temporary, Fixed, Either }

internal sealed class AccessCodes(CodeMode mode, byte[]? verifier)
{
    private readonly Lock gate = new();
    private readonly List<(string Source, ulong Time)> failures = [];
    private string temporary = NewCode();
    private bool occupied;

    internal string Temporary { get { lock (gate) return temporary; } }

    internal Result Authenticate(string code, string source, bool available)
    {
        lock (gate)
        {
            var now = Records.Now;
            failures.RemoveAll(item => now - item.Time >= 60_000_000);
            if (failures.Count >= 30 || failures.Count(item => item.Source == source) >= 5) return Result.Throttled;
            var bytes = Encoding.UTF8.GetBytes(code);
            try
            {
                bool match = mode != CodeMode.Fixed &&
                    CryptographicOperations.FixedTimeEquals(bytes, Encoding.ASCII.GetBytes(temporary));
                if (!match && mode != CodeMode.Temporary && verifier is { Length: 48 } && ValidFixed(code))
                {
                    Span<byte> hash = stackalloc byte[32];
                    Rfc2898DeriveBytes.Pbkdf2(bytes, verifier.AsSpan(0, 16), hash, 200_000, HashAlgorithmName.SHA256);
                    match = CryptographicOperations.FixedTimeEquals(hash, verifier.AsSpan(16));
                    CryptographicOperations.ZeroMemory(hash);
                }
                if (!match)
                {
                    failures.Add((source, now));
                    return Result.InvalidCode;
                }
                if (occupied) return Result.Busy;
                if (!available) return Result.Unavailable;
                occupied = true;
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

    internal void Release() { lock (gate) occupied = false; }

    internal static byte[] MakeVerifier(string code)
    {
        if (!ValidFixed(code)) throw new ArgumentException("固定验证码须为 8–64 个 UTF-8 字节，且不能包含控制字符。");
        var value = new byte[48];
        RandomNumberGenerator.Fill(value.AsSpan(0, 16));
        Rfc2898DeriveBytes.Pbkdf2(code.AsSpan(), value.AsSpan(0, 16), value.AsSpan(16), 200_000, HashAlgorithmName.SHA256);
        return value;
    }

    private static bool ValidFixed(string code) => Encoding.UTF8.GetByteCount(code) is >= 8 and <= 64 &&
        !code.EnumerateRunes().Any(value => Rune.GetUnicodeCategory(value) == UnicodeCategory.Control);

    private static string NewCode() => RandomNumberGenerator.GetInt32(100_000_000).ToString("D8", CultureInfo.InvariantCulture);
}
