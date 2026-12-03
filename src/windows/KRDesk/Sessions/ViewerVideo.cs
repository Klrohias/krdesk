using System.Threading.Channels;
using KRDesk.Media;
using KRDesk.Network;

namespace KRDesk.Sessions;

internal sealed record DecodedPicture(uint Generation, int Width, int Height, byte[] Pixels);

internal sealed class ViewerVideo(Peer peer, bool parity)
{
    private readonly Channel<VideoConfig> configurations = Channel.CreateBounded<VideoConfig>(4);
    private readonly Channel<VideoUnit> recovery = Viewer.Latest<VideoUnit>(2);
    private readonly Channel<byte[]> video = Viewer.Latest<byte[]>(512);
    private readonly Channel<bool> wake = Viewer.Latest<bool>(1);
    private int pictures;

    internal int ConsumePictureCount() => Interlocked.Exchange(ref pictures, 0);

    internal void Configure(VideoConfig config)
    {
        if (!configurations.Writer.TryWrite(config)) throw new InvalidDataException("视频配置更新过于频繁。");
        wake.Writer.TryWrite(true);
    }

    internal void Packet(byte[] bytes)
    {
        video.Writer.TryWrite(bytes);
        wake.Writer.TryWrite(true);
    }

    internal void Recovery(VideoUnit frame)
    {
        recovery.Writer.TryWrite(frame);
        wake.Writer.TryWrite(true);
    }

