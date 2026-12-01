using Proto = KRDesk.Protocol.Protobuf;
using System.IO;
using System.Threading.Channels;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Transport;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace KRDesk.Sessions;

internal sealed class ViewerVideo(ISessionConnection link, IControlChannel control, bool fec, nint window,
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
                while (link.Audio.TryRead(out var packet)) audio.Receive(packet, now);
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
        control.Send(Message.KeyframeRequest, new Proto.Empty());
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
