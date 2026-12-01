using System.Runtime.InteropServices;
using KRDesk.Desktop;
using Vortice;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace KRDesk.Media;

internal sealed partial class VideoPresenter : IDisposable
{
    private const int StillDrawing = unchecked((int)0x887a000a);
    private readonly Gpu gpu;
    private readonly nint window;
    private readonly IDXGISwapChain1 swap;
    private ID3D11Texture2D? backBuffer;
    private GpuBlit? blit;
    private uint width, height;
    private int inputWidth, inputHeight;

    internal VideoPresenter(Gpu gpu, nint window)
    {
        this.gpu = gpu;
        this.window = window;
        using var dxgi = gpu.Device.QueryInterface<IDXGIDevice>();
        using var adapter = dxgi.GetAdapter();
        using var factory = adapter.GetParent<IDXGIFactory2>();
        var view = Client(window);
        width = (uint)Math.Max(1, view.Width);
        height = (uint)Math.Max(1, view.Height);
        swap = factory.CreateSwapChainForHwnd(gpu.Device, window, new SwapChainDescription1(width, height,
            Format.B8G8R8A8_UNorm, false, Usage.RenderTargetOutput, 2, Scaling.Stretch, SwapEffect.FlipDiscard, AlphaMode.Ignore, SwapChainFlags.None));
        try
        {
            factory.MakeWindowAssociation(window, WindowAssociationFlags.IgnoreAltEnter).CheckError();
            backBuffer = swap.GetBuffer<ID3D11Texture2D>(0);
        }
        catch { Dispose(); throw; }
    }

    internal bool Show(ID3D11Texture2D texture, uint subresource, int imageWidth, int imageHeight)
    {
        var rect = Client(window);
        if (rect.Width < 1 || rect.Height < 1) return false;
        if (width != rect.Width || height != rect.Height)
        {
            backBuffer?.Dispose();
            backBuffer = null;
            width = (uint)rect.Width;
            height = (uint)rect.Height;
            swap.ResizeBuffers(0, width, height, Format.Unknown).CheckError();
            backBuffer = swap.GetBuffer<ID3D11Texture2D>(0);
            blit?.Dispose();
            blit = null;
        }
        if (blit is null || inputWidth != imageWidth || inputHeight != imageHeight)
        {
            blit?.Dispose();
            blit = new GpuBlit(gpu, (uint)imageWidth, (uint)imageHeight, width, height);
            (inputWidth, inputHeight) = (imageWidth, imageHeight);
        }
        var fit = Fit(rect.Width, rect.Height, imageWidth, imageHeight);
        blit.Copy(texture, subresource, new RawRect(0, 0, imageWidth, imageHeight), backBuffer!,
            new RawRect(fit.Left, fit.Top, fit.Left + fit.Width, fit.Top + fit.Height), new RawRect(0, 0, rect.Width, rect.Height));
        var present = swap.Present(0, PresentFlags.DoNotWait);
        if (present.Code == StillDrawing) return false;
        present.CheckError();
        return present.Code == 0;
    }

    internal static DesktopRect Fit(int width, int height, int imageWidth, int imageHeight)
    {
        if (width <= 0 || height <= 0 || imageWidth <= 0 || imageHeight <= 0) return default;
        var scale = Math.Min((double)width / imageWidth, (double)height / imageHeight);
        var fittedWidth = Math.Max(1, (int)Math.Round(imageWidth * scale));
        var fittedHeight = Math.Max(1, (int)Math.Round(imageHeight * scale));
        return new((width - fittedWidth) / 2, (height - fittedHeight) / 2, fittedWidth, fittedHeight);
    }

    internal static DesktopRect Client(nint window) => GetClientRect(window, out var size)
        ? new(0, 0, size.Right, size.Bottom) : default;

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect { internal int Left, Top, Right, Bottom; }

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetClientRect(nint window, out NativeRect rect);

    public void Dispose()
    {
        blit?.Dispose();
        backBuffer?.Dispose();
        swap.Dispose();
    }
}
