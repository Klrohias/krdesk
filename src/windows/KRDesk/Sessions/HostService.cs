using System.Net;
using System.Security.Cryptography.X509Certificates;
using KRDesk.Media;
using KRDesk.Network;
using KRDesk.Platform;
using DesktopApi = KRDesk.Platform.Desktop;
using Meziantou.Framework.MsQuic;

namespace KRDesk.Sessions;

internal sealed class HostService : IAsyncDisposable
{
    private readonly AccessCodes codes;
    private readonly MsQuicListener listener;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Lock state = new();
    private readonly Task acceptLoop;
    private TaskCompletionSource? disconnect;
    private DesktopInput? pendingRelease;

    private HostService(MsQuicListener listener, AccessCodes codes, Action changed, Action<string> problem)
    {
        this.listener = listener;
        this.codes = codes;
        acceptLoop = Task.Run(() => Accept(changed, problem));
    }

    internal static async Task<HostService> Start(int port, X509Certificate2 certificate, CodeMode mode, byte[]? verifier,
        Action changed, Action<string> problem, CancellationToken token)
    {
        var listener = await DirectConnection.Listen(new(IPAddress.IPv6Any, port), certificate, token);
        return new(listener, new(mode, verifier), changed, problem);
    }

    internal string Code => codes.Temporary;
    internal bool Connected { get { lock (state) return disconnect is not null; } }

    internal void Disconnect() { lock (state) disconnect?.TrySetResult(); }

    internal void DesktopReturned()
    {
        lock (state)
            if (pendingRelease?.Release() == true) pendingRelease = null;
    }

    private async Task Accept(Action changed, Action<string> problem)
    {
        var sessions = new List<Task>();
        try
        {
            while (true)
            {
                if (sessions.Count >= 8) await Task.WhenAny(sessions).WaitAsync(lifetime.Token);
                sessions.RemoveAll(session => session.IsCompleted);
                var connection = await listener.AcceptConnectionAsync(lifetime.Token);
                sessions.Add(AcceptDirect(connection, changed, problem));
            }
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error) { problem(error.GetBaseException().Message); }
        finally { await Task.WhenAll(sessions); }
    }

    private async Task AcceptDirect(MsQuicConnection connection, Action changed, Action<string> problem)
    {
        Peer? peer = null;
        try
        {
            using var setup = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            setup.CancelAfter(TimeSpan.FromSeconds(10));
            peer = await Peer.Open(connection, host: true, setup.Token);
            var address = connection.RemoteEndPoint?.Address;
            if (address?.IsIPv4MappedToIPv6 == true) address = address.MapToIPv4();
            await Serve(peer, address?.ToString() ?? "unknown", changed, problem, setup.Token);
        }
        catch (Exception error) when (error is EndOfStreamException or MsQuicException or OperationCanceledException or InvalidDataException) { }
        catch (Exception error) { problem(error.GetBaseException().Message); }
        finally
        {
            try
            {
                if (peer is null) await connection.DisposeAsync();
                else await peer.DisposeAsync();
            }
            catch (IOException) { }
        }
    }