    internal async Task Run(Action<DecodedPicture> render, CancellationToken token)
    {
        var packets = new VideoAssembler();
        var queue = new Dictionary<uint, VideoUnit>(8);
        VideoCodec? decoder = null;
        VideoConfig? configuration = null;
        VideoUnit? early = null, reference = null;
        uint? expected = null, newestSubmitted = null;
        ulong gap = 0, recoveryDeadline = 0, requestAt = 0, progress = 0;
        bool ask = false, reliable = false;
        try
        {
            while (!token.IsCancellationRequested)
            {
                ulong now = Records.Now;
                while (configurations.Reader.TryRead(out var announced))
                {
                    Validate(announced);
                    if (configuration is not null && !Records.Newer(announced.Generation, configuration.Generation)) continue;
                    configuration = announced;
                    newestSubmitted = null;
                    Reset();
                    requestAt = now + 850_000;
                    progress = now + 2_000_000;
                    packets.Reset(announced.Generation);
                    if (early is VideoUnit pending && pending.Generation == announced.Generation)
                    {
                        reference = pending;
                        reliable = true;
                        early = null;
                    }
                }
                while (recovery.Reader.TryRead(out var incoming))
                {
                    if (configuration is null || Records.Newer(incoming.Generation, configuration.Generation))
                    {
                        if (early is not VideoUnit existing || Records.Newer(incoming.Generation, existing.Generation) ||
                            incoming.Generation == existing.Generation && Records.Newer(incoming.Sequence, existing.Sequence)) early = incoming;
                    }
                    else if (incoming.Generation == configuration.Generation &&
                        (newestSubmitted is null || Records.Newer(incoming.Sequence, newestSubmitted.Value)) &&
                        (reference is null || Records.Newer(incoming.Sequence, reference.Value.Sequence) ||
                            !reliable && incoming.Sequence == reference.Value.Sequence))
                    {
                        reference = incoming;
                        reliable = true;
                        expected = null;
                        gap = 0;
                        queue.Clear();
                    }
                }
                for (int i = 0; i < 256 && video.Reader.TryRead(out var bytes); i++)
                {
                    if (configuration is null || packets.Receive(bytes, now, parity) is not VideoUnit frame) continue;
                    if (progress == 0) progress = now + 2_000_000;
                    if (reference is null && frame.Keyframe &&
                        (newestSubmitted is null || Records.Newer(frame.Sequence, newestSubmitted.Value)) &&
                        (expected is null || frame.Sequence == expected || Records.Newer(frame.Sequence, expected.Value)))
                    {
                        reference = frame;
                        reliable = false;
                        expected = null;
                        gap = 0;
                        queue.Clear();
                        continue;
                    }
                    uint? next = expected ?? (reference is VideoUnit pending ? pending.Sequence + 1 : null);
                    if (next is uint sequence)
                    {
                        if (unchecked(frame.Sequence - sequence) < 8) queue.TryAdd(frame.Sequence, frame);
                        else if (expected is not null && Records.Newer(frame.Sequence, sequence) && gap == 0) gap = now;
                    }
                    if (expected is uint missing && queue.Count > 0 && !queue.ContainsKey(missing) && gap == 0) gap = now;
                }

                if (decoder is not null && configuration is not null)
                {
                    try
                    {
                        if (reference is VideoUnit keyframe && decoder.Submit(Avc.ToDecoder(keyframe, configuration), keyframe.Timestamp))
                        {
                            if (reliable) await peer.Write(ControlType.KeyframeAck, keyframe.Reference, token);
                            expected = keyframe.Sequence + 1;
                            newestSubmitted = keyframe.Sequence;
                            reference = null;
                            ask = false;
                            recoveryDeadline = now + 700_000;
                        }
                        while (expected is uint sequence && queue.TryGetValue(sequence, out var frame) &&
                            decoder.Submit(Avc.ToDecoder(frame, configuration), frame.Timestamp))
                        {
                            queue.Remove(sequence);
                            expected = sequence + 1;
                            newestSubmitted = sequence;
                            gap = 0;
                        }
                        if (gap == 0 && expected is uint next && queue.Count > 0 && !queue.ContainsKey(next)) gap = now;
                        for (int i = 0; i < 8 && decoder.Read() is { } image; i++)
                        {
                            recoveryDeadline = 0;
                            if (progress != 0) progress = now + 2_000_000;
                            Interlocked.Increment(ref pictures);
                            render(new(configuration.Generation, (int)configuration.Width, (int)configuration.Height, image.Data));
                        }
                    }
                    catch (Exception error) when (error is InvalidDataException or OverflowException or SharpGen.Runtime.SharpGenException)
                    {
                        Reset();
                        requestAt = now;
                    }
                    if (gap != 0 && now - gap >= 55_000 || recoveryDeadline != 0 && now >= recoveryDeadline ||
                        progress != 0 && now >= progress && recoveryDeadline == 0)
                    {
                        Reset();
                        requestAt = now;
                    }
                    if (ask && now >= requestAt)
                    {
                        await peer.Write(ControlType.KeyframeRequest, new Empty(), token);
                        requestAt = now + 500_000;
                    }
                }
                if (video.Reader.TryPeek(out _) || configurations.Reader.TryPeek(out _) || recovery.Reader.TryPeek(out _)) continue;
                using var tick = CancellationTokenSource.CreateLinkedTokenSource(token);
                tick.CancelAfter(TimeSpan.FromMilliseconds(20));
                try { await wake.Reader.ReadAsync(tick.Token); }
                catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
            }
        }
        finally { decoder?.Dispose(); }

        void Reset()
        {
            decoder?.Dispose();
            decoder = null;
            if (configuration is not null) decoder = new(false, (int)configuration.Width, (int)configuration.Height);
            queue.Clear();
            expected = null;
            reference = null;
            reliable = false;
            gap = recoveryDeadline = progress = 0;
            ask = true;
        }
    }

    private static void Validate(VideoConfig config)
    {
        if (config.Codec != Codec.H264 || config.Width is < 2 or > 4096 || config.Height is < 2 or > 4096 ||
            config.Width % 2 != 0 || config.Height % 2 != 0 || config.ParameterSets.Count is < 2 or > 32 ||
            config.ParameterSets.Any(bytes => bytes.Length is < 2 or > 16_384 || (bytes[0] & 31) is not (7 or 8)) ||
            !config.ParameterSets.Any(bytes => (bytes[0] & 31) == 7) || !config.ParameterSets.Any(bytes => (bytes[0] & 31) == 8))
            throw new InvalidDataException("远端视频配置无效或超出支持范围。");
    }
}
