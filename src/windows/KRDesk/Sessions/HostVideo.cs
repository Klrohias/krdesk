using System.Threading.Channels;
using Google.Protobuf;
using KRDesk.Media;
using KRDesk.Network;
using KRDesk.Platform;
using DesktopApi = KRDesk.Platform.Desktop;

namespace KRDesk.Sessions;

internal sealed class HostVideo(Peer peer, Settings initial, bool parity, bool followup, ulong origin)
{
    private readonly Channel<Settings> changes = Channel.CreateBounded<Settings>(4);
    private readonly Channel<FrameRef> replies = Channel.CreateBounded<FrameRef>(new BoundedChannelOptions(4)
    {
        FullMode = BoundedChannelFullMode.DropOldest
    });
    private int keyframeNeeded = 1;

    internal void Change(Settings value)
    {
        if (!changes.Writer.TryWrite(value)) throw new IOException("画质请求过于频繁。");
    }

    internal void Request() => Interlocked.Exchange(ref keyframeNeeded, 1);
    internal void Acknowledge(FrameRef value) => replies.Writer.TryWrite(value);

    internal async Task Run(ScreenFrames screen, CancellationToken token)
    {
        var quality = initial;
        uint generation = 1, sequence = 0;
        bool freshEncoder = true;
        byte[][]? announced = null;
        int failedKeyframes = 0, followupFrames = 0;
        ulong next = Records.Now, lastImage = 0;
        byte[]? last = null;
        VideoCodec? encoder = new(true, screen.Width, screen.Height, quality);
        try
        {
            while (!token.IsCancellationRequested)
            {
                if (!DesktopApi.Available()) throw new DesktopUnavailableException();
                if (changes.Reader.TryRead(out var candidate))
                {
                    var result = Result.InvalidSettings;
                    if (Records.Valid(candidate))
                    {
                        if (candidate.Equals(quality)) result = Result.Accepted;
                        else
                        {
                            VideoCodec? replacement = null;
                            try { replacement = new(true, screen.Width, screen.Height, candidate); }
                            catch (Exception error) when (error is IOException or System.Runtime.InteropServices.COMException or SharpGen.Runtime.SharpGenException) { }
                            if (replacement is not null)
                            {
                                encoder.Dispose();
                                encoder = replacement;
                                quality = candidate;
                                generation++;
                                sequence = 0;
                                announced = null;
                                freshEncoder = true;
                                Request();
                                result = Result.Accepted;
                            }
                        }
                    }
                    await peer.Write(ControlType.SettingsResult, new Reply { Result = result, Settings = quality }, token);
                }

                ulong now = Records.Now;
                if (now < next)
                {
                    await Task.Delay(TimeSpan.FromMicroseconds(next - now), token);
                    continue;
                }
                ulong period = 1_000_000 / quality.Fps;
                next = Math.Max(now, next) + period;

                bool force = Interlocked.Exchange(ref keyframeNeeded, 0) != 0;
                if (force && (!freshEncoder || failedKeyframes != 0))
                {
                    encoder.Dispose();
                    encoder = new(true, screen.Width, screen.Height, quality);
                    freshEncoder = true;
                }

                var pixels = screen.Read();
                bool changed = last is null || !pixels.AsSpan().SequenceEqual(last);
                if (!force && !changed && followupFrames == 0 && now - lastImage < 500_000) continue;
                if (changed)
                {
                    last ??= new byte[pixels.Length];
                    pixels.CopyTo(last, 0);
                }
                if (encoder.Submit(pixels, now - origin, quality.Fps))
                {
                    lastImage = now;
                    if (followupFrames > 0) followupFrames--;
                }
                else if (force) Request();
                while (encoder.Read() is { } output)
                {
                    var encoded = Avc.FromEncoder(output.Data);
                    if (freshEncoder && !encoded.Keyframe)
                    {
                        if (++failedKeyframes >= 4) throw new IOException("H.264 编码器未产生关键帧。");
                        Request();
                        break;
                    }
                    failedKeyframes = 0;
                    if (freshEncoder)
                    {
                        var parameters = encoded.Parameters;
                        if (!HasParameters(parameters)) parameters = encoder.Parameters();
                        if (!HasParameters(parameters)) throw new IOException("H.264 编码器未提供 SPS/PPS。");
                        parameters = parameters.Where(nal => (nal[0] & 31) is 7 or 8).ToArray();
                        if (announced is null || announced.Length != parameters.Length ||
                            !announced.Zip(parameters).All(pair => pair.First.AsSpan().SequenceEqual(pair.Second)))
                        {
                            if (announced is not null) { generation++; sequence = 0; }
                            var config = new VideoConfig { Generation = generation, Codec = Codec.H264, Width = (uint)screen.Width, Height = (uint)screen.Height };
                            config.ParameterSets.AddRange(parameters.Select(ByteString.CopyFrom));
                            await peer.Write(ControlType.VideoConfig, config, token);
                            announced = parameters;
                        }
                    }
                    freshEncoder = false;

                    var frame = new VideoUnit(generation, sequence++, output.Timestamp, encoded.Keyframe, encoded.Payload);
                    if (frame.Keyframe)
                    {
                        if (await Recover(frame, quality.Bitrate, token))
                        {
                            if (followup) followupFrames = 4;
                        }
                        else Request();
                    }
                    else if (!await SendFrame(frame, token)) Request();
                }
            }
        }
        finally { encoder?.Dispose(); }
    }

    private static bool HasParameters(byte[][] units) => units.Any(nal => nal.Length > 1 && (nal[0] & 31) == 7)
        && units.Any(nal => nal.Length > 1 && (nal[0] & 31) == 8);

    private async Task<bool> Recover(VideoUnit frame, uint bitrate, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromMilliseconds(850) + TimeSpan.FromSeconds(frame.Data.Length * 8.0 / bitrate));
        var transfer = peer.SendRecovery(frame, deadline.Token);
        var match = MatchingReply();
        try
        {
            var finished = await Task.WhenAny(transfer, match);
            if (finished == transfer) await transfer;
            await match;
            return true;
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { return false; }
        catch (IOException) when (!peer.Closed.IsCompleted) { return false; }
        finally
        {
            await deadline.CancelAsync();
            try { await Task.WhenAll(transfer, match); }
            catch (Exception error) when (error is OperationCanceledException or IOException) { }
        }

        async Task MatchingReply()
        {
            while (!frame.Reference.Equals(await replies.Reader.ReadAsync(deadline.Token))) { }
        }
    }

    private async Task<bool> SendFrame(VideoUnit frame, CancellationToken token)
    {
        var packets = Packets.Fragment(frame, peer.DatagramLimit, parity);
        if (packets.Count == 0) return false;
        // A bounded burst keeps a lost or rescheduled frame from filling the unreliable queue.
        foreach (var burst in packets.Chunk(64))
        {
            var accepted = await Task.WhenAll(burst.Select(packet => peer.SendDatagram(packet, token)));
            if (accepted.Contains(false)) return false;
        }
        return true;
    }
}
