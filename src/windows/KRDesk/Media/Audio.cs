using System.Runtime.InteropServices;
using Concentus;
using Concentus.Enums;
using KRDesk.Protocol;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace KRDesk.Media;

internal sealed class PlayoutClock
{
    private readonly Lock mutex = new();
    private long offset = long.MaxValue;

    internal ulong Due(ulong pts, ulong arrival, bool observe = true)
    {
        lock (mutex)
        {
            if (pts > long.MaxValue / 10) throw Wire.Invalid("无效的媒体时间戳。");
            var sample = (long)arrival - (long)pts;
            if (offset == long.MaxValue) offset = sample;
            else if (observe) offset = Math.Min(offset + 5, sample);
            return (ulong)Math.Max(0, (long)pts + offset + 32_000);
        }
    }
}

internal sealed class AudioCapture : IDisposable
{
    internal const int Rate = 48_000, Samples = 480, Channels = 2;
    private readonly WasapiLoopbackCapture capture;
    private readonly IOpusEncoder encoder;
    private readonly BufferedWaveProvider source;
    private readonly ISampleProvider stereo;
    private readonly Action<AudioPacket> send;
    private readonly Action<Exception> failed;
    private readonly ulong origin;
    private readonly float[] pcm = new float[Samples * Channels];
    private readonly byte[] opus = new byte[Wire.MaxDatagram - Wire.AudioHeader];
    private int buffered;
    private uint sequence;
    private ulong nextPts;
    private ulong lastCallback;
    private volatile bool disposed;

    internal AudioCapture(ulong origin, Action<AudioPacket> send, Action<Exception> failed)
    {
        this.origin = origin;
        this.send = send;
        this.failed = failed;
        encoder = OpusCodecFactory.CreateEncoder(Rate, Channels, OpusApplication.OPUS_APPLICATION_AUDIO);
        try
        {
            encoder.Bitrate = 96_000;
            encoder.Complexity = 4;
            capture = new WasapiLoopbackCapture();
            source = new BufferedWaveProvider(capture.WaveFormat.AsStandardWaveFormat())
            {
                ReadFully = false, BufferDuration = TimeSpan.FromMilliseconds(150), DiscardOnBufferOverflow = true
            };
            var input = source.ToSampleProvider();
            if (input.WaveFormat.Channels == 1) input = input.ToStereo();
            else if (input.WaveFormat.Channels > 2) input = new StereoDownmix(input);
            stereo = input.WaveFormat.SampleRate == Rate ? input : new WdlResamplingSampleProvider(input, Rate);
            capture.DataAvailable += Capture;
            capture.RecordingStopped += Stopped;
            capture.StartRecording();
        }
        catch { Dispose(); throw; }
    }

    private void Capture(object? sender, WaveInEventArgs data)
    {
        if (disposed || data.BytesRecorded == 0) return;
        try
        {
            var now = Wire.Now - origin;
            var duration = (ulong)data.BytesRecorded * 1_000_000 / (uint)source.WaveFormat.AverageBytesPerSecond;
            var start = now > duration ? now - duration : 0;
            if (lastCallback == 0 || now - lastCallback > 100_000)
            {
                source.ClearBuffer();
                buffered = 0;
                if (lastCallback != 0 && start > nextPts) sequence += (uint)((start - nextPts) / 10_000);
                nextPts = start;
            }
            lastCallback = now;
            source.AddSamples(data.Buffer, 0, data.BytesRecorded);
            while (true)
            {
                buffered += stereo.Read(pcm, buffered, pcm.Length - buffered);
                if (buffered != pcm.Length) break;
                var length = encoder.Encode(pcm, Samples, opus, opus.Length);
                send(new AudioPacket(sequence++, nextPts, opus.AsSpan(0, length).ToArray()));
                nextPts += 10_000;
                buffered = 0;
            }
        }
        catch (Exception error) { if (!disposed) failed(error); }
    }

    private void Stopped(object? sender, StoppedEventArgs args)
    {
        if (!disposed && args.Exception is { } error) failed(error);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        capture?.Dispose();
        encoder.Dispose();
    }

    private sealed class StereoDownmix(ISampleProvider input) : ISampleProvider
    {
        private float[] intermediate = [];
        public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(input.WaveFormat.SampleRate, Channels);

