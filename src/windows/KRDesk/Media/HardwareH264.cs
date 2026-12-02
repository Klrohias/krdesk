using System.IO;
using System.Runtime.InteropServices;
using KRDesk.Protocol;
using SharpGen.Runtime;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;
using static Vortice.MediaFoundation.MediaFactory;

namespace KRDesk.Media;

internal sealed partial class HardwareH264 : IDisposable
{
    private const int NoEvents = unchecked((int)0xc00d3e80);
    private const int NeedInput = unchecked((int)0xc00d6d72);
    private const int StreamChange = unchecked((int)0xc00d6d61);
    private const int NotAccepting = unchecked((int)0xc00d36b5);
    private static readonly Guid EncoderCategory = new("f79eac7d-e545-4387-bdee-d647d7bde42a");
    private static readonly Guid DecoderCategory = new("d6c02d4b-6833-45b4-971a-05a4b04bab91");
    private static readonly Guid AdapterLuid = new("1d39518c-e220-4da8-a07f-ba172552d6b1");
    private static readonly Guid LowLatency = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    private static readonly Guid RealTime = new("143a0ff6-a131-43da-b81e-98fbb8ec378e");
    private static readonly Guid BPictures = new("8d390aac-dc5c-4200-b57f-814d04babab2");
    private static readonly Guid RateControl = new("1c0608e9-370c-4710-8a58-cb6181c42423");
    private static readonly Guid ForceIdr = new("398c1b98-8353-475a-9ef2-8f265d260345");
    private static readonly Guid GopSize = new("95f31b26-95a4-41aa-9303-246a7fc6eef1");
    private static readonly Guid CodecApi = new("901db4c7-31ce-41a2-85dc-8fa0bf41b8da");
    private static readonly Guid WindowsDecoder = new("62ce7e72-4c71-4d20-b15d-452831a87d9d");
    private static readonly Guid DecoderAcceleration = new("f7db8a2f-4f48-4ee8-ae31-8b6ebe558ae2");
    private static readonly Guid H264Vld = new("1b81be68-a0c7-11d3-b984-00c04f2e73c5");
    private static readonly Guid H264VldFgt = new("1b81be69-a0c7-11d3-b984-00c04f2e73c5");
    private static readonly Lazy<bool> startup = new(() => { MFStartup().CheckError(); return true; });
    private readonly IMFActivate? activation;
    private readonly IMFTransform transform;
    private readonly IMFDXGIDeviceManager manager;
    private readonly IMFMediaEventGenerator? events;
    private readonly bool encoder;
    private readonly ushort width, height;
    private readonly Settings settings;
    private readonly int inputStream, outputStream;
    private nint codecApi;
    private int inputCredits, submitted;
    private OutputStreamInfo outputInfo;

