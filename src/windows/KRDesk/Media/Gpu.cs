using System.IO;
using KRDesk.Desktop;
using Vortice;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace KRDesk.Media;

internal sealed class Gpu : IDisposable
{
    private const DeviceCreationFlags Flags = DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport;
    internal ID3D11Device Device { get; }
    internal ID3D11DeviceContext Context { get; }
    internal ID3D11VideoDevice Video { get; }
    internal ID3D11VideoContext Processing { get; }
    internal long AdapterLuid { get; }

    private Gpu(ID3D11Device device, ID3D11DeviceContext context)
    {
        Device = device;
        Context = context;
        try
        {
            Video = device.QueryInterface<ID3D11VideoDevice>();
            Processing = context.QueryInterface<ID3D11VideoContext>();
            using var threading = context.QueryInterface<ID3D11Multithread>();
            threading.SetMultithreadProtected(true);
            using var dxgi = device.QueryInterface<IDXGIDevice>();
            using var adapter = dxgi.GetAdapter();
            using var adapter1 = adapter.QueryInterface<IDXGIAdapter1>();
            AdapterLuid = adapter1.Description1.Luid;
        }
        catch { Dispose(); throw; }
    }

    internal static Gpu Create(IDXGIAdapter? adapter = null)
    {
        D3D11.D3D11CreateDevice(adapter, adapter is null ? DriverType.Hardware : DriverType.Unknown,
            Flags, [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0], out var device, out ID3D11DeviceContext? context).CheckError();
        return new(device!, context!);
    }

    internal static (Gpu Gpu, IDXGIOutputDuplication Duplication, DesktopRect Bounds) OpenDesktop()
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        var primary = WindowsDesktop.PrimaryMonitor;
        for (uint adapterIndex = 0; factory.EnumAdapters1(adapterIndex, out var adapter).Success; adapterIndex++)
        {
            using (adapter)
            {
                for (uint outputIndex = 0; adapter.EnumOutputs(outputIndex, out var output).Success; outputIndex++)
                using (output)
                {
                    var description = output.Description;
                    if (!description.AttachedToDesktop || description.Monitor != primary) continue;
                    using var output1 = output.QueryInterface<IDXGIOutput1>();
                    var gpu = Create(adapter);
                    try
                    {
                        var rect = description.DesktopCoordinates;
                        return (gpu, output1.DuplicateOutput(gpu.Device), new(rect.Left, rect.Top, rect.Right - rect.Left, rect.Bottom - rect.Top));
                    }
                    catch { gpu.Dispose(); throw; }
                }
            }
        }
        throw new IOException("找不到连接到硬件显卡的主显示器。");
    }

    internal ID3D11Texture2D Texture(uint width, uint height, Format format, BindFlags flags) =>
        Device.CreateTexture2D(new Texture2DDescription(format, width, height, 1, 1, flags));

    public void Dispose()
    {
        Processing?.Dispose();
        Video?.Dispose();
        Context.Dispose();
        Device.Dispose();
    }
}

internal sealed class GpuBlit : IDisposable
{
    private readonly Gpu gpu;
    private readonly ID3D11VideoProcessorEnumerator enumerator;
    private readonly ID3D11VideoProcessor processor;
    private readonly VideoProcessorStream[] streams = new VideoProcessorStream[1];

    internal GpuBlit(Gpu gpu, uint inputWidth, uint inputHeight, uint outputWidth, uint outputHeight, uint fps = 60)
    {
        this.gpu = gpu;
        enumerator = gpu.Video.CreateVideoProcessorEnumerator(new VideoProcessorContentDescription
        {
            InputFrameFormat = VideoFrameFormat.Progressive,
            InputFrameRate = new(fps, 1), OutputFrameRate = new(fps, 1),
            InputWidth = inputWidth, InputHeight = inputHeight, OutputWidth = outputWidth, OutputHeight = outputHeight,
            Usage = VideoUsage.OptimalSpeed
        });
        try { processor = gpu.Video.CreateVideoProcessor(enumerator, 0); }
        catch { enumerator.Dispose(); throw; }
        gpu.Processing.VideoProcessorSetStreamFrameFormat(processor, 0, VideoFrameFormat.Progressive);
        gpu.Processing.VideoProcessorSetStreamAutoProcessingMode(processor, 0, false);
        gpu.Processing.VideoProcessorSetOutputBackgroundColor(processor, false,
            new VideoColor { Rgba = new VideoColorRgba { A = 1 } });
    }

    internal void Copy(ID3D11Texture2D input, uint subresource, RawRect source, ID3D11Texture2D output, RawRect target,
        RawRect canvas, VideoProcessorRotation rotation = VideoProcessorRotation.Identity)
    {
        var inputDescription = input.Description;
        using var view = gpu.Video.CreateVideoProcessorInputView(input, enumerator, new VideoProcessorInputViewDescription
        {
            ViewDimension = VideoProcessorInputViewDimension.Texture2D,
            Texture2D = new Texture2DVideoProcessorInputView { ArraySlice = subresource / inputDescription.MipLevels,
                MipSlice = subresource % inputDescription.MipLevels }
        });
        using var destination = gpu.Video.CreateVideoProcessorOutputView(output, enumerator, new VideoProcessorOutputViewDescription
        {
            ViewDimension = VideoProcessorOutputViewDimension.Texture2D
        });
        gpu.Processing.VideoProcessorSetStreamRotation(processor, 0, rotation != VideoProcessorRotation.Identity, rotation);
        gpu.Processing.VideoProcessorSetStreamSourceRect(processor, 0, true, source);
        gpu.Processing.VideoProcessorSetStreamDestRect(processor, 0, true, target);
        gpu.Processing.VideoProcessorSetOutputTargetRect(processor, true, canvas);
        gpu.Processing.VideoProcessorSetStreamColorSpace(processor, 0, Color(inputDescription.Format));
        gpu.Processing.VideoProcessorSetOutputColorSpace(processor, Color(output.Description.Format));
        streams[0] = new VideoProcessorStream { Enable = true, InputSurface = view };
        try { gpu.Processing.VideoProcessorBlt(processor, destination, 0, streams).CheckError(); }
        finally { streams[0] = default; }
    }

    // D3D11_VIDEO_PROCESSOR_COLOR_SPACE is a native bitfield represented by one uint.
    private static VideoProcessorColorSpace Color(Format format) => new()
    {
        YCbCr_Matrix = 1,
        Nominal_Range = format == Format.NV12 ? 1u : 2u
    };

    public void Dispose() { processor.Dispose(); enumerator.Dispose(); }
}
