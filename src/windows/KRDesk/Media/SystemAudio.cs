using System.Threading.Channels;
using Concentus;
using Concentus.Enums;
using KRDesk.Network;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace KRDesk.Media;

internal static class SystemAudio
{
    private const int Rate = 48_000;
    private const int Samples = 480;
    private static readonly WaveFormat Stereo = new(Rate, 16, 2);

    internal static async Task Capture(Peer peer, ulong origin, CancellationToken token)
    {
        using var capture = new WasapiLoopbackCapture();
        using var encoder = OpusCodecFactory.CreateEncoder(Rate, 2, OpusApplication.OPUS_APPLICATION_AUDIO);
        encoder.Bitrate = 96_000;
        var buffer = new BufferedWaveProvider(capture.WaveFormat.AsStandardWaveFormat())
        {
            ReadFully = false, BufferDuration = TimeSpan.FromMilliseconds(120), DiscardOnBufferOverflow = true
        };
        ISampleProvider source = buffer.ToSampleProvider();
        if (source.WaveFormat.Channels == 1) source = source.ToStereo();
        else if (source.WaveFormat.Channels != 2) source = new FirstTwoChannels(source);
        if (source.WaveFormat.SampleRate != Rate) source = new WdlResamplingSampleProvider(source, Rate);
        var data = Channel.CreateBounded<Sound>(new BoundedChannelOptions(8) { FullMode = BoundedChannelFullMode.DropOldest });
        float[] pcm = new float[Samples * 2];
        byte[] encoded = new byte[Packets.MaximumDatagram - Packets.AudioHeader];
        int available = 0;
        uint sequence = 0;
        ulong next = 0, lastArrival = 0;
        capture.DataAvailable += (_, args) =>
        {
            if (token.IsCancellationRequested || args.BytesRecorded == 0) return;
            try
            {
                ulong now = Records.Now - origin;
                ulong duration = (ulong)args.BytesRecorded * 1_000_000 / (uint)capture.WaveFormat.AverageBytesPerSecond;
                if (lastArrival == 0 || now - lastArrival > 120_000)
                {
                    buffer.ClearBuffer();
                    available = 0;
                    next = Math.Max(next, now > duration ? now - duration : 0);
                }
                lastArrival = now;
                buffer.AddSamples(args.Buffer, 0, args.BytesRecorded);
                while ((available += source.Read(pcm, available, pcm.Length - available)) == pcm.Length)
                {
                    int length = encoder.Encode(pcm, Samples, encoded, encoded.Length);
                    if (length > 0) data.Writer.TryWrite(new(sequence++, next, encoded[..length]));
                    next += 10_000;
                    available = 0;
                }
            }
            catch (Exception error) { data.Writer.TryComplete(error); }
        };
        capture.RecordingStopped += (_, args) => data.Writer.TryComplete(args.Exception);
        capture.StartRecording();
        try
        {
            await foreach (var sound in data.Reader.ReadAllAsync(token))
                await peer.SendDatagram(Packets.Encode(sound), token);
        }
        finally { capture.StopRecording(); }
    }

    internal static async Task Play(ChannelReader<Sound> source, Func<bool> muted, CancellationToken token)
    {
        using var decoder = OpusCodecFactory.CreateDecoder(Rate, 2);
        using var output = new WasapiOut(NAudio.CoreAudioApi.AudioClientShareMode.Shared, false, 40);
        var buffer = new BufferedWaveProvider(Stereo) { ReadFully = true, BufferDuration = TimeSpan.FromMilliseconds(120), DiscardOnBufferOverflow = true };
        output.Init(buffer);
        output.Play();
        short[] pcm = new short[Samples * 2];
        byte[] bytes = new byte[Samples * 4];
        uint? last = null;
        await foreach (var sound in source.ReadAllAsync(token))
        {
            if (last is uint sequence && !Records.Newer(sound.Sequence, sequence)) continue;
            uint missing = last is uint prior ? sound.Sequence - prior - 1 : 0;
            last = sound.Sequence;
            if (muted()) buffer.ClearBuffer();
            try
            {
                for (int i = 0; i < Math.Min(2u, missing); i++) Append(decoder.Decode(ReadOnlySpan<byte>.Empty, pcm, Samples, false));
                Append(decoder.Decode(sound.Data, pcm, Samples, false));
            }
            catch (Concentus.OpusException) { }
        }

        void Append(int count)
        {
            if (muted() || count <= 0) return;
            Buffer.BlockCopy(pcm, 0, bytes, 0, count * 4);
            buffer.AddSamples(bytes, 0, count * 4);
        }
    }

    private sealed class FirstTwoChannels(ISampleProvider source) : ISampleProvider
    {
        private float[] samples = [];
        public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(source.WaveFormat.SampleRate, 2);

        public int Read(float[] target, int offset, int count)
        {
            int channels = source.WaveFormat.Channels;
            int length = count / 2 * channels;
            if (samples.Length < length) samples = new float[length];
            int frames = source.Read(samples, 0, length) / channels;
            for (int i = 0; i < frames; i++)
            {
                target[offset + 2 * i] = samples[channels * i];
                target[offset + 2 * i + 1] = samples[channels * i + 1];
            }
            return frames * 2;
        }
    }
}
