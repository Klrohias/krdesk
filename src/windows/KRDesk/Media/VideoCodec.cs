using System.Runtime.InteropServices;
using Vortice.MediaFoundation;
using static Vortice.MediaFoundation.MediaFactory;

namespace KRDesk.Media;

internal sealed class VideoCodec : IDisposable
{
    private const int NeedInput = unchecked((int)0xc00d6d72);
    private const int FormatChange = unchecked((int)0xc00d6d61);
    private const int NotAccepting = unchecked((int)0xc00d36b5);
    private static readonly Guid Encoder = new("6ca50344-051a-4ded-9779-a43305165e35");
    private static readonly Guid Decoder = new("62ce7e72-4c71-4d20-b15d-452831a87d9d");
    private static readonly Guid LowLatency = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    private static readonly Lazy<nint> Runtime = new(StartRuntime);
    private readonly IMFTransform transform;
    private readonly bool encoding;
    private readonly int width, height;
    private int stride, codedHeight;
    private OutputStreamInfo output;

    internal VideoCodec(bool encoding, int width, int height, Settings? settings = null)
    {
        _ = Runtime.Value;
        this.encoding = encoding;
        this.width = width;
        this.height = height;
        stride = width;
        codedHeight = height;
        var clsid = encoding ? Encoder : Decoder;
        var iid = typeof(IMFTransform).GUID;
        Marshal.ThrowExceptionForHR(CoCreateInstance(in clsid, 0, 1, in iid, out var pointer));
        transform = new(pointer);
        try
        {
            using var attributes = transform.Attributes;
            _ = attributes.Set(LowLatency, 1u);
            using var compressed = MediaType(VideoFormatGuids.H264, settings?.Fps ?? 0);
            if (encoding)
            {
                compressed.Set(MediaTypeAttributeKeys.AvgBitrate, settings!.Bitrate).CheckError();
                compressed.Set(MediaTypeAttributeKeys.Mpeg2Profile, 66u).CheckError();
                transform.SetOutputType(0, compressed, 0);
                using var raw = MediaType(VideoFormatGuids.NV12, settings.Fps);
                transform.SetInputType(0, raw, 0);
            }
            else
            {
                transform.SetInputType(0, compressed, 0);
                SelectOutput();
            }
            output = transform.GetOutputStreamInfo(0);
            transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, 0);
            transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, 0);
        }
        catch { transform.Dispose(); throw; }
    }

    internal byte[][] Parameters()
    {
        using var type = transform.GetOutputCurrentType(0);
        var key = MediaTypeAttributeKeys.MpegSequenceHeader;
        return type.GetBlobSize(key, out uint bytes).Success && bytes is > 0 and <= Records.MaximumBody
            ? Avc.Parameters(type.GetBlob(key)) : [];
    }

    internal bool Submit(byte[] bytes, ulong timestamp, uint fps = 0)
    {
        using var sample = MFCreateSample();
        using var buffer = MFCreateMemoryBuffer(bytes.Length);
        buffer.Lock(out var pointer, out _, out _);
        try { Marshal.Copy(bytes, 0, pointer, bytes.Length); }
        finally { buffer.Unlock(); }
        buffer.CurrentLength = bytes.Length;
        sample.AddBuffer(buffer);
        sample.SampleTime = checked((long)timestamp * 10);
        if (fps != 0) sample.SampleDuration = 10_000_000 / fps;
        try { transform.ProcessInput(0, sample, 0); }
        catch (Exception error) when (error.HResult == NotAccepting) { return false; }
        return true;
    }

    internal (ulong Timestamp, byte[] Data)? Read()
    {
        for (int changes = 0; changes < 4; changes++)
        {
            using var sample = (output.Flags & 0x300) != 0 ? null : MFCreateSample();
            if (sample is not null)
            {
                int size = Math.Max(1, output.Size);
                if (size > 32 * 1024 * 1024) throw new IOException("视频输出缓冲区过大。");
                using var buffer = MFCreateMemoryBuffer(size);
                sample.AddBuffer(buffer);
            }
            var data = new OutputDataBuffer { StreamID = 0, Sample = sample };
            var result = transform.ProcessOutput(ProcessOutputFlags.None, 1, ref data, out _);
            try
            {
                if (result.Code == NeedInput) return null;
                if (result.Code == FormatChange)
                {
                    SelectOutput();
                    output = transform.GetOutputStreamInfo(0);
                    continue;
                }
                result.CheckError();
                if (data.Sample is null) return null;
                using var buffer = data.Sample.ConvertToContiguousBuffer();
                buffer.Lock(out var address, out _, out int length);
                try
                {
                    if (length is < 1 or > 32 * 1024 * 1024) throw new IOException("视频输出大小无效。");
                    var bytes = new byte[length];
                    Marshal.Copy(address, bytes, 0, length);
                    if (!encoding) bytes = ScreenFrames.ToBgra(bytes, width, height, stride, codedHeight);
                    return ((ulong)Math.Max(0, data.Sample.SampleTime / 10), bytes);
                }
                finally { buffer.Unlock(); }
            }
            finally
            {
                if (data.Sample is not null && !ReferenceEquals(data.Sample, sample)) data.Sample.Dispose();
                data.Events?.Dispose();
            }
        }
        throw new IOException("Media Foundation 无法确定视频输出格式。");
    }

    private void SelectOutput()
    {
        if (encoding)
        {
            using var type = transform.GetOutputAvailableType(0, 0);
            transform.SetOutputType(0, type, 0);
            return;
        }
        for (int index = 0; index < 32; index++)
        {
            using var type = transform.GetOutputAvailableType(0, index);
            if (type.GetGUID(MediaTypeAttributeKeys.Subtype) != VideoFormatGuids.NV12) continue;
            int codedWidth = width;
            codedHeight = height;
            if (type.GetUInt64(MediaTypeAttributeKeys.FrameSize, out ulong size).Success)
            {
                codedWidth = checked((int)(size >> 32));
                codedHeight = checked((int)(size & uint.MaxValue));
            }
            if (codedWidth < width || codedHeight < height || codedWidth > 4096 || codedHeight > 4096 || codedHeight % 2 != 0)
                throw new InvalidDataException("H.264 解码器输出尺寸与视频配置不匹配。");
            stride = type.GetUInt32(MediaTypeAttributeKeys.DefaultStride, out uint value).Success ? checked((int)value) : codedWidth;
            if (stride < codedWidth || stride > 8192 || stride % 2 != 0)
                throw new InvalidDataException("H.264 解码器提供了无效的 NV12 行跨度。");
            transform.SetOutputType(0, type, 0);
            return;
        }
        throw new IOException("H.264 解码器无法输出 NV12。");
    }

    private IMFMediaType MediaType(Guid subtype, uint fps)
    {
        var type = MFCreateMediaType();
        try
        {
            type.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video).CheckError();
            type.Set(MediaTypeAttributeKeys.Subtype, subtype).CheckError();
            type.Set(MediaTypeAttributeKeys.InterlaceMode, 2u).CheckError();
            MFSetAttributeSize(type, MediaTypeAttributeKeys.FrameSize, (uint)width, (uint)height).CheckError();
            MFSetAttributeRatio(type, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1).CheckError();
            if (fps != 0) MFSetAttributeRatio(type, MediaTypeAttributeKeys.FrameRate, fps, 1).CheckError();
            return type;
        }
        catch { type.Dispose(); throw; }
    }

    public void Dispose() => transform.Dispose();

    private static nint StartRuntime()
    {
        Marshal.ThrowExceptionForHR(CoIncrementMTAUsage(out nint cookie));
        try { MFStartup().CheckError(); }
        catch { _ = CoDecrementMTAUsage(cookie); throw; }
        AppDomain.CurrentDomain.ProcessExit += (_, _) =>
        {
            _ = MFShutdown();
            _ = CoDecrementMTAUsage(cookie);
        };
        return cookie;
    }

    [DllImport("ole32.dll")]
    private static extern int CoIncrementMTAUsage(out nint cookie);
    [DllImport("ole32.dll")]
    private static extern int CoDecrementMTAUsage(nint cookie);

    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(in Guid clsid, nint outer, uint context, in Guid iid, out nint instance);
}
