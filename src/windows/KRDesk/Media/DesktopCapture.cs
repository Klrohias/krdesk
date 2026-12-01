using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using KRDesk.Desktop;
using SharpGen.Runtime;
using Vortice;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace KRDesk.Media;

internal sealed class DesktopCapture : IDisposable
{
    private const int WaitTimeout = unchecked((int)0x887a0027);
    private readonly IDXGIOutputDuplication duplication;
    private readonly GpuBlit blit;
    private readonly ID3D11Texture2D desktop;
    private readonly ID3D11Texture2D upright;
    private readonly ID3D11Texture2D composed;
    private readonly CursorOverlay cursor;
    private readonly RawRect source, natural, encoded;
    private readonly VideoProcessorRotation rotation;
    private bool hasDesktop, cursorVisible;
    private int cursorX, cursorY;
    internal Gpu Gpu { get; }
    internal DesktopRect Bounds { get; }
    internal ushort Width { get; }
    internal ushort Height { get; }

    internal DesktopCapture()
    {
        if (!WindowsDesktop.Available()) throw new IOException("Windows 交互式桌面不可用。");
        (Gpu, duplication, Bounds) = Gpu.OpenDesktop();
        try
        {
            var mode = duplication.Description;
            var width = (uint)Bounds.Width;
            var height = (uint)Bounds.Height;
            rotation = mode.Rotation switch
            {
                ModeRotation.Rotate90 => VideoProcessorRotation.Rotation90,
                ModeRotation.Rotate180 => VideoProcessorRotation.Rotation180,
                ModeRotation.Rotate270 => VideoProcessorRotation.Rotation270,
                _ => VideoProcessorRotation.Identity
            };
            var rotated = rotation is VideoProcessorRotation.Rotation90 or VideoProcessorRotation.Rotation270;
            var inputWidth = rotated ? height : width;
            var inputHeight = rotated ? width : height;
            var scale = Math.Min(1, Math.Min(1920.0 / width, 1080.0 / height));
            Width = (ushort)Math.Max(2, (int)(width * scale) & ~1);
            Height = (ushort)Math.Max(2, (int)(height * scale) & ~1);
            source = new(0, 0, (int)inputWidth, (int)inputHeight);
            natural = new(0, 0, (int)width, (int)height);
            encoded = new(0, 0, Width, Height);
            desktop = Gpu.Texture(inputWidth, inputHeight, Format.B8G8R8A8_UNorm, BindFlags.ShaderResource);
            upright = Gpu.Texture(width, height, Format.B8G8R8A8_UNorm, BindFlags.RenderTarget | BindFlags.ShaderResource);
            composed = Gpu.Texture(width, height, Format.B8G8R8A8_UNorm, BindFlags.RenderTarget | BindFlags.ShaderResource);
            blit = new(Gpu, inputWidth, inputHeight, width, height);
            cursor = new(Gpu, upright, composed);
        }
        catch { Dispose(); throw; }
    }

    internal bool Poll(uint timeout)
    {
        var result = duplication.AcquireNextFrame(timeout, out var info, out var resource);
        if (result.Code == WaitTimeout) return false;
        result.CheckError();
        try
        {
            if (info.LastPresentTime != 0 || !hasDesktop)
            {
                using var image = resource!.QueryInterface<ID3D11Texture2D>();
                Gpu.Context.CopyResource(desktop, image);
                if (rotation == VideoProcessorRotation.Identity) Gpu.Context.CopyResource(upright, desktop);
                else blit.Copy(desktop, 0, source, upright, natural, natural, rotation);
                hasDesktop = true;
            }
            if (info.LastMouseUpdateTime != 0)
            {
                cursorVisible = info.PointerPosition.Visible;
                cursorX = info.PointerPosition.Position.X;
                cursorY = info.PointerPosition.Position.Y;
            }
            if (info.PointerShapeBufferSize != 0) cursor.Update(duplication, info.PointerShapeBufferSize);
            return true;
        }
        finally
        {
            resource?.Dispose();
            duplication.ReleaseFrame().CheckError();
        }
    }

    internal bool HasFrame => hasDesktop;

    internal ID3D11Texture2D MakeNv12(GpuBlit converter)
    {
        var target = Gpu.Texture(Width, Height, Format.NV12, BindFlags.RenderTarget);
        try
        {
            var image = cursorVisible && cursor.Draw(cursorX, cursorY, Bounds.Width, Bounds.Height) ? composed : upright;
            converter.Copy(image, 0, natural, target, encoded, encoded);
            return target;
        }
        catch { target.Dispose(); throw; }
    }

    public void Dispose()
    {
        cursor?.Dispose();
        blit?.Dispose();
        composed?.Dispose();
        upright?.Dispose();
        desktop?.Dispose();
        duplication.Dispose();
        Gpu.Dispose();
    }
}

