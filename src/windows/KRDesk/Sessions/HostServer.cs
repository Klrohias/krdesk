using Proto = KRDesk.Protocol.Protobuf;
using System.IO;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Channels;
using KRDesk.Desktop;
using KRDesk.Protocol;
using KRDesk.Transport;

namespace KRDesk.Sessions;

internal sealed class HostServer : IAsyncDisposable
{
    private readonly Lock mutex = new();
    private readonly CodeGate gate;
    private readonly IDisposable? listener;
    private readonly CancellationTokenSource stopping = new();
    private readonly HashSet<Task> sessions = [];
    private CancellationTokenSource? active;
    private InputInjector? pendingRelease;

    internal HostServer(ushort port, X509Certificate2 identity, CodeMode mode, byte[]? verifier, System.Net.IPAddress? bind = null)
        : this(mode, verifier)
    {
        var direct = new QuicHost(port, identity, AcceptConnection, bind);
        listener = direct;
        Port = direct.Port;
    }

    internal HostServer(CodeMode mode, byte[]? verifier)
    {
        gate = new(mode, verifier);
    }

    internal ushort Port { get; }
    internal string TemporaryCode => gate.Temporary;
    internal bool Connected { get { lock (mutex) return active is not null; } }
    internal event Action? Changed;
    internal event Action<string>? Problem;

    // The source key must be stable across attempts so the code gate can throttle retries.
    internal void AcceptConnection(ISessionConnection link, string source)
    {
        lock (mutex)
        {
            if (!stopping.IsCancellationRequested && sessions.Count < 8)
            {
                var task = Task.Run(() => Session(link, source));
                sessions.Add(task);
                _ = task.ContinueWith(completed => { lock (mutex) sessions.Remove(completed); }, TaskScheduler.Default);
                return;
            }
        }
        _ = RejectConnection(link);
    }

    private static async Task RejectConnection(ISessionConnection link)
    {
        try { await link.DisposeAsync(); }
        catch { /* A rejected connection has no active session to report to. */ }
    }

    internal void Disconnect() { lock (mutex) active?.Cancel(); }

    private async Task Session(ISessionConnection link, string source)
    {
        CancellationTokenSource? owner = null;
        using var session = CancellationTokenSource.CreateLinkedTokenSource(stopping.Token);
        var token = session.Token;
        try
        {
            using var handshake = CancellationTokenSource.CreateLinkedTokenSource(token);
            handshake.CancelAfter(TimeSpan.FromSeconds(10));
            await link.WaitReady(handshake.Token);
            var control = await link.Control(handshake.Token);
            var first = await control.Records.ReadAsync(handshake.Token);
            if (first.Type == Message.Close) { _ = first.Read<Proto.Empty>(); return; }
            if (first.Type != Message.Hello) throw Wire.Invalid();
            var hello = first.Read<Proto.Hello>();
            var requested = ControlPayload.DecodeSettings(hello.Settings);
            if (!requested.Supported || !hello.Codecs.Contains(Wire.H264) || !link.SupportsVideo)
            {
                await Finish(control, Message.AuthResult, new Proto.Reply { Result = requested.Supported ? Result.Unsupported : Result.InvalidSettings }, token);
                return;
            }
            var fec = hello.Features.Contains(Wire.Xor);
            var textInput = hello.Features.Contains("text-input");
            var welcome = new Proto.Welcome
            {
                Codec = Wire.H264,
                Desktop = WindowsDesktop.Available() ? DesktopState.Available : DesktopState.Unavailable
            };
            if (fec) welcome.Features.Add(Wire.Xor);
            if (textInput) welcome.Features.Add("text-input");
            control.Send(Message.Welcome, welcome);
            var second = await control.Records.ReadAsync(handshake.Token);
            if (second.Type == Message.Close) { _ = second.Read<Proto.Empty>(); return; }
            if (second.Type != Message.Authenticate) throw Wire.Invalid();
            var code = second.Read<Proto.Authentication>().Code;
            Result result;
            lock (mutex)
            {
                if (pendingRelease?.ReleaseAll(true) == true) pendingRelease = null;
                result = gate.Admit(code, source, (long)(Wire.Now / 1_000_000), pendingRelease is null && WindowsDesktop.Available());
                if (result == Result.Accepted) owner = active = CancellationTokenSource.CreateLinkedTokenSource(token);
            }
            if (result != Result.Accepted) { await Finish(control, Message.AuthResult, new Proto.Reply { Result = result }, token); return; }
            Changed?.Invoke();
            control.Send(Message.AuthResult, new Proto.Reply { Result = Result.Accepted, Settings = hello.Settings });
            await ActiveSession(link, control, requested, fec, textInput, owner!);
        }
        catch (OperationCanceledException) { }
        catch (ChannelClosedException) { }
        catch (Exception error) { if (owner is not null) Problem?.Invoke(error.GetBaseException().Message); }
        finally
        {
            if (owner is not null)
            {
                lock (mutex) { active = null; owner.Dispose(); gate.Release(); }
                Changed?.Invoke();
            }
            await link.DisposeAsync();
        }
    }

