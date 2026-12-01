using System.Runtime.InteropServices;
using System.Text;
using KRDesk.Protocol;

namespace KRDesk.Desktop;

internal readonly record struct DesktopRect(int Left, int Top, int Width, int Height);

internal static partial class WindowsDesktop
{
    internal static bool Available()
    {
        var desktop = OpenInputDesktop(0, false, 1);
        if (desktop == 0) return false;
        try
        {
            var name = new StringBuilder(64);
            return GetUserObjectInformation(desktop, 2, name, name.Capacity * 2, out _) &&
                string.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally { CloseDesktop(desktop); }
    }

    internal static nint PrimaryMonitor => MonitorFromPoint(0, 1);
    internal static DesktopRect VirtualScreen => new(GetSystemMetrics(76), GetSystemMetrics(77), GetSystemMetrics(78), GetSystemMetrics(79));

    [LibraryImport("user32.dll")]
    private static partial nint OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint access);
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseDesktop(nint desktop);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetUserObjectInformation(nint handle, int index, StringBuilder name, int bytes, out int needed);
    [LibraryImport("user32.dll")]
    private static partial nint MonitorFromPoint(long point, uint flags);
    [LibraryImport("user32.dll")]
    private static partial int GetSystemMetrics(int index);
}

internal static class HidKeys
{
    // Indexed by USB HID usage. High byte E0 marks an extended Set 1 scan code.
    private static readonly ushort[] scans =
    [
        0,0,0,0, 0x1e,0x30,0x2e,0x20,0x12,0x21,0x22,0x23,0x17,0x24,0x25,0x26,0x32,0x31,0x18,0x19,
        0x10,0x13,0x1f,0x14,0x16,0x2f,0x11,0x2d,0x15,0x2c,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,
        0x1c,0x01,0x0e,0x0f,0x39,0x0c,0x0d,0x1a,0x1b,0x2b,0,0x27,0x28,0x29,0x33,0x34,0x35,0x3a,
        0x3b,0x3c,0x3d,0x3e,0x3f,0x40,0x41,0x42,0x43,0x44,0x57,0x58,0xe037,0x46,0xe145,
        0xe052,0xe047,0xe049,0xe053,0xe04f,0xe051,0xe04d,0xe04b,0xe050,0xe048,0x45,0xe035,0x37,0x4a,0x4e,0xe01c,
        0x4f,0x50,0x51,0x4b,0x4c,0x4d,0x47,0x48,0x49,0x52,0x53,0x56,0xe05d,0,0,
        0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x6b,0x6c,0x6d,0x6e,0x76
    ];
    private static readonly ushort[] modifiers = [0x1d, 0x2a, 0x38, 0xe05b, 0xe01d, 0x36, 0xe038, 0xe05c];
    private static readonly Dictionary<ushort, ushort> usages = Enumerable.Range(4, scans.Length - 4)
        .Where(i => scans[i] != 0).ToDictionary(i => scans[i], i => (ushort)i);

    static HidKeys()
    {
        for (var i = 0; i < modifiers.Length; i++) usages[modifiers[i]] = (ushort)(224 + i);
    }

    internal static ushort Scan(ushort usage) => usage < scans.Length ? scans[usage] :
        usage is >= 224 and <= 231 ? modifiers[usage - 224] : (ushort)0;

    internal static ushort Usage(nint lParam, nint virtualKey)
    {
        if (virtualKey == 0x13) return 72;
        if (virtualKey == 0x2c) return 70;
        var raw = (uint)(long)lParam;
        var scan = (ushort)((raw >> 16) & 255);
        if ((raw & 0x01000000) != 0) scan |= 0xe000;
        return usages.GetValueOrDefault(scan);
    }
}

internal sealed partial class InputInjector(DesktopRect display)
{
    private readonly Lock mutex = new();
    private readonly HashSet<ushort> pressedKeys = [];
    private readonly HashSet<byte> pressedButtons = [];
    private uint? lastPointer;
    private bool stopped;

    internal void Move(Pointer pointer)
    {
        lock (mutex)
        {
            if (stopped || !WindowsDesktop.Available() || lastPointer is { } latest && !Wire.After(pointer.Sequence, latest)) return;
            lastPointer = pointer.Sequence;
            Post(Position(pointer));
        }
    }

