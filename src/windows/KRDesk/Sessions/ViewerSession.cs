using System.IO;
using System.Threading.Channels;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Transport;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace KRDesk.Sessions;

internal sealed class ViewerSession
{
    private readonly QuicLink link;
    private readonly QuicStream control;
    private readonly ViewerVideo media;
    private volatile bool running;
    private uint pingSequence;
    private uint lastPing;
    private ulong pingTime;
    private readonly Lock pingLock = new();
    internal Settings Settings { get; private set; }
    internal event Action<Reply>? SettingsChanged;
    internal event Action<VideoConfig>? Configured;
    internal event Action<int>? FrameRate;
    internal event Action<double>? RoundTrip;

    private ViewerSession(QuicLink link, QuicStream control, Settings applied, bool fec, nint window)
    {
        this.link = link;
        this.control = control;
        Settings = applied;
        media = new ViewerVideo(link, control, fec, window, config => Configured?.Invoke(config), rate => FrameRate?.Invoke(rate));
    }

    internal static async Task<ViewerSession> Open(Endpoint endpoint, DevicePin pin, string code, Settings settings, nint window,
        Action verified, CancellationToken token)
    {
        var connection = await QuicLink.Connect(endpoint, pin, token);
        try
        {
            verified();
            var control = await connection.Control(token);
            control.Send(Message.Hello, new Hello([Wire.H264], settings, [Wire.Xor]));
            var record = await control.Records.ReadAsync(token);
            if (record.Type == Message.AuthResult)
            {
                var rejection = record.Read<Reply>();
                if (rejection.Result == Result.Accepted) throw Wire.Invalid();
                throw new IOException(Describe(rejection.Result));
            }
            if (record.Type != Message.Welcome) throw Wire.Invalid();
            var welcome = record.Read<Welcome>();
            if (welcome.Codec != Wire.H264) throw new IOException("远程设备选择了 Windows 版不支持的视频编码。");
            if (connection.DatagramLimit < Wire.MinVideoDatagram) throw new IOException("当前连接未协商出可用于串流的 QUIC 数据报容量。");
            control.Send(Message.Authenticate, new Authentication(code));
            record = await control.Records.ReadAsync(token);
            if (record.Type != Message.AuthResult) throw Wire.Invalid();
            var result = record.Read<Reply>();
            if (result.Result != Result.Accepted) throw new IOException(Describe(result.Result));
            if (result.Settings is not { Supported: true } applied) throw Wire.Invalid();
            return new(connection, control, applied, welcome.Features.Contains(Wire.Xor), window);
        }
        catch { await connection.DisposeAsync(); throw; }
    }

