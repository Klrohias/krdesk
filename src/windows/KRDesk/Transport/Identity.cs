using System.IO;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

namespace KRDesk.Transport;

internal sealed class DeviceStore(string directory)
{
    internal static DeviceStore ForUser() => new(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "com.klrotech.krdesk"));

    internal X509Certificate2 LoadIdentity()
    {
        var encoded = LoadSecret("device-p256-v1");
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        if (encoded is not null)
        {
            try { key.ImportPkcs8PrivateKey(encoded, out _); }
            finally { CryptographicOperations.ZeroMemory(encoded); }
        }
        else
        {
            var exported = key.ExportPkcs8PrivateKey();
            try { SaveSecret("device-p256-v1", exported); }
            finally { CryptographicOperations.ZeroMemory(exported); }
        }
        var request = new CertificateRequest("CN=krdesk", key, HashAlgorithmName.SHA256);
        request.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature, true));
        return request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(2));
    }

    internal byte[]? LoadSecret(string name) => Read(name) is { } data ? ProtectedData.Unprotect(data, null, DataProtectionScope.CurrentUser) : null;
    internal void SaveSecret(string name, byte[] value) => Save(name, ProtectedData.Protect(value, null, DataProtectionScope.CurrentUser));
    internal string? LoadPin(Endpoint endpoint) => Read(PinFile(endpoint)) is { } data ? Encoding.ASCII.GetString(data) : null;
    internal void Remember(Endpoint endpoint, DevicePin pin) => Save(PinFile(endpoint), Encoding.ASCII.GetBytes(pin.Stored));
    internal void Forget(Endpoint endpoint) => File.Delete(Path.Combine(directory, PinFile(endpoint)));

    private static string PinFile(Endpoint endpoint) => "pin-" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(endpoint.ToString())));
    private byte[]? Read(string name)
    {
        try { return File.ReadAllBytes(Path.Combine(directory, name)); }
        catch (FileNotFoundException) { return null; }
        catch (DirectoryNotFoundException) { return null; }
    }

    private void Save(string name, byte[] data)
    {
        Directory.CreateDirectory(directory);
        var target = Path.Combine(directory, name);
        var temporary = Path.Combine(directory, Guid.NewGuid().ToString("N"));
        try
        {
            File.WriteAllBytes(temporary, data);
            File.Move(temporary, target, overwrite: true);
        }
        finally { File.Delete(temporary); }
    }
}

internal readonly record struct Endpoint(string Host, ushort Port)
{
    internal static Endpoint Parse(string host, string port)
    {
        host = host.Trim().TrimStart('[').TrimEnd(']');
        if (Uri.CheckHostName(host) == UriHostNameType.Unknown || !ushort.TryParse(port, out var number) || number == 0)
            throw new ArgumentException("请输入有效的主机地址和 UDP 端口。");
        if (System.Net.IPAddress.TryParse(host, out var address)) host = address.ToString();
        else host = new System.Globalization.IdnMapping().GetAscii(host.TrimEnd('.')).ToLowerInvariant();
        return new(host, number);
    }

    public override string ToString() => Host.Contains(':') ? $"[{Host}]:{Port}" : $"{Host}:{Port}";
}

internal sealed class DevicePin
{
    private const string Prefix = "krdesk:v1:";
    private readonly byte[] hash;
    private DevicePin(byte[] hash) => this.hash = hash;

    internal static DevicePin From(X509Certificate2 certificate)
    {
        using var key = certificate.GetECDsaPublicKey();
        if (key is null || key.ExportParameters(false).Curve.Oid.Value != "1.2.840.10045.3.1.7")
            throw new CryptographicException("设备证书须使用 ECDSA P-256。");
        return new(SHA256.HashData(key.ExportSubjectPublicKeyInfo()));
    }

    internal static DevicePin Parse(string value)
    {
        if (value.Length != Prefix.Length + 43 || !value.StartsWith(Prefix, StringComparison.Ordinal)) throw InvalidPin();
        try
        {
            var pin = new DevicePin(Convert.FromBase64String(value[Prefix.Length..].Replace('-', '+').Replace('_', '/') + "="));
            if (pin.Stored != value) throw InvalidPin();
            return pin;
        }
        catch (FormatException) { throw InvalidPin(); }
    }

    internal bool Matches(DevicePin other) => CryptographicOperations.FixedTimeEquals(hash, other.hash);
    internal string Stored => Prefix + Convert.ToBase64String(hash).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    internal string Display => string.Join('\n', Enumerable.Range(0, 2).Select(row =>
        string.Join(' ', Enumerable.Range(0, 8).Select(i => Convert.ToHexString(hash.AsSpan(row * 16 + i * 2, 2))))));
    private static CryptographicException InvalidPin() => new("保存的设备指纹无效。请核验设备后重新建立信任。");
}