    private async Task Serve(Peer peer, string source, Action changed, Action<string> problem, CancellationToken token)
    {
        TaskCompletionSource? stop = null;
        try
        {
            var first = await peer.Read(token);
            if (first.Type == ControlType.Close) return;
            if (first.Type != ControlType.Hello) throw Unexpected();
            var hello = first.Parse(Hello.Parser);
            if (!Records.Valid(hello.Settings) || !hello.Codecs.Contains(Codec.H264))
            {
                var result = Records.Valid(hello.Settings) ? Result.Unsupported : Result.InvalidSettings;
                await peer.Finish(ControlType.AuthResult, new Reply { Result = result });
                return;
            }

            string[] features = ["xor8", "text-input", "recovery-followup"];
            var welcome = new Welcome { Codec = Codec.H264, Desktop = DesktopApi.Available() ? KRDesk.Protocol.Protobuf.Desktop.Available : KRDesk.Protocol.Protobuf.Desktop.Unavailable };
            welcome.Features.AddRange(features.Where(hello.Features.Contains));
            await peer.Write(ControlType.Welcome, welcome, token);
            var second = await peer.Read(token);
            if (second.Type == ControlType.Close) return;
            if (second.Type != ControlType.Authenticate) throw Unexpected();
            var proof = second.Parse(Authentication.Parser);
            Result admission;
            lock (state)
            {
                token.ThrowIfCancellationRequested();
                if (pendingRelease?.Release() == true) pendingRelease = null;
                admission = codes.Authenticate(proof.Code, source, DesktopApi.Available() && pendingRelease is null);
                if (admission == Result.Accepted)
                    disconnect = stop = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            if (stop is null)
            {
                await peer.Finish(ControlType.AuthResult, new Reply { Result = admission });
                return;
            }
            changed();
            await peer.Write(ControlType.AuthResult, new Reply { Result = Result.Accepted, Settings = hello.Settings }, token);
            await RunSession(peer, hello.Settings, welcome.Features, stop.Task, problem);
        }
        catch (Exception error) when (error is EndOfStreamException or MsQuicException or OperationCanceledException) { }
        catch (Exception error) { if (stop is not null) problem(error.GetBaseException().Message); }
        finally
        {
            if (stop is not null)
            {
                lock (state) { disconnect = null; codes.Release(); }
                changed();
            }
        }
    }

    private async Task RunSession(Peer peer, Settings quality, ICollection<string> features, Task stop, Action<string> problem)
    {
        var bounds = DesktopApi.Bounds;
        var input = new DesktopInput(bounds);
        using var session = new CancellationTokenSource();
        var token = session.Token;
        var origin = Records.Now;
        var video = new HostVideo(peer, quality, features.Contains("xor8"), features.Contains("recovery-followup"), origin);
        var capture = Task.Run(async () =>
        {
            using var screen = new ScreenFrames(bounds);
            await video.Run(screen, token);
        }, token);
        var controls = ReadControls(peer, video, input, features.Contains("text-input"), token);
        var pointer = ReadPointer(peer, input, token);
        var streams = peer.ReadStreams(null, token);
        var sound = Task.Run(async () =>
        {
            try { await SystemAudio.Capture(peer, origin, token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            catch (Exception error) { problem($"系统音频采集失败：{error.GetBaseException().Message}"); }
        }, token);
        try
        {
            var ended = await Task.WhenAny(capture, controls, pointer, streams, stop);
            if (ended == stop)
                await peer.Finish(ControlType.Close, new Empty());
            else if (ended == capture && capture.IsFaulted)
            {
                if (capture.Exception?.GetBaseException() is DesktopUnavailableException || !DesktopApi.Available())
                    await peer.Finish(ControlType.Status, new Status { Desktop = KRDesk.Protocol.Protobuf.Desktop.Unavailable });
                else
                    await peer.Finish(ControlType.Close, new Empty());
                await capture;
            }
            else await ended;
        }
        finally
        {
            await session.CancelAsync();
            try { await Task.WhenAll(capture, controls, pointer, streams, sound); }
            catch (Exception) { }
            lock (state)
                if (!input.Release()) pendingRelease = input;
        }
    }

    private static async Task ReadControls(Peer peer, HostVideo video, DesktopInput input, bool text, CancellationToken token)
    {
        while (true)
        {
            var record = await peer.Read(token);
            switch (record.Type)
            {
                case ControlType.Close: _ = record.Parse(Empty.Parser); return;
                case ControlType.Ping: await peer.Write(ControlType.Pong, record.Parse(Clock.Parser), token); break;
                case ControlType.Settings: video.Change(record.Parse(Settings.Parser)); break;
                case ControlType.KeyframeRequest: _ = record.Parse(Empty.Parser); video.Request(); break;
                case ControlType.KeyframeAck: video.Acknowledge(record.Parse(FrameRef.Parser)); break;
                case ControlType.Input when record.Body.Length <= 1024: input.Handle(record.Parse(Input.Parser), text); break;
                default: throw Unexpected();
            }
        }
    }

    private static async Task ReadPointer(Peer peer, DesktopInput input, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            var bytes = await peer.ReadDatagram(token);
            if (bytes is [4, _, _, _, _, _, _, _, _]) input.Move(Packets.ReadPointer(bytes));
        }
    }

    private static InvalidDataException Unexpected() => new("当前会话阶段收到意外的控制消息。");

    public async ValueTask DisposeAsync()
    {
        await lifetime.CancelAsync();
        Disconnect();
        try { await acceptLoop; }
        finally
        {
            await listener.DisposeAsync();
            DesktopReturned();
            lifetime.Dispose();
        }
    }
}
