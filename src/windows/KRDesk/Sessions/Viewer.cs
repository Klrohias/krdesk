using System.Threading.Channels;
using KRDesk.Media;
using KRDesk.Network;

namespace KRDesk.Sessions;

internal sealed class Viewer : IAsyncDisposable
{
    private readonly Peer peer;
    private readonly bool parity;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Channel<Input> inputs = Channel.CreateBounded<Input>(128);
    private readonly Channel<Pointer> positions = Latest<Pointer>(1);
    private readonly Channel<Settings> quality = Channel.CreateBounded<Settings>(1);
    private readonly Channel<Sound> audio = Latest<Sound>(16);
    private readonly ViewerVideo video;
    private readonly Lock shutdown = new();
    private Task? run, disposal;
    private volatile bool muted;
    private int overflow;
    internal bool TextInput { get; }
    internal Settings Initial { get; }

    private Viewer(Peer peer, Reply reply, Welcome welcome)
    {
        this.peer = peer;
        Initial = reply.Settings;
        parity = welcome.Features.Contains("xor8");
        TextInput = welcome.Features.Contains("text-input");
        video = new(peer, parity);
    }

    internal static async Task<Viewer> Connect(Func<CancellationToken, Task<Peer>> connect, string code,
        Settings requested, Action verified, CancellationToken token)
    {
        var peer = await connect(token);
        try
        {
            verified();
            var hello = new Hello { Settings = requested, Codecs = { Codec.H264 } };
            hello.Features.AddRange(["xor8", "text-input", "recovery-followup"]);
            await peer.Write(ControlType.Hello, hello, token);
            var first = await peer.Read(token);
            if (first.Type == ControlType.AuthResult) throw Rejection(first.Parse(Reply.Parser).Result);
            if (first.Type != ControlType.Welcome) throw new InvalidDataException("等待 Welcome 时收到意外消息。");
            var welcome = first.Parse(Welcome.Parser);
            if (welcome.Codec != Codec.H264) throw new IOException("远端选择了不支持的视频编码。");
            await peer.Write(ControlType.Authenticate, new Authentication { Code = code }, token);
            var second = await peer.Read(token);
            if (second.Type != ControlType.AuthResult) throw new InvalidDataException("等待 AuthResult 时收到意外消息。");
            var reply = second.Parse(Reply.Parser);
            if (reply.Result != Result.Accepted) throw Rejection(reply.Result);
            if (!Records.Valid(reply.Settings)) throw new InvalidDataException("远端返回了无效的画质。");
            return new(peer, reply, welcome);
        }
        catch
        {
            await peer.DisposeAsync();
            throw;
        }
    }

    internal Task Start(Action<DecodedPicture> picture,
        Action<Reply> settings, Action<string> statistics, Action<string> warning)
    {
        lock (shutdown)
        {
            if (disposal is not null) throw new ObjectDisposedException(nameof(Viewer));
            return run ??= Task.Run(() => Run(picture, settings, statistics, warning));
        }
    }

    internal void Send(Input input)
    {
        if (lifetime.IsCancellationRequested) return;
        if (!inputs.Writer.TryWrite(input))
        {
            Interlocked.Exchange(ref overflow, 1);
            lifetime.Cancel();
        }
    }

    internal void Move(Pointer point) => positions.Writer.TryWrite(point);
    internal bool Change(Settings settings) => Records.Valid(settings) && quality.Writer.TryWrite(settings);
    internal void Mute(bool enabled) => muted = enabled;

