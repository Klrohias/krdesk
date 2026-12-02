using System.Net;
using System.Net.Security;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Transport;

internal sealed class QuicHost : IDisposable
{
    private readonly MsQuicListener listener;
    private readonly CancellationTokenSource stopping = new();
    private readonly Task accepting;
    private int disposed;

    internal ushort Port => (ushort)listener.LocalEndPoint.Port;

    internal QuicHost(ushort port, X509Certificate2 identity, Action<QuicLink, string> accepted, IPAddress? bind = null)
    {
        var server = new MsQuicServerConnectionOptions
        {
            MaxInboundBidirectionalStreams = 2,
            MaxInboundUnidirectionalStreams = 4,
            EnableDatagrams = true,
            ReceivedDatagramQueueCapacity = 32,
            DefaultStreamErrorCode = 1,
            DefaultCloseErrorCode = 0,
            IdleTimeout = QuicDialer.Idle,
            HandshakeTimeout = QuicDialer.Idle,
            ServerAuthenticationOptions = new SslServerAuthenticationOptions
            {
                ApplicationProtocols = [QuicDialer.Alpn],
                EnabledSslProtocols = SslProtocols.Tls13,
                AllowTlsResume = false,
                ServerCertificate = identity
            }
        };
        var options = new MsQuicListenerOptions
        {
            ListenEndPoint = new IPEndPoint(bind ?? IPAddress.IPv6Any, port),
            ListenBacklog = 8,
            ConnectionOptionsCallback = (_, _) => ValueTask.FromResult(server)
        };
        options.ApplicationProtocols.Add(QuicDialer.Alpn);
        listener = MsQuicListener.ListenAsync(options).GetAwaiter().GetResult();
        accepting = Task.Run(() => Accept(accepted, stopping.Token));
    }

    private async Task Accept(Action<QuicLink, string> accepted, CancellationToken token)
    {
        var sessions = new List<QuicLink>(8);
        try
        {
            while (!token.IsCancellationRequested)
            {
                var connection = await listener.AcceptConnectionAsync(token).ConfigureAwait(false);
                sessions.RemoveAll(link => link.Ended.IsCompleted);
                if (sessions.Count >= 8)
                {
                    await connection.DisposeAsync().ConfigureAwait(false);
                    continue;
                }
                var address = connection.RemoteEndPoint?.Address;
                if (address?.IsIPv4MappedToIPv6 == true) address = address.MapToIPv4();
                var link = new QuicLink(connection, host: true);
                sessions.Add(link);
                try { accepted(link, address?.ToString() ?? "unknown"); }
                catch (Exception error) { link.Fail(error); }
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        finally
        {
            await Task.WhenAll(sessions.Select(link => link.DisposeAsync().AsTask())).ConfigureAwait(false);
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        stopping.Cancel();
        try { accepting.GetAwaiter().GetResult(); }
        finally
        {
            listener.DisposeAsync().AsTask().GetAwaiter().GetResult();
            stopping.Dispose();
        }
    }
}