        public int Read(float[] destination, int offset, int count)
        {
            var channels = input.WaveFormat.Channels;
            var needed = count / Channels * channels;
            if (intermediate.Length < needed) intermediate = new float[needed];
            var frames = input.Read(intermediate, 0, needed) / channels;
            for (var i = 0; i < frames; i++)
            {
                var start = i * channels;
                var left = intermediate[start];
                var right = intermediate[start + 1];
                for (var extra = 2; extra < channels; extra++)
                {
                    left += intermediate[start + extra] * 0.35f;
                    right += intermediate[start + extra] * 0.35f;
                }
                destination[offset + i * 2] = Math.Clamp(left, -1, 1);
                destination[offset + i * 2 + 1] = Math.Clamp(right, -1, 1);
            }
            return frames * Channels;
        }
    }
}

internal sealed class AudioPlayback : IDisposable
{
    private readonly IOpusDecoder decoder = OpusCodecFactory.CreateDecoder(AudioCapture.Rate, AudioCapture.Channels);
    private readonly BufferedWaveProvider buffer = new(WaveFormat.CreateIeeeFloatWaveFormat(AudioCapture.Rate, AudioCapture.Channels))
    {
        BufferDuration = TimeSpan.FromMilliseconds(90), DiscardOnBufferOverflow = true
    };
    private readonly WasapiOut output;
    private readonly PlayoutClock clock;
    private readonly Action<Exception> failed;
    private readonly float[] pcm = new float[AudioCapture.Samples * AudioCapture.Channels];
    private readonly byte[] bytes = new byte[AudioCapture.Samples * AudioCapture.Channels * sizeof(float)];
    private readonly Dictionary<uint, AudioPacket> queue = [];
    private uint? next;
    private ulong due;
    private int missing;
    private volatile bool muted;
    private volatile bool disposed;

    internal AudioPlayback(PlayoutClock clock, Action<Exception> failed)
    {
        this.clock = clock;
        this.failed = failed;
        try
        {
            output = new WasapiOut(AudioClientShareMode.Shared, true, 20);
            output.PlaybackStopped += Stopped;
            output.Init(buffer);
            output.Play();
        }
        catch { Dispose(); throw; }
    }

    internal void SetMuted(bool value) => muted = value;

    internal void Receive(AudioPacket packet, ulong now)
    {
        var playout = clock.Due(packet.Pts, now);
        if (now > playout && now - playout > 45_000) return;
        if (next is { } sequence && packet.Sequence != sequence && !Wire.After(packet.Sequence, sequence)) return;
        if (next is null || unchecked(packet.Sequence - next.Value) > 25)
        {
            queue.Clear();
            decoder.ResetState();
            next = packet.Sequence;
            due = playout > 12_000 ? playout - 12_000 : 0;
            missing = 0;
        }
        if (queue.Count < 24) queue.TryAdd(packet.Sequence, packet);
    }

    internal void Tick(ulong now)
    {
        for (var iteration = 0; iteration < 4 && next is { } sequence && now >= due; iteration++)
        {
            if (queue.Remove(sequence, out var packet))
            {
                missing = 0;
                int count;
                try { count = decoder.Decode(packet.Payload, pcm, AudioCapture.Samples, false); }
                catch (OpusException) { count = decoder.Decode(ReadOnlySpan<byte>.Empty, pcm, AudioCapture.Samples, false); }
                if (count != AudioCapture.Samples) Array.Clear(pcm);
            }
            else
            {
                if (++missing > 6) { next = null; queue.Clear(); return; }
                _ = decoder.Decode(ReadOnlySpan<byte>.Empty, pcm, AudioCapture.Samples, false);
            }
            if (muted) Array.Clear(pcm);
            MemoryMarshal.AsBytes(pcm.AsSpan()).CopyTo(bytes);
            if (now - due < 35_000 && buffer.BufferedDuration < TimeSpan.FromMilliseconds(40)) buffer.AddSamples(bytes, 0, bytes.Length);
            next = sequence + 1;
            due += 10_000;
        }
    }

    private void Stopped(object? sender, StoppedEventArgs args)
    {
        if (!disposed && args.Exception is { } error) failed(error);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        output?.Dispose();
        decoder.Dispose();
    }
}