internal sealed partial class CursorOverlay : IDisposable
{
    private const string Shader = """
        Texture2D<float4> Desktop : register(t0);
        Texture2D<float4> Pointer : register(t1);
        struct VsOut { float4 position : SV_Position; float2 uv : TEXCOORD0; };
        VsOut VS(uint id : SV_VertexID) {
            VsOut result;
            result.uv = float2((id << 1) & 2, id & 2);
            result.position = float4(2 * result.uv.x - 1, 1 - 2 * result.uv.y, 0, 1);
            return result;
        }
        float4 PS(VsOut input) : SV_Target {
            uint width, height;
            Pointer.GetDimensions(width, height);
            float4 cursor = Pointer.Load(int3(min(uint2(input.uv * float2(width, height)), uint2(width - 1, height - 1)), 0));
            float3 baseColor = Desktop.Load(int3(int2(input.position.xy), 0)).rgb;
            if (cursor.a >= 0.0) return float4(lerp(baseColor, cursor.rgb, cursor.a), 1);
            uint3 rgb = uint3(round(baseColor * 255));
            uint3 mask = uint3(round(cursor.rgb * 255));
            if (cursor.a == -2.0) return float4(float3(rgb ^ mask) / 255.0, 1);
            return float4(float3((rgb & (cursor.a == -3.0 ? 255 : 0)) ^ mask) / 255.0, 1);
        }
        """;
    private readonly Gpu gpu;
    private readonly ID3D11Texture2D original, target;
    private readonly ID3D11ShaderResourceView originalView;
    private readonly ID3D11RenderTargetView renderTarget;
    private readonly ID3D11VertexShader vertex;
    private readonly ID3D11PixelShader pixel;
    private ID3D11ShaderResourceView? shape;
    private int width, height;

    internal CursorOverlay(Gpu gpu, ID3D11Texture2D original, ID3D11Texture2D target)
    {
        this.gpu = gpu;
        this.original = original;
        this.target = target;
        try
        {
            originalView = gpu.Device.CreateShaderResourceView(original);
            renderTarget = gpu.Device.CreateRenderTargetView(target);
            vertex = gpu.Device.CreateVertexShader(Compile("VS", "vs_5_0"));
            pixel = gpu.Device.CreatePixelShader(Compile("PS", "ps_5_0"));
        }
        catch { Dispose(); throw; }
    }

    internal unsafe void Update(IDXGIOutputDuplication source, uint bytes)
    {
        if (bytes > 4 * 1024 * 1024) return;
        var data = new byte[bytes];
        OutduplPointerShapeInfo info;
        fixed (byte* pointer = data) source.GetFramePointerShape(bytes, (nint)pointer, out _, out info).CheckError();
        var columns = (int)info.Width;
        var rows = (int)(info.Type == 1 ? info.Height / 2 : info.Height);
        var pitch = (int)info.Pitch;
        if (info.Type is not (1 or 2 or 4) || columns is < 1 or > 1024 || rows is < 1 or > 1024 ||
            pitch < (info.Type == 1 ? (columns + 7) / 8 : columns * 4) || (long)pitch * info.Height > bytes) return;
        var rgba = new float[columns * rows * 4];
        for (var y = 0; y < rows; y++)
        for (var x = 0; x < columns; x++)
        {
            var destination = (y * columns + x) * 4;
            if (info.Type == 1)
            {
                var mask = 128 >> (x % 8);
                var and = (data[y * pitch + x / 8] & mask) != 0;
                var xor = (data[(y + rows) * pitch + x / 8] & mask) != 0;
                rgba[destination] = rgba[destination + 1] = rgba[destination + 2] = xor ? 1 : 0;
                rgba[destination + 3] = and ? -3 : -4;
            }
            else
            {
                var start = y * pitch + x * 4;
                rgba[destination] = data[start + 2] / 255f;
                rgba[destination + 1] = data[start + 1] / 255f;
                rgba[destination + 2] = data[start] / 255f;
                rgba[destination + 3] = info.Type == 4 ? (data[start + 3] == 0 ? 1f : -2f) : data[start + 3] / 255f;
            }
        }
        using var texture = gpu.Device.CreateTexture2D<float>(rgba.AsSpan(), Format.R32G32B32A32_Float,
            (uint)columns, (uint)rows, 1, 1, BindFlags.ShaderResource);
        var view = gpu.Device.CreateShaderResourceView(texture);
        shape?.Dispose();
        shape = view;
        width = columns;
        height = rows;
    }

    internal bool Draw(int x, int y, int canvasWidth, int canvasHeight)
    {
        if (shape is null || x >= canvasWidth || y >= canvasHeight || x + width <= 0 || y + height <= 0) return false;
        var context = gpu.Context;
        context.CopyResource(target, original);
        context.OMSetRenderTargets(renderTarget);
        context.RSSetViewport(x, y, width, height);
        context.IASetPrimitiveTopology(PrimitiveTopology.TriangleList);
        context.VSSetShader(vertex);
        context.PSSetShader(pixel);
        context.PSSetShaderResource(0, originalView);
        context.PSSetShaderResource(1, shape);
        context.Draw(3, 0);
        context.PSSetShaderResource(0, null!);
        context.PSSetShaderResource(1, null!);
        context.OMSetRenderTargets(Array.Empty<ID3D11RenderTargetView>());
        return true;
    }

    private static unsafe byte[] Compile(string entry, string profile)
    {
        var code = Encoding.ASCII.GetBytes(Shader);
        fixed (byte* input = code)
        {
            nint blob = 0, errors = 0;
            var status = D3DCompile(input, (nuint)code.Length, 0, 0, 0, entry, profile, 0, 0, &blob, &errors);
            using var compiled = blob == 0 ? null : new Blob(blob);
            using var diagnostics = errors == 0 ? null : new Blob(errors);
            if (status < 0 || compiled is null) throw new IOException($"无法编译 GPU 光标着色器 (0x{status:X8})。");
            return compiled.AsSpan().ToArray();
        }
    }

    [LibraryImport("d3dcompiler_47.dll", StringMarshalling = StringMarshalling.Utf8)]
    private static unsafe partial int D3DCompile(byte* bytes, nuint size, nint file, nint defines, nint include,
        string entry, string profile, uint flags1, uint flags2, nint* shader, nint* errors);

    public void Dispose()
    {
        shape?.Dispose();
        pixel?.Dispose();
        vertex?.Dispose();
        renderTarget?.Dispose();
        originalView?.Dispose();
    }
}