    internal void Receive(Input input)
    {
        lock (mutex)
        {
            if (input.Kind == InputKind.ReleaseAll) { ReleaseAll(); return; }
            if (stopped || !WindowsDesktop.Available()) return;
            switch (input)
            {
                case { Kind: InputKind.Text, Text: { } text }:
                    InsertText(text);
                    break;
                case { Kind: InputKind.Key, Key: { } usage, Down: { } down }:
                    var scan = HidKeys.Scan(usage);
                    if (scan != 0 && Post(Keyboard(scan, down)) == 1)
                    {
                        if (down) pressedKeys.Add(scan);
                        else pressedKeys.Remove(scan);
                    }
                    break;
                case { Kind: InputKind.Button, Button: <= 2 and { } button, Down: { } down, Pointer: { } target }:
                    Advance(target);
                    if (Post(Position(target), Mouse(Button(button, down))) == 2)
                    {
                        if (down) pressedButtons.Add(button);
                        else pressedButtons.Remove(button);
                    }
                    break;
                case { Kind: InputKind.Scroll, Pointer: { } target, Dx: { } dx, Dy: { } dy }:
                    Advance(target);
                    if (dx != 0 && dy != 0) Post(Position(target), Mouse(0x1000, dx), Mouse(0x800, dy));
                    else if (dx != 0 || dy != 0) Post(Position(target), dx != 0 ? Mouse(0x1000, dx) : Mouse(0x800, dy));
                    break;
                default: throw Wire.Invalid("无效的键鼠事件。");
            }
        }
    }

    internal bool ReleaseAll(bool stop = false)
    {
        lock (mutex)
        {
            stopped |= stop;
            if (!WindowsDesktop.Available()) return pressedKeys.Count == 0 && pressedButtons.Count == 0;
            pressedKeys.RemoveWhere(scan => Post(Keyboard(scan, false)) == 1);
            pressedButtons.RemoveWhere(button => Post(Mouse(Button(button, false))) == 1);
            return pressedKeys.Count == 0 && pressedButtons.Count == 0;
        }
    }

    private void Advance(Pointer pointer)
    {
        if (lastPointer is not { } latest || Wire.After(pointer.Sequence, latest)) lastPointer = pointer.Sequence;
    }

    private NativeInput Position(Pointer pointer)
    {
        var screen = WindowsDesktop.VirtualScreen;
        var x = display.Left - screen.Left + (int)Math.Round(pointer.X * (display.Width - 1) / 65535.0);
        var y = display.Top - screen.Top + (int)Math.Round(pointer.Y * (display.Height - 1) / 65535.0);
        static int Normalize(int pixel, int size) => (int)Math.Clamp(((long)pixel * 65536 + 32768) / Math.Max(1, size), 0, 65535);
        return Mouse(0xc001, x: Normalize(x, screen.Width), y: Normalize(y, screen.Height));
    }

    private static uint Button(byte button, bool down) => (uint)((button switch { 0 => 2, 1 => 8, _ => 32 }) << (down ? 0 : 1));
    private static NativeInput Mouse(uint flags, int data = 0, int x = 0, int y = 0) =>
        new() { Mouse = new MouseInput { X = x, Y = y, Data = (uint)data, Flags = flags } };
    private static void InsertText(string text)
    {
        var events = new List<NativeInput>(text.Length * 2);
        for (var i = 0; i < text.Length; i++)
        {
            var unit = text[i];
            if (unit is '\n' or '\r' or '\t')
            {
                if (unit == '\r' && i + 1 < text.Length && text[i + 1] == '\n') i++;
                var scan = unit == '\t' ? (ushort)0x0f : (ushort)0x1c;
                events.Add(Keyboard(scan, true));
                events.Add(Keyboard(scan, false));
            }
            else
            {
                events.Add(new() { Type = 1, Keyboard = new KeyInput { Scan = unit, Flags = 4 } });
                events.Add(new() { Type = 1, Keyboard = new KeyInput { Scan = unit, Flags = 6 } });
            }
        }
        Post(CollectionsMarshal.AsSpan(events));
    }

    private static NativeInput Keyboard(ushort scan, bool down) => scan == 0xe145
        ? new() { Type = 1, Keyboard = new KeyInput { Vk = 0x13, Flags = down ? 0u : 2u } }
        : new() { Type = 1, Keyboard = new KeyInput { Scan = (byte)scan, Flags = 8u | (down ? 0u : 2u) | (scan > 255 ? 1u : 0u) } };

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput { internal int X, Y; internal uint Data, Flags, Time; internal nuint Extra; }
    [StructLayout(LayoutKind.Sequential)]
    private struct KeyInput { internal ushort Vk, Scan; internal uint Flags, Time; internal nuint Extra; }
    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private struct NativeInput
    {
        [FieldOffset(0)] internal uint Type;
        [FieldOffset(8)] internal MouseInput Mouse;
        [FieldOffset(8)] internal KeyInput Keyboard;
    }

    private static unsafe uint Post(params ReadOnlySpan<NativeInput> input)
    {
        fixed (NativeInput* data = input) return SendInput((uint)input.Length, data, sizeof(NativeInput));
    }

    [LibraryImport("user32.dll")]
    private static unsafe partial uint SendInput(uint count, NativeInput* input, int bytes);
}
