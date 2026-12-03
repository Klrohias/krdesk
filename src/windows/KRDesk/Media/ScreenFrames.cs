using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

namespace KRDesk.Media;

internal sealed class ScreenFrames : IDisposable
{
    private readonly Rectangle source;
    private readonly Bitmap screen;
    private readonly Bitmap scaled;
    private readonly Graphics capture;
    private readonly Graphics resize;
    private readonly byte[] nv12;
    internal int Width => scaled.Width;
    internal int Height => scaled.Height;

    internal ScreenFrames(Rectangle source)
    {
        this.source = source;
        double scale = Math.Min(1, Math.Min(1920.0 / source.Width, 1080.0 / source.Height));
        int width = Math.Max(2, (int)(source.Width * scale) & ~1);
        int height = Math.Max(2, (int)(source.Height * scale) & ~1);
        screen = new(source.Width, source.Height, PixelFormat.Format32bppRgb);
        scaled = new(width, height, PixelFormat.Format32bppRgb);
        capture = Graphics.FromImage(screen);
        resize = Graphics.FromImage(scaled);
        resize.InterpolationMode = InterpolationMode.Bilinear;
        nv12 = new byte[width * height * 3 / 2];
    }

    internal unsafe byte[] Read()
    {
        capture.CopyFromScreen(source.Location, Point.Empty, source.Size, CopyPixelOperation.SourceCopy | CopyPixelOperation.CaptureBlt);
        resize.DrawImage(screen, 0, 0, Width, Height);
        var locked = scaled.LockBits(new(0, 0, Width, Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try
        {
            int width = Width, height = Height;
            var pixels = (byte*)locked.Scan0;
            for (int y = 0; y < height; y += 2)
            {
                var top = pixels + y * locked.Stride;
                var bottom = top + locked.Stride;
                for (int x = 0; x < width; x += 2)
                {
                    var a = top + x * 4;
                    var b = bottom + x * 4;
                    int offset = y * width + x;
                    nv12[offset] = Luma(a);
                    nv12[offset + 1] = Luma(a + 4);
                    nv12[offset + width] = Luma(b);
                    nv12[offset + width + 1] = Luma(b + 4);
                    int blue = (a[0] + a[4] + b[0] + b[4]) / 4;
                    int green = (a[1] + a[5] + b[1] + b[5]) / 4;
                    int red = (a[2] + a[6] + b[2] + b[6]) / 4;
                    int chroma = width * height + (y / 2) * width + x;
                    nv12[chroma] = (byte)(((-38 * red - 74 * green + 112 * blue + 128) >> 8) + 128);
                    nv12[chroma + 1] = (byte)(((112 * red - 94 * green - 18 * blue + 128) >> 8) + 128);
                }
            }
            return nv12;
        }
        finally { scaled.UnlockBits(locked); }
    }

    private static unsafe byte Luma(byte* pixel) =>
        (byte)(((66 * pixel[2] + 129 * pixel[1] + 25 * pixel[0] + 128) >> 8) + 16);

    internal static byte[] ToBgra(byte[] nv12, int width, int height, int stride, int codedHeight)
    {
        if (nv12.Length < stride * (codedHeight + height / 2)) throw new InvalidDataException("H.264 解码输出缓冲区过小。");
        var pixels = new byte[width * height * 4];
        for (int row = 0; row < height; row++)
        {
            int luma = row * stride;
            int chroma = (codedHeight + row / 2) * stride;
            for (int x = 0; x < width; x++)
            {
                int y = 298 * Math.Max(0, nv12[luma + x] - 16);
                int u = nv12[chroma + (x & ~1)] - 128;
                int v = nv12[chroma + (x & ~1) + 1] - 128;
                int offset = (row * width + x) * 4;
                pixels[offset] = (byte)Math.Clamp((y + 516 * u + 128) >> 8, 0, 255);
                pixels[offset + 1] = (byte)Math.Clamp((y - 100 * u - 208 * v + 128) >> 8, 0, 255);
                pixels[offset + 2] = (byte)Math.Clamp((y + 409 * v + 128) >> 8, 0, 255);
                pixels[offset + 3] = 255;
            }
        }
        return pixels;
    }

    public void Dispose()
    {
        capture.Dispose();
        resize.Dispose();
        screen.Dispose();
        scaled.Dispose();
    }
}
