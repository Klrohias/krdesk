using System.IO;
using System.Net;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Transport;

internal static class QuicDialer
{
    internal static readonly SslApplicationProtocol Alpn = new("krdesk/1");
    internal static readonly TimeSpan Idle = TimeSpan.FromSeconds(10);

    internal static async Task<DevicePin> Probe(Endpoint endpoint, CancellationToken token)
    {
        DevicePin? observed = null;
        await using var connection = await Open(endpoint, pin => { observed = pin; return true; }, token);
        return observed ?? throw new IOException("远程设备未提供有效的证书。");
    }

    internal static async Task<MsQuicConnection> Connect(Endpoint endpoint, DevicePin expected, CancellationToken token)
    {
        var verified = false;
        var changed = false;
        try
        {
            var connection = await Open(endpoint, pin =>
            {
                verified = expected.Matches(pin);
                changed = !verified;
                return verified;
            }, token);
            if (verified) return connection;
            await connection.DisposeAsync();
            throw new IOException("远程设备未提供有效的证书。");
        }
        catch (MsQuicException error) when (changed)
        {
            throw new IOException("设备指纹已变化。核实新指纹后，请先忘记此设备再连接。", error);
        }
    }

    private static Task<MsQuicConnection> Open(Endpoint endpoint, Func<DevicePin, bool> check, CancellationToken token) =>
        MsQuicConnection.ConnectAsync(new MsQuicClientConnectionOptions
        {
            RemoteEndPoint = new DnsEndPoint(endpoint.Host, endpoint.Port),
            MaxInboundBidirectionalStreams = 2,
            MaxInboundUnidirectionalStreams = 4,
            EnableDatagrams = true,
            ReceivedDatagramQueueCapacity = 512,
            DefaultStreamErrorCode = 1,
            DefaultCloseErrorCode = 0,
            IdleTimeout = Idle,
            HandshakeTimeout = Idle,
            ClientAuthenticationOptions = new SslClientAuthenticationOptions
            {
                TargetHost = endpoint.Host,
                ApplicationProtocols = [Alpn],
                EnabledSslProtocols = SslProtocols.Tls13,
                AllowTlsResume = false,
                CertificateChainPolicy = new X509ChainPolicy
                {
                    RevocationMode = X509RevocationMode.NoCheck,
                    DisableCertificateDownloads = true
                },
                RemoteCertificateValidationCallback = (_, certificate, _, _) =>
                {
                    try { return certificate is X509Certificate2 leaf && check(DevicePin.From(leaf)); }
                    catch (CryptographicException) { return false; }
                }
            }
        }, token).AsTask();
}
