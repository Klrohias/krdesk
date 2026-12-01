using Proto = KRDesk.Protocol.Protobuf;
using System.IO;
using System.Threading.Channels;
using KRDesk.Desktop;
using KRDesk.Media;
using KRDesk.Protocol;
using KRDesk.Transport;
using Vortice.MediaFoundation;

namespace KRDesk.Sessions;

internal sealed class HostVideo(ISessionConnection link, IControlChannel control, Settings initial, bool fec) : IDisposable
{
    private readonly Channel<(Settings Value, TaskCompletionSource<Proto.Reply> Completion)> updates = Channel.CreateBounded<(Settings, TaskCompletionSource<Proto.Reply>)>(1);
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

    internal async Task<Proto.Reply> Change(Settings value, CancellationToken token)
    {
        var completion = new TaskCompletionSource<Proto.Reply>(TaskCreationOptions.RunContinuationsAsynchronously);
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
                if (!token.IsCancellationRequested && WindowsDesktop.Available()) link.SendAudio(packet);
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

    private void Apply((Settings Value, TaskCompletionSource<Proto.Reply> Completion) update, DesktopCapture capture, ref HardwareH264 encoder)
    {
        if (!update.Value.Supported)
        {
            Complete(Result.InvalidSettings);
            return;
        }
        if (update.Value != settings)
        {
            HardwareH264 replacement;
            try { replacement = HardwareH264.Open(capture.Gpu, true, capture.Width, capture.Height, update.Value); }
            catch
            {
                Complete(Result.InvalidSettings);
                return;
            }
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
        Complete(Result.Accepted);

        void Complete(Result result) => update.Completion.TrySetResult(new()
        {
            Result = result,
            Settings = ControlPayload.EncodeSettings(settings)
        });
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
        else if (!link.SendVideo(frame, fec)) needsKeyframe = true;
    }

    public void Dispose() => updates.Writer.TryComplete();
}