    private async Task Run(Action<DecodedPicture> picture,
        Action<Reply> settings, Action<string> statistics, Action<string> warning)
    {
        var token = lifetime.Token;
        var control = Control(settings, token);
        var datagrams = ReadDatagrams(token);
        var streams = peer.ReadStreams(video.Recovery, token);
        var decoder = Task.Run(() => video.Run(picture, token), token);
        var pointer = WritePointer(token);
        var input = WriteInput(token);
        var settingsWriter = WriteSettings(token);
        var heartbeats = Heartbeat(statistics, token);
        var output = Task.Run(async () =>
        {
            try { await SystemAudio.Play(audio.Reader, () => muted, token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            catch (Exception error) { warning($"系统音频播放失败：{error.GetBaseException().Message}"); }
        }, token);
        Task[] active = [control, datagrams, streams, decoder, pointer, input, settingsWriter, heartbeats];
        try
        {
            var completed = await Task.WhenAny(active);
            await completed;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Meziantou.Framework.MsQuic.MsQuicException error) when (error.ApplicationErrorCode == 0) { }
        finally
        {
            await lifetime.CancelAsync();
            try { await Task.WhenAll(active.Append(output)); }
            catch (Exception) { }
        }
        if (Volatile.Read(ref overflow) != 0) throw new IOException("远程输入队列已满，会话已结束。");
    }

    private long pingAt;
    private uint pingSequence;
    private double rttMs;

    private async Task Control(Action<Reply> settings, CancellationToken token)
    {
        while (true)
        {
            var record = await peer.Read(token);
            switch (record.Type)
            {
                case ControlType.VideoConfig: video.Configure(record.Parse(VideoConfig.Parser)); break;
                case ControlType.SettingsResult:
                    var reply = record.Parse(Reply.Parser);
                    if (!Records.Valid(reply.Settings)) throw new InvalidDataException("远端返回了无效的画质。");
                    settings(reply);
                    break;
                case ControlType.Pong:
                    if (record.Parse(Clock.Parser).Sequence == Volatile.Read(ref pingSequence))
                        Volatile.Write(ref rttMs, (Records.Now - (ulong)Volatile.Read(ref pingAt)) / 1000.0);
                    break;
                case ControlType.Status:
                    if (record.Parse(Status.Parser).Desktop == KRDesk.Protocol.Protobuf.Desktop.Unavailable)
                        throw new IOException("远端桌面不可用。");
                    break;
                case ControlType.Close: _ = record.Parse(Empty.Parser); return;
                default: throw new InvalidDataException("观看过程中收到意外的控制消息。");
            }
        }
    }

    private async Task ReadDatagrams(CancellationToken token)
    {
        while (true)
        {
            var bytes = await peer.ReadDatagram(token);
            if (bytes.Length is < 1 or > Packets.MaximumDatagram) continue;
            if (bytes[0] is 1 or 2) video.Packet(bytes);
            else if (bytes[0] == 3 && bytes.Length > Packets.AudioHeader) audio.Writer.TryWrite(Packets.ReadSound(bytes));
        }
    }

    private async Task WriteInput(CancellationToken token)
    {
        await foreach (var input in inputs.Reader.ReadAllAsync(token)) await peer.Write(ControlType.Input, input, token);
    }

    private async Task WriteSettings(CancellationToken token)
    {
        await foreach (var value in quality.Reader.ReadAllAsync(token)) await peer.Write(ControlType.Settings, value, token);
    }

    private async Task WritePointer(CancellationToken token)
    {
        await foreach (var point in positions.Reader.ReadAllAsync(token)) await peer.SendDatagram(Packets.Encode(point), token);
    }

    private async Task Heartbeat(Action<string> statistics, CancellationToken token)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(2));
        while (await timer.WaitForNextTickAsync(token))
        {
            var frames = video.ConsumePictureCount();
            statistics($"{frames / 2.0:0.#} fps · {Volatile.Read(ref rttMs):0} ms RTT");
            Volatile.Write(ref pingAt, (long)Records.Now);
            var sequence = Volatile.Read(ref pingSequence) + 1;
            Volatile.Write(ref pingSequence, sequence);
            await peer.Write(ControlType.Ping, new Clock { Sequence = sequence }, token);
        }
    }

    internal static Channel<T> Latest<T>(int count) => Channel.CreateBounded<T>(new BoundedChannelOptions(count)
    {
        SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest
    });

    public ValueTask DisposeAsync()
    {
        lock (shutdown) return new(disposal ??= DisposeSession());
    }

    private async Task DisposeSession()
    {
        try
        {
            if (run is { IsCompleted: false })
            {
                using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(1));
                try { await peer.Write(ControlType.Input, new Input { ReleaseAll = new() }, deadline.Token); }
                catch (Exception error) when (error is IOException or OperationCanceledException) { }
                await peer.Finish(ControlType.Close, new Empty());
            }
        }
        finally
        {
            await lifetime.CancelAsync();
            try { if (run is not null) await run; }
            catch (Exception) { }
            await peer.DisposeAsync();
            lifetime.Dispose();
        }
    }

    private static IOException Rejection(Result reason) => new(reason switch
    {
        Result.InvalidCode => "验证码不正确。",
        Result.Throttled => "尝试次数过多，请稍后重试。",
        Result.Busy => "被控端正在进行另一场会话。",
        Result.InvalidSettings => "被控端不支持当前画质。",
        Result.Unsupported => "被控端不支持 H.264 串流。",
        Result.Unavailable => "远端桌面不可用。",
        _ => "被控端拒绝了连接。"
    });
}
