using System.Net;
using System.Net.Security;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Network;

internal readonly record struct Address(string Host, int Port)
{
    internal static Address Parse(string host, string port)
    {
        host = host.Trim();
        if (host.StartsWith('[') && host.EndsWith(']')) host = host[1..^1];
        if (Uri.CheckHostName(host) == UriHostNameType.Unknown || !int.TryParse(port, out int number) || number is < 1 or > 65535)
            throw new ArgumentException("请输入有效的地址和 UDP 端口。");
        return new(IPAddress.TryParse(host, out var ip) ? ip.ToString() : host.TrimEnd('.').ToLowerInvariant(), number);
    }

    public override string ToString() => Host.Contains(':') ? $"[{Host}]:{Port}" : $"{Host}:{Port}";
}

internal static class DirectConnection
{
    private static readonly SslApplicationProtocol Alpn = new("krdesk/1");
    private static readonly TimeSpan Idle = TimeSpan.FromSeconds(10);

    internal static string Fingerprint(X509Certificate2 certificate)
    {
        using var key = certificate.GetECDsaPublicKey();
        if (key?.ExportParameters(false).Curve.Oid.Value != "1.2.840.10045.3.1.7")
            throw new CryptographicException("设备证书必须使用 P-256 公钥。");
        return Convert.ToHexString(SHA256.HashData(key.ExportSubjectPublicKeyInfo()));
    }

    internal static async Task<string> Discover(Address address, CancellationToken token)
    {
        await using var connection = await Dial(address, null, token);
        return Fingerprint(connection.RemoteCertificate ?? throw new IOException("远端未提供设备证书。"));
    }

    internal static async Task<Peer> Connect(Address address, string pin, CancellationToken token)
    {
        var connection = await Dial(address, pin, token);
        try
        {
            return await Peer.Open(connection, host: false, token);
        }
        catch
        {
            await connection.DisposeAsync();
            throw;
        }
    }

    private static async Task<MsQuicConnection> Dial(Address address, string? pin, CancellationToken token)
    {
        var mismatch = false;
        try
        {
            return await MsQuicConnection.ConnectAsync(new MsQuicClientConnectionOptions
            {
                RemoteEndPoint = new DnsEndPoint(address.Host, address.Port),
                EnableDatagrams = true,
                MaxInboundBidirectionalStreams = 2,
                MaxInboundUnidirectionalStreams = 4,
                ReceivedDatagramQueueCapacity = 512,
                DefaultStreamErrorCode = 1,
                IdleTimeout = Idle,
                HandshakeTimeout = Idle,
                ClientAuthenticationOptions = new()
                {
                    TargetHost = address.Host,
                    ApplicationProtocols = [Alpn],
                    AllowTlsResume = false,
                    CertificateChainPolicy = new() { DisableCertificateDownloads = true, RevocationMode = X509RevocationMode.NoCheck },
                    RemoteCertificateValidationCallback = (_, certificate, _, _) =>
                    {
                        if (certificate is not X509Certificate2 leaf) return false;
                        try
                        {
                            var actual = Fingerprint(leaf);
                            mismatch = pin is not null && !string.Equals(actual, pin, StringComparison.Ordinal);
                            return !mismatch;
                        }
                        catch (CryptographicException) { return false; }
                    }
                }
            }, token);
        }
        catch (MsQuicException error) when (mismatch)
        {
            throw new IOException("设备指纹已变化。核对新指纹后，可忘记设备并重新连接。", error);
        }
    }

    internal static ValueTask<MsQuicListener> Listen(IPEndPoint endpoint, X509Certificate2 identity, CancellationToken token)
    {
        var server = new MsQuicServerConnectionOptions
        {
            EnableDatagrams = true,
            MaxInboundBidirectionalStreams = 2,
            MaxInboundUnidirectionalStreams = 4,
            ReceivedDatagramQueueCapacity = 32,
            DefaultStreamErrorCode = 1,
            IdleTimeout = Idle,
            HandshakeTimeout = Idle,
            ServerAuthenticationOptions = new()
            {
                ApplicationProtocols = [Alpn],
                AllowTlsResume = false,
                ServerCertificate = identity
            }
        };
        var listener = new MsQuicListenerOptions
        {
            ListenEndPoint = endpoint,
            ListenBacklog = 8,
            ConnectionOptionsCallback = (_, _) => ValueTask.FromResult(server)
        };
        listener.ApplicationProtocols.Add(Alpn);
        return MsQuicListener.ListenAsync(listener, token);
    }
}