    private HardwareH264(IMFTransform transform, IMFActivate? activation, Gpu gpu, bool encoder, ushort width, ushort height, Settings settings)
    {
        this.activation = activation;
        this.encoder = encoder;
        this.width = width;
        this.height = height;
        this.settings = settings;
        this.transform = transform;
        try
        {
            using var attributes = transform.Attributes;
            if (attributes.GetUInt32(TransformAttributeKeys.D3D11Aware, out var aware).Failure || aware == 0)
                throw new IOException("硬件 H.264 无法使用 D3D11 表面。");
            if (attributes.GetUInt32(TransformAttributeKeys.TransformAsync, out var async).Success && async != 0)
            {
                attributes.Set(TransformAttributeKeys.TransformAsyncUnlock, true).CheckError();
                events = transform.QueryInterface<IMFMediaEventGenerator>();
            }
            _ = attributes.Set(LowLatency, true);
            transform.GetStreamCount(out var inputs, out var outputs);
            if (inputs != 1 || outputs != 1) throw new IOException("硬件 H.264 需要单路输入和输出。");
            var input = new int[1];
            var output = new int[1];
            try { transform.GetStreamIDs(1, input, 1, output); }
            catch (Exception e) when (e.HResult == unchecked((int)0x80004001)) { }
            inputStream = input[0];
            outputStream = output[0];
            manager = MFCreateDXGIDeviceManager();
            manager.ResetDevice(gpu.Device).CheckError();
            transform.ProcessMessage(TMessageType.MessageSetD3DManager, (nuint)manager.NativePointer);
            var iid = CodecApi;
            Marshal.QueryInterface(transform.NativePointer, in iid, out codecApi);
            // The inbox H.264 decoder takes VT_UI4; encoders and some vendor decoders take VT_BOOL.
            if (encoder || !Option(LowLatency, 19, 1)) _ = Option(LowLatency, 11, ushort.MaxValue);
            if (encoder)
            {
                _ = Option(RealTime, 11, ushort.MaxValue);
                _ = Option(BPictures, 19, 0);
                _ = Option(RateControl, 19, 0); // CBR
                _ = Option(GopSize, 19, settings.Fps * 2u);
                using var encoded = VideoType(VideoFormatGuids.H264, width, height, settings.Fps);
                encoded.Set(MediaTypeAttributeKeys.AvgBitrate, settings.Bitrate).CheckError();
                encoded.Set(MediaTypeAttributeKeys.Mpeg2Profile, 77u).CheckError(); // Main profile
                transform.SetOutputType(outputStream, encoded, 0);
                using var raw = VideoType(VideoFormatGuids.NV12, width, height, settings.Fps);
                transform.SetInputType(inputStream, raw, 0);
            }
            else
            {
                if (activation is null) _ = Option(DecoderAcceleration, 11, ushort.MaxValue);
                using var encoded = VideoType(VideoFormatGuids.H264, width, height, 0);
                transform.SetInputType(inputStream, encoded, 0);
                SetDecodedType();
            }
            outputInfo = transform.GetOutputStreamInfo(outputStream);
            transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, 0);
            transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, 0);
        }
        catch { Dispose(); throw; }
    }

    internal static HardwareH264 Open(Gpu gpu, bool encoder, ushort width, ushort height, Settings settings)
    {
        _ = startup.Value;
        using var attributes = MFCreateAttributes(1);
        var adapter = gpu.AdapterLuid;
        attributes.SetBlob(AdapterLuid, ref adapter).CheckError();
        var compressed = new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.H264 };
        var raw = new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 };
        MFEnum(encoder ? EncoderCategory : DecoderCategory, encoder ? raw : compressed, encoder ? compressed : raw,
            attributes, out var array, out var count);
        Exception? lastError = null;
        var candidates = new List<IMFActivate>();
        try
        {
            for (var i = 0; i < count; i++) candidates.Add(new IMFActivate(Marshal.ReadIntPtr(array, i * IntPtr.Size)));
            foreach (var activate in candidates)
            {
                try
                {
                    var result = new HardwareH264(activate.ActivateObject<IMFTransform>(), activate, gpu, encoder, width, height, settings);
                    candidates.Remove(activate);
                    return result;
                }
                catch (Exception error) when (error is SharpGenException or IOException) { lastError = error; }
            }
        }
        finally
        {
            foreach (var activate in candidates) activate.Dispose();
            Marshal.FreeCoTaskMem(array);
        }
        if (!encoder && SupportsDxva(gpu))
        {
            try
            {
                var clsid = WindowsDecoder;
                var iid = typeof(IMFTransform).GUID;
                Marshal.ThrowExceptionForHR(CoCreateInstance(in clsid, 0, 1, in iid, out var pointer));
                return new HardwareH264(new IMFTransform(pointer), null, gpu, false, width, height, settings);
            }
            catch (Exception error) when (error is SharpGenException or IOException or COMException) { lastError = error; }
        }
        throw new IOException($"当前显卡或驱动无法启用 D3D11 H.264 硬件{(encoder ? "编码" : "解码")}。{lastError?.Message}", lastError);
    }

    private static bool SupportsDxva(Gpu gpu)
    {
        for (uint i = 0; i < gpu.Video.VideoDecoderProfileCount; i++)
        {
            var profile = gpu.Video.GetVideoDecoderProfile(i);
            if ((profile == H264Vld || profile == H264VldFgt) && gpu.Video.CheckVideoDecoderFormat(profile, Vortice.DXGI.Format.NV12))
                return true;
        }
        return false;
    }

    [LibraryImport("ole32.dll")]
    private static partial int CoCreateInstance(in Guid clsid, nint outer, uint context, in Guid iid, out nint instance);

    private static void MFEnum(Guid category, RegisterTypeInfo input, RegisterTypeInfo output, IMFAttributes attributes, out nint array, out uint count) =>
        MFTEnum2(category, 0x44, input, output, attributes, out array, out count); // HARDWARE | SORTANDFILTER

    internal bool CanAccept => submitted < 4 && (events is null || inputCredits > 0);

    internal unsafe bool Encode(ID3D11Texture2D texture, ulong pts, ushort fps, bool force)
    {
        using var sample = MFCreateSample();
        using var buffer = MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, texture, 0, false);
        sample.AddBuffer(buffer);
        sample.SampleTime = checked((long)pts * 10);
        sample.SampleDuration = 10_000_000 / fps;
        if (force) _ = Option(ForceIdr, 19, 1);
        return Push(sample);
    }

    internal bool Decode(byte[] annexB, ulong pts, bool keyframe)
    {
        using var sample = MFCreateSample();
        using var buffer = MFCreateMemoryBuffer(annexB.Length);
        buffer.Lock(out var pointer, out _, out _);
        try { Marshal.Copy(annexB, 0, pointer, annexB.Length); }
        finally { buffer.Unlock(); }
        buffer.CurrentLength = annexB.Length;
        sample.AddBuffer(buffer);
        sample.SampleTime = checked((long)pts * 10);
        if (keyframe) sample.Set(SampleAttributeKeys.CleanPoint, true).CheckError();
        return Push(sample);
    }

    private bool Push(IMFSample sample)
    {
        if (!CanAccept) return false;
        try { transform.ProcessInput(inputStream, sample, 0); }
        catch (Exception e) when (e.HResult == NotAccepting && events is null) { return false; }
        submitted++;
        if (events is not null) inputCredits--;
        return true;
    }

    internal void Pump(Action<IMFSample> onSample)
    {
        if (events is null)
        {
            for (var i = 0; i < 16 && Output(onSample); i++) { }
            return;
        }
        for (var i = 0; i < 32; i++)
        {
            IMFMediaEvent item;
            try { item = events.GetEvent(1); } // MF_EVENT_FLAG_NO_WAIT
            catch (Exception e) when (e.HResult == NoEvents) { return; }
            using (item)
            {
                item.Status.CheckError();
                if (item.EventType == MediaEventTypes.TransformNeedInput) inputCredits++;
                else if (item.EventType == MediaEventTypes.TransformHaveOutput) Output(onSample);
            }
        }
    }

    private bool Output(Action<IMFSample> onSample)
    {
        IMFSample? allocated = null;
        if ((outputInfo.Flags & 0x300) == 0)
        {
            if (!encoder) throw new IOException("硬件 H.264 解码器未提供 GPU 输出表面。");
            allocated = MFCreateSample();
        }
        try
        {
            if (allocated is not null)
            {
                using var buffer = MFCreateMemoryBuffer(Math.Clamp(outputInfo.Size, 1, Wire.MaxFrame * 2));
                allocated.AddBuffer(buffer);
            }
            var data = new OutputDataBuffer { StreamID = outputStream, Sample = allocated };
            var result = transform.ProcessOutput(ProcessOutputFlags.None, 1, ref data, out _);
            try
            {
                if (result.Code == NeedInput) return false;
                if (result.Code == StreamChange)
                {
                    SetOutputType(encoder ? VideoFormatGuids.H264 : VideoFormatGuids.NV12);
                    outputInfo = transform.GetOutputStreamInfo(outputStream);
                    return true;
                }
                result.CheckError();
                if (data.Sample is not null)
                {
                    submitted = Math.Max(0, submitted - 1);
                    onSample(data.Sample);
                }
                return true;
            }
            finally
            {
                if (data.Sample is not null && !ReferenceEquals(data.Sample, allocated)) data.Sample.Dispose();
                data.Events?.Dispose();
            }
        }
        finally { allocated?.Dispose(); }
    }

    private void SetDecodedType() => SetOutputType(VideoFormatGuids.NV12);

    private void SetOutputType(Guid subtype)
    {
        if (encoder)
        {
            // Hardware encoders may announce their first SPS/PPS as an output stream change.
            using var type = transform.GetOutputAvailableType(outputStream, 0);
            type.Set(MediaTypeAttributeKeys.AvgBitrate, settings.Bitrate).CheckError();
            MFSetAttributeSize(type, MediaTypeAttributeKeys.FrameSize, width, height).CheckError();
            MFSetAttributeRatio(type, MediaTypeAttributeKeys.FrameRate, settings.Fps, 1).CheckError();
            transform.SetOutputType(outputStream, type, 0);
            return;
        }
        for (var i = 0; i < 32; i++)
        {
            try
            {
                using var type = transform.GetOutputAvailableType(outputStream, i);
                if (type.GetGUID(MediaTypeAttributeKeys.Subtype) != subtype) continue;
                transform.SetOutputType(outputStream, type, 0);
                return;
            }
            catch (Exception error) when (error.HResult == unchecked((int)0xc00d36b9)) { break; }
        }
        throw new IOException("硬件视频驱动无法重新协商输出格式。");
    }

    internal byte[][] Parameters()
    {
        using var type = transform.GetOutputCurrentType(outputStream);
        var key = MediaTypeAttributeKeys.MpegSequenceHeader;
        return type.GetBlobSize(key, out var size).Success && size is > 0 and <= Wire.MaxControl
            ? H264.ParseParameters(type.GetBlob(key)) : [];
    }

    internal static byte[] CompressedBytes(IMFSample sample)
    {
        using var buffer = sample.ConvertToContiguousBuffer();
        buffer.Lock(out var address, out _, out var length);
        try
        {
            if (length is < 1 or > Wire.MaxFrame) throw Wire.Invalid("H.264 编码帧过大或为空。");
            var result = new byte[length];
            Marshal.Copy(address, result, 0, length);
            return result;
        }
        finally { buffer.Unlock(); }
    }

    private static IMFMediaType VideoType(Guid format, ushort width, ushort height, ushort fps)
    {
        var type = MFCreateMediaType();
        try
        {
            type.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video).CheckError();
            type.Set(MediaTypeAttributeKeys.Subtype, format).CheckError();
            type.Set(MediaTypeAttributeKeys.InterlaceMode, 2u).CheckError();
            MFSetAttributeSize(type, MediaTypeAttributeKeys.FrameSize, width, height).CheckError();
            MFSetAttributeRatio(type, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1).CheckError();
            if (fps != 0) MFSetAttributeRatio(type, MediaTypeAttributeKeys.FrameRate, fps, 1).CheckError();
            return type;
        }
        catch { type.Dispose(); throw; }
    }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct Variant { [FieldOffset(0)] internal ushort Type; [FieldOffset(8)] internal uint Value; }

    private unsafe bool Option(Guid key, ushort type, uint value)
    {
        if (codecApi == 0) return false;
        var variant = new Variant { Type = type, Value = value };
        var set = (delegate* unmanaged<nint, Guid*, Variant*, int>)(*(nint**)codecApi)[9];
        return set(codecApi, &key, &variant) >= 0;
    }

    public void Dispose()
    {
        if (activation is not null) _ = activation.ShutdownObject();
        if (codecApi != 0) Marshal.Release(codecApi);
        events?.Dispose();
        transform.Dispose();
        manager?.Dispose();
    }

    internal void Shutdown()
    {
        Dispose();
        activation?.Dispose();
    }
}