    internal async Task Run(CancellationToken token)
    {
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        var video = Task.Factory.StartNew(() => media.Run(lifetime.Token), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        var controls = ReadControls(lifetime.Token);
        var pings = Ping(lifetime.Token);
        running = true;
        try
        {
            var result = await Task.WhenAny(video, controls, pings);
            await result;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        finally
        {
            running = false;
            if (token.IsCancellationRequested && !link.Ended.IsCompleted)
            {
                try
                {
                    control.Send(Message.Input, new Input(InputKind.ReleaseAll));
                    control.Send(Message.Close, new Empty(), fin: true);
                    await control.FinishSent(CancellationToken.None);
                }
                catch (Exception error) when (error is IOException or TimeoutException) { }
            }
            lifetime.Cancel();
            await link.DisposeAsync();
            try { await Task.WhenAll(video, controls, pings); }
            catch (Exception) { /* The first terminating task supplies the error above. */ }
        }
    }

    private async Task ReadControls(CancellationToken token)
    {
        await foreach (var record in control.Records.ReadAllAsync(token))
        {
            switch (record.Type)
            {
                case Message.VideoConfig:
                    var config = record.Read<VideoConfig>();
                    if (config.Codec != Wire.H264 || config.Width is < 2 or > 1920 || config.Height is < 2 or > 1080 ||
                        config.Width % 2 != 0 || config.Height % 2 != 0 || !H264.ValidParameters(config.ParameterSets)) throw Wire.Invalid();
                    await media.Configure(config, token);
                    break;
                case Message.SettingsResult:
                    var reply = record.Read<Reply>();
                    if (reply.Settings is not { Supported: true } settings) throw Wire.Invalid();
                    Settings = settings;
                    SettingsChanged?.Invoke(reply);
                    break;
                case Message.Status:
                    if (record.Read<Status>().Desktop == DesktopState.Unavailable) throw new IOException(Describe(Result.Unavailable));
                    break;
                case Message.Pong:
                    var clock = record.Read<Clock>();
                    lock (pingLock) if (clock.Sequence == lastPing) RoundTrip?.Invoke((Wire.Now - pingTime) / 1000.0);
                    break;
                case Message.Close:
                    _ = record.Read<Empty>();
                    return;
                default: throw Wire.Invalid();
            }
        }
        if (link.Failure is { } failure) throw failure;
    }

    private async Task Ping(CancellationToken token)
    {
        while (true)
        {
            await Task.Delay(TimeSpan.FromSeconds(1), token);
            lock (pingLock)
            {
                lastPing = pingSequence++;
                pingTime = Wire.Now;
                control.Send(Message.Ping, new Clock(lastPing));
            }
        }
    }

    internal void Input(Input input) => Send(Message.Input, input);
    internal void Pointer(Pointer pointer) { if (running) link.SendDatagram(Wire.Packet(pointer)); }
    internal void Change(Settings settings) => Send(Message.Settings, settings);
    internal void Mute(bool muted) => media.Mute(muted);

    private void Send<T>(Message type, T value)
    {
        if (!running) return;
        try { control.Send(type, value); }
        catch (IOException error) { link.Fail(error); }
    }

    internal static string Describe(Result result) => result switch
    {
        Result.Accepted => "已接受",
        Result.InvalidCode => "验证码不正确。",
        Result.Throttled => "验证码尝试过多，请稍后重新连接。",
        Result.Busy => "远程设备已有会话，或暂时无法处理该请求。",
        Result.Unavailable => "远程端报告桌面不可用。请在被控设备上检查桌面和 krdesk 的会话状态。",
        Result.Unsupported => "远程设备不支持所请求的串流功能。",
        Result.InvalidSettings => "无法应用所请求的画质设置。",
        _ => "远程设备拒绝了请求。"
    };
}

internal sealed class ViewerVideo(QuicLink link, QuicStream control, bool fec, nint window,
    Action<VideoConfig> configured, Action<int> frameRate)
{
    private readonly Channel<VideoConfig> configurations = Channel.CreateBounded<VideoConfig>(4);
    private readonly Fragments.Receiver fragments = new();
    private readonly Dictionary<uint, Frame> reorder = [];
    private readonly Queue<Frame> submitted = [];
    private readonly Queue<(IMFSample Sample, ulong Due)> presentation = [];
    private readonly PlayoutClock clock = new();
    private VideoConfig? config;
    private Frame? earlyRecovery;
    private Frame? decodingRecovery;
    private uint? expected;
    private ulong gapSince, lastRequest, referenceStarted;
    private ulong waitingSince;
    private bool waiting = true;
    private volatile bool muted;
    private Exception? audioFailure;
    private int presented;

    internal ValueTask Configure(VideoConfig value, CancellationToken token) => configurations.Writer.WriteAsync(value, token);
    internal void Mute(bool value) => muted = value;

    internal void Run(CancellationToken token)
    {
        using var timer = new MultimediaTimer();
        using var gpu = Gpu.Create();
        using var renderer = new VideoPresenter(gpu, window);
        using var audio = new AudioPlayback(clock, error => Interlocked.CompareExchange(ref audioFailure, error, null));
        HardwareH264? decoder = null;
        var fpsAt = Wire.Now;
        try
        {
            while (!token.IsCancellationRequested)
            {
                var now = Wire.Now;
                if (Volatile.Read(ref audioFailure) is { } failure) throw new IOException("系统音频播放失败。", failure);
                audio.SetMuted(muted);
                while (link.Audio.TryRead(out var packet)) audio.Receive(Wire.ReadAudio(packet), now);
                audio.Tick(now);
                while (configurations.Reader.TryRead(out var value))
                {
                    if (config is not null && !Wire.After(value.Generation, config.Generation)) continue;
                    decoder?.Shutdown();
                    decoder = null;
                    config = value;
                    fragments.Reset(value.Generation);
                    Reset();
                    waitingSince = now;
                    decoder = HardwareH264.Open(gpu, false, value.Width, value.Height, Settings.Default);
                    configured(value);
                    if (earlyRecovery is { } early && early.Ref.Generation == value.Generation)
                    {
                        earlyRecovery = null;
                        ReceiveRecovery(early, now);
                    }
                }
                while (link.Recoveries.TryRead(out var recovery)) ReceiveRecovery(recovery, now);
                for (var i = 0; i < 300 && link.Video.TryRead(out var payload); i++)
                {
                    if (fragments.Receive(payload, now, fec) is { } frame) ReceiveFrame(frame, now);
                }
                if (decoder is not null)
                {
                    decoder.Pump(sample => Decoded(sample, Wire.Now));
                    now = Wire.Now;
                    if (gapSince != 0 && now - gapSince >= 45_000 || decodingRecovery is not null && referenceStarted != 0 && now - referenceStarted >= 400_000)
                    {
                        Request(now);
                        Reset();
                        decoder.Shutdown();
                        decoder = null;
                        decoder = HardwareH264.Open(gpu, false, config!.Width, config.Height, Settings.Default);
                    }
                    now = Wire.Now;
                    if (waiting && decodingRecovery is null && now - waitingSince >= 1_000_000) Request(now);
                    Drain(decoder, now);
                }
                IMFSample? image = null;
                while (presentation.TryPeek(out var queued) && Wire.Now >= queued.Due)
                {
                    image?.Dispose();
                    image = presentation.Dequeue().Sample;
                }
                if (image is not null)
                {
                    using (image)
                    using (var buffer = image.GetBufferByIndex(0))
                    using (var surface = buffer.QueryInterface<IMFDXGIBuffer>())
                    using (var texture = new ID3D11Texture2D(surface.GetResource(typeof(ID3D11Texture2D).GUID)))
                    {
                        if (renderer.Show(texture, surface.SubresourceIndex, config!.Width, config.Height)) presented++;
                    }
                }
                if (now - fpsAt >= 1_000_000)
                {
                    frameRate((int)((ulong)presented * 1_000_000 / (now - fpsAt)));
                    fpsAt = now;
                    presented = 0;
                }
                Thread.Sleep(1);
            }
        }
        finally { ClearPresentation(); decoder?.Shutdown(); }
    }

    private void ReceiveRecovery(Frame frame, ulong now)
    {
        if (config is null || Wire.After(frame.Ref.Generation, config.Generation))
        {
            if (earlyRecovery is not { } earlier || Wire.After(frame.Ref.Generation, earlier.Ref.Generation) ||
                frame.Ref.Generation == earlier.Ref.Generation && Wire.After(frame.Ref.Sequence, earlier.Ref.Sequence)) earlyRecovery = frame;
            return;
        }
        if (config.Generation != frame.Ref.Generation || expected is { } seq && !waiting && !Wire.After(frame.Ref.Sequence, seq - 1)) return;
        if (decodingRecovery is { } prior && !Wire.After(frame.Ref.Sequence, prior.Ref.Sequence)) return;
        decodingRecovery = frame;
        referenceStarted = 0;
        expected = null;
        gapSince = 0;
        waiting = true;
        reorder.Clear();
        clock.Due(frame.Pts, now);
    }

    private void ReceiveFrame(Frame frame, ulong now)
    {
        if (waiting || expected is not { } sequence) return;
        if (sequence != frame.Ref.Sequence && !Wire.After(frame.Ref.Sequence, sequence)) return;
        clock.Due(frame.Pts, now);
        if (reorder.Count < 8) reorder.TryAdd(frame.Ref.Sequence, frame);
        if (!reorder.ContainsKey(sequence) && gapSince == 0) gapSince = now;
    }

    private void Drain(HardwareH264 decoder, ulong now)
    {
        if (decodingRecovery is { } reference && referenceStarted == 0 && decoder.CanAccept)
        {
            if (Push(decoder, reference, true)) referenceStarted = now;
            return;
        }
        if (waiting) return;
        while (decoder.CanAccept && expected is { } sequence && reorder.TryGetValue(sequence, out var frame))
        {
            if (!Push(decoder, frame, false)) break;
            reorder.Remove(sequence);
            expected = sequence + 1;
            gapSince = 0;
        }
        if (reorder.Count > 0 && gapSince == 0 && expected is { } next && !reorder.ContainsKey(next)) gapSince = now;
    }

    private bool Push(HardwareH264 decoder, Frame frame, bool isRecovery)
    {
        if (!decoder.Decode(H264.AnnexB(frame.Payload, isRecovery ? config!.ParameterSets : null, isRecovery), frame.Pts, isRecovery)) return false;
        submitted.Enqueue(frame);
        return true;
    }

    private void Decoded(IMFSample sample, ulong now)
    {
        // krdesk/1 requires decode order to match presentation order. Some MFTs replace input timestamps.
        if (!submitted.TryDequeue(out var frame)) return;
        if (decodingRecovery is { } reference && frame.Ref == reference.Ref)
        {
            // The successful output must be a hardware surface before releasing dependent frames.
            using var buffer = sample.GetBufferByIndex(0);
            using var surface = buffer.QueryInterface<IMFDXGIBuffer>();
            control.Send(Message.KeyframeAck, frame.Ref);
            decodingRecovery = null;
            expected = frame.Ref.Sequence + 1;
            waiting = false;
        }
        if (waiting) return;
        var due = clock.Due(frame.Pts, now, observe: false);
        if (now > due && now - due > 55_000 && !frame.Keyframe) return;
        if (presentation.Count == 4) presentation.Dequeue().Sample.Dispose();
        System.Runtime.InteropServices.Marshal.AddRef(sample.NativePointer);
        presentation.Enqueue((new IMFSample(sample.NativePointer), due));
    }

    private void Request(ulong now)
    {
        if (lastRequest != 0 && now - lastRequest < 130_000) return;
        control.Send(Message.KeyframeRequest, new Empty());
        lastRequest = now;
    }

    private void Reset()
    {
        waiting = true;
        expected = null;
        decodingRecovery = null;
        referenceStarted = gapSince = 0;
        waitingSince = Wire.Now;
        reorder.Clear();
        submitted.Clear();
        ClearPresentation();
    }

    private void ClearPresentation()
    {
        while (presentation.TryDequeue(out var queued)) queued.Sample.Dispose();
    }
}
