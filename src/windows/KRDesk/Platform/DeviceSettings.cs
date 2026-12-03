using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using KRDesk.Network;

namespace KRDesk.Platform;

internal sealed record RecentDevice(string Host, int Port, DateTimeOffset ConnectedAt)
{
    public override string ToString() => new Address(Host, Port).ToString();
}

internal sealed class DeviceSettings
{
    private readonly string folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "com.klrotech.krdesk");
    private readonly Dictionary<string, string> trusted;
    internal List<RecentDevice> Recent { get; }

    internal DeviceSettings()
    {
        trusted = ReadJson<Dictionary<string, string>>("trusted-v2.json") ?? [];
        Recent = ReadJson<List<RecentDevice>>("recent-v2.json") ?? [];
    }

    internal X509Certificate2 Identity()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        if (ReadProtected("device-p256-v1") is { } saved)
        {
            try { key.ImportPkcs8PrivateKey(saved, out _); }
            finally { CryptographicOperations.ZeroMemory(saved); }
        }
        else
        {
            var secret = key.ExportPkcs8PrivateKey();
            try { WriteProtected("device-p256-v1", secret); }
            finally { CryptographicOperations.ZeroMemory(secret); }
        }
        var certificate = new CertificateRequest("CN=krdesk", key, HashAlgorithmName.SHA256);
        certificate.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature, true));
        return certificate.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(2));
    }

    internal string? Pin(Address address)
    {
        var id = address.ToString();
        if (trusted.TryGetValue(id, out var pin)) return pin;
        // Import previous releases' endpoint pins without relaxing verification.
        string legacy = "pin-" + Convert.ToHexString(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(id)));
        var bytes = Read(legacy);
        if (bytes is null) return null;
        var value = System.Text.Encoding.ASCII.GetString(bytes);
        if (!value.StartsWith("krdesk:v1:", StringComparison.Ordinal)) throw new IOException("已保存的设备指纹无效。");
        return Convert.ToHexString(Convert.FromBase64String(value[10..].Replace('-', '+').Replace('_', '/') + "="));
    }

    internal void Remember(Address address, string pin, bool connected)
    {
        var id = address.ToString();
        trusted[id] = pin;
        Save("trusted-v2.json", JsonSerializer.SerializeToUtf8Bytes(trusted));
        if (!connected) return;
        Recent.RemoveAll(item => item.ToString() == id);
        Recent.Insert(0, new(address.Host, address.Port, DateTimeOffset.Now));
        if (Recent.Count > 40) Recent.RemoveAt(40);
        Save("recent-v2.json", JsonSerializer.SerializeToUtf8Bytes(Recent));
    }

    internal void Forget(Address address)
    {
        var id = address.ToString();
        trusted.Remove(id);
        Recent.RemoveAll(item => item.ToString() == id);
        File.Delete(Path.Combine(folder, "pin-" + Convert.ToHexString(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(id)))));
        Save("trusted-v2.json", JsonSerializer.SerializeToUtf8Bytes(trusted));
        Save("recent-v2.json", JsonSerializer.SerializeToUtf8Bytes(Recent));
    }

    internal Settings Quality => ReadJson<Settings>("quality.json") is { } quality && Records.Valid(quality)
        ? quality : new() { Bitrate = 8_000_000, Fps = 60 };

    internal void SaveQuality(Settings value) => Save("quality.json", JsonSerializer.SerializeToUtf8Bytes(value));

    internal byte[]? ReadProtected(string name) => Read(name) is { } bytes ?
        ProtectedData.Unprotect(bytes, null, DataProtectionScope.CurrentUser) : null;

    internal void WriteProtected(string name, byte[] bytes) =>
        Save(name, ProtectedData.Protect(bytes, null, DataProtectionScope.CurrentUser));

    internal void WriteJson<T>(string name, T value) => Save(name, JsonSerializer.SerializeToUtf8Bytes(value));

    internal void Remove(string name) => File.Delete(Path.Combine(folder, name));

    internal T? ReadJson<T>(string name) where T : class
    {
        try { return Read(name) is { } bytes ? JsonSerializer.Deserialize<T>(bytes) : null; }
        catch (JsonException) { return null; }
    }

    private byte[]? Read(string name)
    {
        var path = Path.Combine(folder, name);
        return File.Exists(path) ? File.ReadAllBytes(path) : null;
    }

    private void Save(string name, byte[] bytes)
    {
        Directory.CreateDirectory(folder);
        string temporary = Path.Combine(folder, Guid.NewGuid().ToString("N"));
        try
        {
            File.WriteAllBytes(temporary, bytes);
            File.Move(temporary, Path.Combine(folder, name), overwrite: true);
        }
        finally { File.Delete(temporary); }
    }
}
