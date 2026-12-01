using System.IO;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Channels;
using KRDesk.Desktop;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Transport;
using Vortice.MediaFoundation;

namespace KRDesk.Sessions;

internal sealed class HostServer : IAsyncDisposable
{
    private readonly Lock mutex = new();
    private readonly CodeGate gate;
    private readonly QuicHost listener;
    private readonly CancellationTokenSource stopping = new();
    private readonly HashSet<Task> sessions = [];
    private CancellationTokenSource? active;
    private InputInjector? pendingRelease;

    internal HostServer(ushort port, X509Certificate2 identity, CodeMode mode, byte[]? verifier, System.Net.IPAddress? bind = null)
    {
        gate = new(mode, verifier);
        listener = new(port, identity, OnConnect, bind);
    }

    internal ushort Port => listener.Port;
    internal string TemporaryCode => gate.Temporary;
    internal bool Connected { get { lock (mutex) return active is not null; } }
    internal event Action? Changed;
    internal event Action<string>? Problem;

    private void OnConnect(QuicLink link, string source)
    {
        lock (mutex)
        {
            if (stopping.IsCancellationRequested) { link.Fail(new IOException("监听已停止。")); return; }
            var task = Task.Run(() => Session(link, source));
            sessions.Add(task);
            _ = task.ContinueWith(completed => { lock (mutex) sessions.Remove(completed); }, TaskScheduler.Default);
        }
    }

    internal void Disconnect() { lock (mutex) active?.Cancel(); }

    private async Task Session(QuicLink link, string source)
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
            if (first.Type == Message.Close) { _ = first.Read<Empty>(); return; }
            if (first.Type != Message.Hello) throw Wire.Invalid();
            var hello = first.Read<Hello>();
            if (!hello.Settings.Supported || !hello.Codecs.Contains(Wire.H264) || link.DatagramLimit < Wire.MinVideoDatagram)
            {
                await Finish(control, Message.AuthResult, new Reply(hello.Settings.Supported ? Result.Unsupported : Result.InvalidSettings), token);
                return;
            }
            var fec = hello.Features.Contains(Wire.Xor);
            control.Send(Message.Welcome, new Welcome(Wire.H264, WindowsDesktop.Available() ? DesktopState.Available : DesktopState.Unavailable,
                fec ? [Wire.Xor] : []));
            var second = await control.Records.ReadAsync(handshake.Token);
            if (second.Type == Message.Close) { _ = second.Read<Empty>(); return; }
            if (second.Type != Message.Authenticate) throw Wire.Invalid();
            var code = second.Read<Authentication>().Code;
            Result result;
            lock (mutex)
            {
                if (pendingRelease?.ReleaseAll(true) == true) pendingRelease = null;
                result = gate.Admit(code, source, (long)(Wire.Now / 1_000_000), pendingRelease is null && WindowsDesktop.Available());
                if (result == Result.Accepted) owner = active = CancellationTokenSource.CreateLinkedTokenSource(token);
            }
            if (result != Result.Accepted) { await Finish(control, Message.AuthResult, new Reply(result), token); return; }
            Changed?.Invoke();
            control.Send(Message.AuthResult, new Reply(Result.Accepted, hello.Settings));
            await ActiveSession(link, control, hello.Settings, fec, owner!);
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

    private async Task ActiveSession(QuicLink link, QuicStream control, Settings settings, bool fec, CancellationTokenSource owner)
    {
        using var pipeline = new HostVideo(link, control, settings, fec);
        var token = owner.Token;
        var video = Task.Factory.StartNew(() => pipeline.Run(token), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        var controls = ReadControls(control, pipeline, token);
        var pointer = ReadPointer(link, pipeline, token);
        try
        {
            var complete = await Task.WhenAny(video, controls, pointer, link.Ended);
            if (pipeline.Injector is { } injector) SaveRelease(injector);
            if (complete == video && !token.IsCancellationRequested)
                await Finish(control, Message.Status, new Status(DesktopState.Unavailable), token);
            else if (token.IsCancellationRequested && !link.Ended.IsCompleted)
                await Finish(control, Message.Close, new Empty(), CancellationToken.None);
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

    private static async Task ReadControls(QuicStream control, HostVideo pipeline, CancellationToken token)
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
                    _ = record.Read<Empty>();
                    pipeline.Request();
                    break;
                case Message.KeyframeAck:
                    pipeline.Acknowledge(record.Read<FrameRef>());
                    break;
                case Message.Input:
                    if (record.Body.Length > 1024) throw Wire.Invalid();
                    var input = record.Read<Input>();
                    pipeline.Injector?.Receive(input);
                    break;
                case Message.Ping:
                    control.Send(Message.Pong, record.Read<Clock>());
                    break;
                case Message.Close:
                    _ = record.Read<Empty>();
                    return;
                default: throw Wire.Invalid();
            }
        }
    }

