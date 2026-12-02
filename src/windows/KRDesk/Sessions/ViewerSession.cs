using Proto = KRDesk.Protocol.Protobuf;
using System.IO;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Transport;

namespace KRDesk.Sessions;

internal sealed class ViewerSession
{
    private readonly ISessionConnection link;
    private readonly IControlChannel control;
    private readonly ViewerVideo media;
    private volatile bool running;
    private uint pingSequence;
    private uint lastPing;
    private ulong pingTime;
    private readonly Lock pingLock = new();
    internal Settings Settings { get; private set; }
    internal event Action<Proto.Reply>? SettingsChanged;
    internal event Action<VideoConfig>? Configured;
    internal event Action<int>? FrameRate;
    internal event Action<double>? RoundTrip;

    private ViewerSession(ISessionConnection link, IControlChannel control, Settings applied, bool fec, nint window)
    {
        this.link = link;
        this.control = control;
        Settings = applied;
        media = new ViewerVideo(link, control, fec, window, config => Configured?.Invoke(config), rate => FrameRate?.Invoke(rate));
    }

    internal static async Task<ViewerSession> Open(ConnectSession connect, string code, Settings settings, nint window,
        Action verified, CancellationToken token)
    {
        var connection = await connect(token);
        try
        {
            verified();
            var control = await connection.Control(token);
            control.Send(Message.Hello, new Proto.Hello
            {
                Codecs = { Wire.H264 }, Settings = ControlPayload.EncodeSettings(settings),
                Features = { Wire.Xor, "recovery-followup" }
            });
            var record = await control.Records.ReadAsync(token);
            if (record.Type == Message.AuthResult)
            {
                var rejection = record.Read<Proto.Reply>();
                if (rejection.Result == Result.Accepted) throw Wire.Invalid();
                throw new IOException(Describe(rejection.Result));
            }
            if (record.Type != Message.Welcome) throw Wire.Invalid();
            var welcome = record.Read<Proto.Welcome>();
            if (welcome.Codec != Wire.H264) throw new IOException("远程设备选择了 Windows 版不支持的视频编码。");
            if (!connection.SupportsVideo) throw new IOException("当前连接未协商出可用于串流的 QUIC 数据报容量。");
            control.Send(Message.Authenticate, new Proto.Authentication { Code = code });
            record = await control.Records.ReadAsync(token);
            if (record.Type != Message.AuthResult) throw Wire.Invalid();
            var result = record.Read<Proto.Reply>();
            if (result.Result != Result.Accepted) throw new IOException(Describe(result.Result));
            if (result.Settings is null) throw Wire.Invalid();
            var applied = ControlPayload.DecodeSettings(result.Settings);
            if (!applied.Supported) throw Wire.Invalid();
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
                    control.Send(Message.Close, new Proto.Empty(), fin: true);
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
                    var reply = record.Read<Proto.Reply>();
                    if (reply.Settings is null) throw Wire.Invalid();
                    var settings = ControlPayload.DecodeSettings(reply.Settings);
                    if (!settings.Supported) throw Wire.Invalid();
                    Settings = settings;
                    SettingsChanged?.Invoke(reply);
                    break;
                case Message.Status:
                    if (record.Read<Proto.Status>().Desktop == DesktopState.Unavailable) throw new IOException(Describe(Result.Unavailable));
                    break;
                case Message.Pong:
                    var clock = record.Read<Proto.Clock>();
                    lock (pingLock) if (clock.Sequence == lastPing) RoundTrip?.Invoke((Wire.Now - pingTime) / 1000.0);
                    break;
                case Message.Close:
                    _ = record.Read<Proto.Empty>();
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
                control.Send(Message.Ping, new Proto.Clock { Sequence = lastPing });
            }
        }
    }

    internal void Input(Input input) => Send(Message.Input, input);
    internal void Pointer(Pointer pointer) { if (running) link.SendPointer(pointer); }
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