    private async Task ActiveSession(ISessionConnection link, IControlChannel control, Settings settings, bool fec, bool textInput, CancellationTokenSource owner)
    {
        using var pipeline = new HostVideo(link, control, settings, fec);
        var token = owner.Token;
        var video = Task.Factory.StartNew(() => pipeline.Run(token), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        var controls = ReadControls(control, pipeline, textInput, token);
        var pointer = ReadPointer(link, pipeline, token);
        try
        {
            var complete = await Task.WhenAny(video, controls, pointer, link.Ended);
            if (pipeline.Injector is { } injector) SaveRelease(injector);
            if (complete == video && !token.IsCancellationRequested)
                await Finish(control, Message.Status, new Proto.Status { Desktop = DesktopState.Unavailable }, token);
            else if (token.IsCancellationRequested && !link.Ended.IsCompleted)
                await Finish(control, Message.Close, new Proto.Empty(), CancellationToken.None);
            if (complete != link.Ended) await complete;
        }
        finally
        {
            owner.Cancel();
            try { await Task.WhenAll(video, controls, pointer); }
            catch (Exception) { /* The terminating task supplies its error above. */ }
            if (pipeline.Injector is { } injector) SaveRelease(injector);
        }
    }

    private void SaveRelease(InputInjector injector)
    {
        if (!injector.ReleaseAll(true)) lock (mutex) pendingRelease = injector;
    }

    internal void DesktopReturned()
    {
        lock (mutex) if (pendingRelease?.ReleaseAll(true) == true) pendingRelease = null;
    }

    private static async Task ReadControls(IControlChannel control, HostVideo pipeline, bool textInput, CancellationToken token)
    {
        await foreach (var record in control.Records.ReadAllAsync(token))
        {
            switch (record.Type)
            {
                case Message.Settings:
                    var requested = record.Read<Settings>();
                    var reply = await pipeline.Change(requested, token);
                    control.Send(Message.SettingsResult, reply);
                    break;
                case Message.KeyframeRequest:
                    _ = record.Read<Proto.Empty>();
                    pipeline.Request();
                    break;
                case Message.KeyframeAck:
                    pipeline.Acknowledge(record.Read<FrameRef>());
                    break;
                case Message.Input:
                    if (record.Body.Length > 1024) throw Wire.Invalid();
                    var input = record.Read<Input>();
                    if (input.Kind == InputKind.Text && !textInput) throw Wire.Invalid();
                    pipeline.Injector?.Receive(input);
                    break;
                case Message.Ping:
                    control.Send(Message.Pong, record.Read<Proto.Clock>());
                    break;
                case Message.Close:
                    _ = record.Read<Proto.Empty>();
                    return;
                default: throw Wire.Invalid();
            }
        }
    }

    private static async Task ReadPointer(ISessionConnection link, HostVideo pipeline, CancellationToken token)
    {
        await foreach (var point in link.Pointer.ReadAllAsync(token)) pipeline.Injector?.Move(point);
    }

    private static async Task Finish<T>(IControlChannel control, Message type, T value, CancellationToken token)
    {
        try { control.Send(type, value, fin: true); await control.FinishSent(token); }
        catch (Exception error) when (error is TimeoutException or IOException or OperationCanceledException) { }
    }

    public async ValueTask DisposeAsync()
    {
        stopping.Cancel();
        if (listener is not null) await Task.Run(listener.Dispose);
        Task[] tasks;
        lock (mutex) tasks = sessions.ToArray();
        await Task.WhenAll(tasks);
        DesktopReturned();
        stopping.Dispose();
    }
}