    private static async Task ReadPointer(QuicLink link, HostVideo pipeline, CancellationToken token)
    {
        await foreach (var bytes in link.Pointer.ReadAllAsync(token)) pipeline.Injector?.Move(Wire.ReadPointer(bytes));
    }

    private static async Task Finish<T>(QuicStream control, Message type, T value, CancellationToken token)
    {
        try { control.Send(type, value, fin: true); await control.FinishSent(token); }
        catch (Exception error) when (error is TimeoutException or IOException or OperationCanceledException) { }
    }

    public async ValueTask DisposeAsync()
    {
        stopping.Cancel();
        await Task.Run(listener.Dispose);
        Task[] tasks;
        lock (mutex) tasks = sessions.ToArray();
        await Task.WhenAll(tasks);
        DesktopReturned();
        stopping.Dispose();
    }
}

internal sealed class HostVideo(QuicLink link, QuicStream control, Settings initial, bool fec) : IDisposable
{
    private readonly Channel<(Settings Value, TaskCompletionSource<Reply> Completion)> updates = Channel.CreateBounded<(Settings, TaskCompletionSource<Reply>)>(1);
    private readonly Lock recoveryState = new();
    private InputInjector? injector;
    private Settings settings = initial;
    private uint generation = 1, sequence;
    private bool configured;
    private bool needsKeyframe = true;
    private FrameRef? waiting;
    private ulong lastRecovery;
    private ulong lastForce;
    private ulong lastPresentation;
    private readonly Queue<ulong> captureTimes = [];
    private readonly Queue<(ulong Pts, bool Keyframe, byte[] Payload)> deferred = [];
    private Exception? audioError;
    internal InputInjector? Injector => Volatile.Read(ref injector);

    internal async Task<Reply> Change(Settings value, CancellationToken token)
    {
        var completion = new TaskCompletionSource<Reply>(TaskCreationOptions.RunContinuationsAsynchronously);
        await updates.Writer.WriteAsync((value, completion), token);
        return await completion.Task.WaitAsync(token);
    }

    internal void Request()
    {
        lock (recoveryState)
        {
            if (waiting is not null && Wire.Now - lastRecovery < 160_000) return;
            needsKeyframe = true;
            waiting = null;
            deferred.Clear();
            link.CancelRecovery();
        }
    }

    internal void Acknowledge(FrameRef reference)
    {
        lock (recoveryState)
        {
            if (waiting != reference) return;
            waiting = null;
            link.CancelRecovery();
        }
    }

