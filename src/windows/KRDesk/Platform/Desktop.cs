using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace KRDesk.Platform;

internal sealed class DesktopUnavailableException() : IOException("Windows 已切换到锁屏或安全桌面。");

internal static class Desktop
{
    internal static Rectangle Bounds => Screen.PrimaryScreen?.Bounds ?? throw new IOException("找不到主显示器。");

    internal static bool Available()
    {
        var handle = OpenInputDesktop(0, false, 1);
        if (handle == 0) return false;
        try
        {
            var name = new StringBuilder(64);
            return GetUserObjectInformation(handle, 2, name, 128, out _) &&
                string.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally { CloseDesktop(handle); }
    }

    [DllImport("user32.dll")]
    private static extern nint OpenInputDesktop(uint flags, bool inherit, uint access);
    [DllImport("user32.dll")]
    private static extern bool CloseDesktop(nint desktop);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool GetUserObjectInformation(nint handle, int index, StringBuilder value, int bytes, out int required);
}

internal sealed class DesktopInput(Rectangle screen)
{
    private readonly Lock gate = new();
    private readonly HashSet<ushort> keys = [];
    private readonly HashSet<uint> buttons = [];
    private uint? pointerSequence;

    internal void Move(Pointer value)
    {
        lock (gate)
        {
            if (!Desktop.Available() || pointerSequence is uint prior && !Records.Newer(value.Sequence, prior)) return;
            Position(value);
        }
    }

    internal void Handle(Input input, bool textInput)
    {
        lock (gate)
        {
            if (input.EventCase == Input.EventOneofCase.ReleaseAll)
            {
                Release();
                return;
            }
            if (!Desktop.Available()) return;
            switch (input.EventCase)
            {
                case Input.EventOneofCase.Key when input.Key.HasDown && input.Key.Usage <= ushort.MaxValue:
                    ushort scan = Hid.Scan(input.Key.Usage);
                    if (scan != 0 && Post(Key(scan, input.Key.Down)))
                    {
                        if (input.Key.Down) keys.Add(scan);
                        else keys.Remove(scan);
                    }
                    break;
                case Input.EventOneofCase.Button when input.Button is { Button_: <= 2, HasDown: true, Pointer: not null } button:
                    Position(button.Pointer);
                    bool sent = Post(Mouse(ButtonFlag(button.Button_, button.Down)));
                    if (sent && button.Down) buttons.Add(button.Button_);
                    if (sent && !button.Down) buttons.Remove(button.Button_);
                    break;
                case Input.EventOneofCase.Scroll when input.Scroll is { Pointer: not null, Dx: >= short.MinValue and <= short.MaxValue, Dy: >= short.MinValue and <= short.MaxValue } scroll:
                    Position(scroll.Pointer);
                    if (scroll.Dx != 0) Post(Mouse(0x1000, scroll.Dx));
                    if (scroll.Dy != 0) Post(Mouse(0x0800, scroll.Dy));
                    break;
                case Input.EventOneofCase.Text when textInput && Encoding.UTF8.GetByteCount(input.Text) is >= 1 and <= 900:
                    foreach (char character in input.Text.Replace("\r\n", "\n"))
                    {
                        ushort code = character switch { '\r' or '\n' => 0x1c, '\t' => 0x0f, _ => character };
                        bool unicode = character is not ('\r' or '\n' or '\t');
                        Post(Key(code, true, unicode));
                        Post(Key(code, false, unicode));
                    }
                    break;
                default: throw new InvalidDataException("键鼠事件格式无效。");
            }
        }
    }

    internal bool Release()
    {
        lock (gate)
        {
            if (Desktop.Available())
            {
                keys.RemoveWhere(scan => Post(Key(scan, false)));
                buttons.RemoveWhere(button => Post(Mouse(ButtonFlag(button, false))));
            }
            return keys.Count == 0 && buttons.Count == 0;
        }
    }

    private void Position(Pointer value)
    {
        if (value.X > ushort.MaxValue || value.Y > ushort.MaxValue) throw new InvalidDataException("指针坐标无效。");
        if (pointerSequence is not uint prior || Records.Newer(value.Sequence, prior)) pointerSequence = value.Sequence;
        int x = screen.Left + (int)Math.Round(value.X * (screen.Width - 1) / 65535.0);
        int y = screen.Top + (int)Math.Round(value.Y * (screen.Height - 1) / 65535.0);
        _ = SetCursorPos(x, y);
    }

    private static uint ButtonFlag(uint button, bool down) => (button switch { 0 => 2u, 1 => 8u, _ => 32u }) << (down ? 0 : 1);
    private static NativeInput Key(ushort scan, bool down, bool unicode = false) => new()
    {
        Type = 1,
        Keyboard = new() { Scan = unicode ? scan : (byte)scan, Flags = (unicode ? 4u : 8u | (scan > 255 ? 1u : 0)) | (down ? 0u : 2u) }
    };
    private static NativeInput Mouse(uint flags, int data = 0) =>
        new() { Mouse = new() { Data = unchecked((uint)data), Flags = flags } };

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseData { internal int X, Y; internal uint Data, Flags, Time; internal nuint Extra; }
    [StructLayout(LayoutKind.Sequential)]
    private struct KeyData { internal ushort VirtualKey, Scan; internal uint Flags, Time; internal nuint Extra; }
    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private struct NativeInput
    {
        [FieldOffset(0)] internal uint Type;
        [FieldOffset(8)] internal MouseData Mouse;
        [FieldOffset(8)] internal KeyData Keyboard;
    }

    private static bool Post(NativeInput value) => SendInput(1, ref value, 40) == 1;

    [DllImport("user32.dll")]
    private static extern uint SendInput(uint count, ref NativeInput input, int bytes);
    [DllImport("user32.dll")]
    private static extern bool SetCursorPos(int x, int y);
}

internal static class Hid
{
    private static readonly ushort[] standard =
    [
        0x1e,0x30,0x2e,0x20,0x12,0x21,0x22,0x23,0x17,0x24,0x25,0x26,0x32,0x31,0x18,0x19,
        0x10,0x13,0x1f,0x14,0x16,0x2f,0x11,0x2d,0x15,0x2c,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,
        0x1c,0x01,0x0e,0x0f,0x39,0x0c,0x0d,0x1a,0x1b,0x2b,0,0x27,0x28,0x29,0x33,0x34,0x35,0x3a,
        0x3b,0x3c,0x3d,0x3e,0x3f,0x40,0x41,0x42,0x43,0x44,0x57,0x58,0xe037,0x46,0,
        0xe052,0xe047,0xe049,0xe053,0xe04f,0xe051,0xe04d,0xe04b,0xe050,0xe048,0x45,0xe035,0x37,0x4a,0x4e,0xe01c,
        0x4f,0x50,0x51,0x4b,0x4c,0x4d,0x47,0x48,0x49,0x52,0x53,0x56,0xe05d
    ];
    private static readonly ushort[] modifiers = [0x1d, 0x2a, 0x38, 0xe05b, 0xe01d, 0x36, 0xe038, 0xe05c];

    internal static ushort Scan(uint usage) => usage >= 4 && usage - 4 < standard.Length ? standard[usage - 4] :
        usage is >= 224 and <= 231 ? modifiers[usage - 224] : (ushort)0;

    internal static uint Usage(ushort scan)
    {
        if (scan == 0) return 0;
        int index = Array.IndexOf(standard, scan);
        if (index >= 0) return (uint)index + 4;
        index = Array.IndexOf(modifiers, scan);
        return index >= 0 ? (uint)index + 224 : 0;
    }
}
