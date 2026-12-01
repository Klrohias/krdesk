using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Input;
using System.Windows.Interop;
using KRDesk.Media;
using KRDesk.Protocol;

namespace KRDesk.Desktop;

internal sealed partial class VideoHost : HwndHost
{
    private readonly TaskCompletionSource<nint> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly HashSet<byte> buttons = [];
    private uint nextSequence;
    private nint handle;
    private int width, height;
    private bool focused;
    private ulong lastMove;

    internal Task<nint> Ready => ready.Task;
    internal event Action<Input>? SendInput;
    internal event Action<Pointer>? SendPointer;
    internal event Action? ToggleFullScreen;

    internal VideoHost() { Focusable = true; }

    internal void SetSize(int w, int h) => (width, height) = (w, h);
    internal void FocusVideo() { if (handle != 0) SetFocus(handle); }

    protected override HandleRef BuildWindowCore(HandleRef hwndParent)
    {
        handle = CreateWindowEx(0, "STATIC", "", 0x56000000, 0, 0, 1, 1, hwndParent.Handle, 0, 0, 0);
        if (handle == 0)
        {
            var failure = new Win32Exception(Marshal.GetLastPInvokeError(), "无法创建视频显示窗口。");
            ready.TrySetException(failure);
            throw failure;
        }
        ready.TrySetResult(handle);
        return new(this, handle);
    }

    protected override void DestroyWindowCore(HandleRef hwnd)
    {
        Release();
        handle = 0;
        DestroyWindow(hwnd.Handle);
    }

    protected override bool TabIntoCore(TraversalRequest request) { FocusVideo(); return true; }
    protected override bool TranslateAcceleratorCore(ref MSG msg, ModifierKeys modifiers)
    {
        if (!focused || msg.message is not (0x100 or 0x101 or 0x104 or 0x105)) return false;
        return Key(msg.message, msg.wParam, msg.lParam);
    }

    protected override nint WndProc(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        switch (message)
        {
            case 0x7: focused = true; break; // WM_SETFOCUS
            case 0x8: focused = false; Release(); break;
            case 0x102 or 0x106: handled = true; break; // WM_CHAR / WM_SYSCHAR
            case 0x100 or 0x101 or 0x104 or 0x105:
                handled = Key(message, wParam, lParam);
                break;
            case 0x200:
                if (focused && Wire.Now - lastMove >= 4_000 && Locate(lParam, buttons.Count > 0) is { } pointer)
                {
                    lastMove = Wire.Now;
                    SendPointer?.Invoke(pointer);
                }
                handled = true;
                break;
            case 0x201 or 0x202 or 0x204 or 0x205 or 0x207 or 0x208:
                var down = message is 0x201 or 0x204 or 0x207;
                var button = (byte)(message is 0x201 or 0x202 ? 0 : message is 0x204 or 0x205 ? 1 : 2);
                if (down) FocusVideo();
                if (Locate(lParam, !down && buttons.Contains(button)) is { } target)
                {
                    if (down)
                    {
                        if (buttons.Count == 0) SetCapture(hwnd);
                        buttons.Add(button);
                    }
                    else buttons.Remove(button);
                    SendInput?.Invoke(new Input(InputKind.Button, Down: down, Button: button, Pointer: target));
                    if (buttons.Count == 0 && GetCapture() == hwnd) ReleaseCapture();
                }
                handled = true;
                break;
            case 0x20a or 0x20e:
                var point = Point(lParam);
                if (ScreenToClient(hwnd, ref point) && Locate(point, buttons.Count > 0) is { } scroll)
                {
                    var delta = (short)((long)wParam >> 16);
                    SendInput?.Invoke(new Input(InputKind.Scroll, Pointer: scroll, Dx: message == 0x20e ? delta : (short)0,
                        Dy: message == 0x20a ? delta : (short)0));
                }
                handled = true;
                break;
            case 0x215: if (buttons.Count > 0) Release(); break; // WM_CAPTURECHANGED
        }
        return 0;
    }

    private bool Key(int message, nint wParam, nint lParam)
    {
        if (!focused) return false;
        var down = message is 0x100 or 0x104;
        if (wParam == 0x7a) // F11 returns control of the viewer chrome locally.
        {
            if (down && ((long)lParam & (1L << 30)) == 0) ToggleFullScreen?.Invoke();
            return true;
        }
        var usage = HidKeys.Usage(lParam, wParam);
        if (usage != 0) SendInput?.Invoke(new Input(InputKind.Key, Key: usage, Down: down));
        return true;
    }

    internal void Release()
    {
        buttons.Clear();
        if (handle != 0 && GetCapture() == handle) ReleaseCapture();
        SendInput?.Invoke(new Input(InputKind.ReleaseAll));
    }

    private Pointer? Locate(nint packed, bool clamp) => Locate(Point(packed), clamp);
    private Pointer? Locate(NativePoint point, bool clamp)
    {
        var size = VideoPresenter.Client(handle);
        var area = VideoPresenter.Fit(size.Width, size.Height, width, height);
        if (area.Width <= 0 || area.Height <= 0) return null;
        var x = point.X - area.Left;
        var y = point.Y - area.Top;
        if (!clamp && (x < 0 || y < 0 || x >= area.Width || y >= area.Height)) return null;
        static ushort Fraction(int pixel, int extent) => (ushort)(Math.Clamp(pixel, 0, extent - 1) * 65535L / Math.Max(1, extent - 1));
        return new(++nextSequence, Fraction(x, area.Width), Fraction(y, area.Height));
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct NativePoint { internal int X, Y; }
    private static NativePoint Point(nint value) => new() { X = (short)(long)value, Y = (short)((long)value >> 16) };

    [LibraryImport("user32.dll", EntryPoint = "CreateWindowExW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    private static partial nint CreateWindowEx(uint ex, string className, string name, uint style, int x, int y, int w, int h,
        nint parent, nint menu, nint instance, nint parameters);
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyWindow(nint hwnd);
    [LibraryImport("user32.dll")]
    private static partial nint SetFocus(nint hwnd);
    [LibraryImport("user32.dll")]
    private static partial nint SetCapture(nint hwnd);
    [LibraryImport("user32.dll")]
    private static partial nint GetCapture();
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool ReleaseCapture();
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool ScreenToClient(nint hwnd, ref NativePoint point);
}