    internal void Run(CancellationToken token)
    {
        using var timer = new MultimediaTimer();
        using var capture = new DesktopCapture();
        var origin = Wire.Now;
        var encoder = HardwareH264.Open(capture.Gpu, true, capture.Width, capture.Height, settings);
        try
        {
            using var converter = new GpuBlit(capture.Gpu, (uint)capture.Bounds.Width, (uint)capture.Bounds.Height, capture.Width, capture.Height);
            using var audio = new AudioCapture(origin, packet =>
            {
                if (!token.IsCancellationRequested && WindowsDesktop.Available()) link.SendDatagram(Wire.Packet(packet));
            }, error => Interlocked.CompareExchange(ref audioError, error, null));
            Volatile.Write(ref injector, new InputInjector(capture.Bounds));
            var next = origin;
            var lastDesktopCheck = origin;
            var lastChange = origin;
            while (!token.IsCancellationRequested)
            {
                var now = Wire.Now;
                if (now - lastDesktopCheck >= 25_000)
                {
                    if (!WindowsDesktop.Available()) throw new IOException("Windows 桌面已锁定或已切换到 UAC 安全桌面。");
                    lastDesktopCheck = now;
                }
                if (Volatile.Read(ref audioError) is { } failure) throw new IOException("系统音频采集失败。", failure);
                if (updates.Reader.TryRead(out var update)) Apply(update, capture, ref encoder);
                lock (recoveryState) FlushDeferred();
                if (capture.Poll(2)) lastChange = Wire.Now;
                var currentEncoder = encoder;
                encoder.Pump(sample => Encoded(sample, currentEncoder, capture));
                now = Wire.Now;
                if (now < next) continue;
                var period = 1_000_000UL / settings.Fps;
                next = now - next >= period ? now + period : next + period;
                bool force, requesting;
                lock (recoveryState)
                {
                    if (waiting is not null && now - lastRecovery < 220_000) continue;
                    if (waiting is not null)
                    {
                        waiting = null;
                        needsKeyframe = true;
                        deferred.Clear();
                        link.CancelRecovery();
                    }
                    requesting = needsKeyframe;
                    force = requesting && (lastForce == 0 || now - lastForce >= 65_000);
                }
                if (!capture.HasFrame || !encoder.CanAccept || !requesting && lastChange <= lastPresentation && now - lastPresentation < 200_000) continue;
                using var texture = capture.MakeNv12(converter);
                if (encoder.Encode(texture, now - origin, settings.Fps, force))
                {
                    captureTimes.Enqueue(now - origin);
                    lastPresentation = now;
                    if (force) lastForce = now;
                }
            }
        }
        finally { encoder.Shutdown(); }
    }

    private void Apply((Settings Value, TaskCompletionSource<Reply> Completion) update, DesktopCapture capture, ref HardwareH264 encoder)
    {
        if (!update.Value.Supported) { update.Completion.TrySetResult(new(Result.InvalidSettings, settings)); return; }
        if (update.Value != settings)
        {
            HardwareH264 replacement;
            try { replacement = HardwareH264.Open(capture.Gpu, true, capture.Width, capture.Height, update.Value); }
            catch { update.Completion.TrySetResult(new(Result.InvalidSettings, settings)); return; }
            encoder.Shutdown();
            encoder = replacement;
            lock (recoveryState)
            {
                settings = update.Value;
                generation++;
                sequence = 0;
                configured = false;
                captureTimes.Clear();
                deferred.Clear();
                needsKeyframe = true;
                lastForce = 0;
                waiting = null;
                link.CancelRecovery();
            }
        }
        update.Completion.TrySetResult(new(Result.Accepted, settings));
    }

    private void Encoded(IMFSample sample, HardwareH264 encoder, DesktopCapture capture)
    {
        if (!captureTimes.TryDequeue(out var pts)) return;
        var encoded = H264.ParseEncoder(HardwareH264.CompressedBytes(sample));
        lock (recoveryState)
        {
            FlushDeferred();
            if (waiting is not null)
            {
                // At most four samples were in the encoder when it emitted the recovery frame.
                deferred.Enqueue((pts, encoded.Idr, encoded.AccessUnit));
                return;
            }
            if (needsKeyframe && !encoded.Idr) return;
            if (!configured)
            {
                var parameterSets = H264.ValidParameters(encoded.Parameters) ? encoded.Parameters : encoder.Parameters();
                if (!H264.ValidParameters(parameterSets)) throw new IOException("硬件编码器未提供有效的 H.264 SPS/PPS。");
                control.Send(Message.VideoConfig, new VideoConfig(generation, Wire.H264, capture.Width, capture.Height, parameterSets));
                configured = true;
            }
            Send(pts, encoded.Idr, encoded.AccessUnit);
        }
    }

    private void FlushDeferred()
    {
        while (waiting is null && !needsKeyframe && deferred.TryDequeue(out var frame)) Send(frame.Pts, frame.Keyframe, frame.Payload);
        if (needsKeyframe) deferred.Clear();
    }

    private void Send(ulong pts, bool keyframe, byte[] payload)
    {
        var frame = new Frame(new(generation, sequence++), pts, keyframe, payload);
        if (keyframe)
        {
            link.SendRecovery(frame);
            waiting = frame.Ref;
            lastRecovery = Wire.Now;
            needsKeyframe = false;
        }
        else if (!Fragments.Send(frame, link.DatagramLimit, fec, link.SendDatagram)) needsKeyframe = true;
    }

    public void Dispose() => updates.Writer.TryComplete();
}
