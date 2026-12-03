using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using KRDesk.Network;
using KRDesk.Platform;
using KRDesk.Sessions;

namespace KRDesk.Views;

public partial class RemoteWindow : Window
{
    private readonly Viewer session;
    private DecodedPicture? nextPicture;
    private WriteableBitmap? bitmap;
    private uint generation, pointerSequence;
    private int drawing;
    private uint heldButtons;
    private bool muted, full, ending, closed;
    private WindowState previous;
    private Task? closeTask;
    private HwndSource? source;

    internal RemoteWindow(Address address, Viewer session)
    {
        InitializeComponent();
        this.session = session;
        Title = $"krdesk · {address}";
        Quality.Show(session.Initial);
        ImeButton.IsEnabled = session.TextInput;
        DataObject.AddPastingHandler(Ime, PasteText);
    }

    private async void WindowLoaded(object sender, RoutedEventArgs e)
    {
        Loaded -= WindowLoaded;
        source = PresentationSource.FromVisual(this) as HwndSource;
        source?.AddHook(HandleMessage);
        Canvas.Focus();
        try
        {
            await session.Start(ShowPicture,
                reply => Dispatcher.InvokeAsync(() =>
                {
                    Quality.Show(reply.Settings);
                    Apply.IsEnabled = true;
                    Notify(reply.Result == Result.Accepted ? "" : "远端未应用画质变更。");
                }), info => Dispatcher.InvokeAsync(() => Stats.Text = info),
                warning => Dispatcher.InvokeAsync(() => Notify(warning)));
        }
        catch (Exception error)
        {
            if (!ending) MessageBox.Show(this, error.GetBaseException().Message, "远程会话", MessageBoxButton.OK, MessageBoxImage.Error);
        }
        finally { await End(); }
    }

    private void ShowPicture(DecodedPicture picture)
    {
        Interlocked.Exchange(ref nextPicture, picture);
        SchedulePicture();
    }

    private void SchedulePicture()
    {
        if (Interlocked.Exchange(ref drawing, 1) == 0)
            Dispatcher.InvokeAsync(Present, DispatcherPriority.Render);
    }

    private void Present()
    {
        var frame = Interlocked.Exchange(ref nextPicture, null);
        Interlocked.Exchange(ref drawing, 0);
        if (frame is not null && !ending)
        {
            if (bitmap is null || generation != frame.Generation || bitmap.PixelWidth != frame.Width || bitmap.PixelHeight != frame.Height)
            {
                generation = frame.Generation;
                bitmap = new(frame.Width, frame.Height, 96, 96, PixelFormats.Bgra32, null);
                DesktopImage.Source = bitmap;
            }
            bitmap.WritePixels(new Int32Rect(0, 0, frame.Width, frame.Height), frame.Pixels, frame.Width * 4, 0);
            Waiting.Visibility = Visibility.Collapsed;
        }
        if (Volatile.Read(ref nextPicture) is not null) SchedulePicture();
    }

    private Pointer? PointerAt(Point point, bool clamp)
    {
        if (bitmap is null || ending) return null;
        double scale = Math.Min(Canvas.ActualWidth / bitmap.PixelWidth, Canvas.ActualHeight / bitmap.PixelHeight);
        if (scale <= 0) return null;
        double width = bitmap.PixelWidth * scale, height = bitmap.PixelHeight * scale;
        double x = (point.X - (Canvas.ActualWidth - width) / 2) / width;
        double y = (point.Y - (Canvas.ActualHeight - height) / 2) / height;
        if (!clamp && (x < 0 || y < 0 || x > 1 || y > 1)) return null;
        return new Pointer
        {
            Sequence = pointerSequence++,
            X = (uint)Math.Round(Math.Clamp(x, 0, 1) * ushort.MaxValue),
            Y = (uint)Math.Round(Math.Clamp(y, 0, 1) * ushort.MaxValue)
        };
    }

    private void MovePointer(object sender, MouseEventArgs e)
    {
        if (PointerAt(e.GetPosition(Canvas), heldButtons != 0) is { } point) session.Move(point);
    }

    private void MouseButtonChanged(object sender, MouseButtonEventArgs e)
    {
        uint bit = e.ChangedButton switch { MouseButton.Left => 1u, MouseButton.Right => 2u, MouseButton.Middle => 4u, _ => 0 };
        bool down = e.ButtonState == MouseButtonState.Pressed;
        if (bit == 0 || !down && (heldButtons & bit) == 0 || PointerAt(e.GetPosition(Canvas), !down) is not { } point) return;
        e.Handled = true;
        Canvas.Focus();
        heldButtons = down ? heldButtons | bit : heldButtons & ~bit;
        if (down && !Canvas.IsMouseCaptured) Canvas.CaptureMouse();
        session.Send(new Input { Button = new()
        {
            Button_ = bit == 4 ? 2u : bit - 1, Down = down, Pointer = point, Clicks = (uint)Math.Clamp(e.ClickCount, 1, 255)
        } });
        if (heldButtons == 0 && Canvas.IsMouseCaptured) Canvas.ReleaseMouseCapture();
    }

    private void ScrollPointer(object sender, MouseWheelEventArgs e)
    {
        if (PointerAt(e.GetPosition(Canvas), false) is not { } point) return;
        session.Send(new Input { Scroll = new() { Pointer = point, Dy = Math.Clamp(e.Delta, short.MinValue, short.MaxValue) } });
        e.Handled = true;
    }

    private void KeyChanged(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.F11)
        {
            e.Handled = true;
            if (e.IsDown && !e.IsRepeat) Fullscreen();
        }
    }

    private nint HandleMessage(nint window, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (!Canvas.IsKeyboardFocusWithin || message is not (0x100 or 0x101 or 0x104 or 0x105) || wParam == 0x7a) return 0;
        ushort scan = (ushort)((long)lParam >> 16 & 0xff);
        if (((long)lParam & 0x01000000) != 0) scan |= 0xe000;
        uint usage = Hid.Usage(scan);
        if (usage == 0) return 0;
        session.Send(new Input { Key = new() { Usage = usage, Down = message is 0x100 or 0x104 } });
        handled = true;
        return 0;
    }

    private void CanvasUnfocused(object sender, RoutedEventArgs e) => ReleaseInput();
    private void MouseCaptureLost(object sender, MouseEventArgs e)
    {
        if (heldButtons != 0) ReleaseInput();
    }
    private void WindowDeactivated(object? sender, EventArgs e) => ReleaseInput();

    private void ReleaseInput()
    {
        heldButtons = 0;
        if (!ending) session.Send(new Input { ReleaseAll = new() });
        if (Canvas.IsMouseCaptured) Canvas.ReleaseMouseCapture();
    }

    private void ToggleText(object sender, RoutedEventArgs e)
    {
        bool visible = Ime.Visibility != Visibility.Visible;
        Ime.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        if (visible) Ime.Focus();
        else Canvas.Focus();
    }

    private void TextCommitted(object sender, TextCompositionEventArgs e)
    {
        if (e.Text.Length == 0) return;
        SendText(e.Text);
        e.Handled = true;
        Dispatcher.BeginInvoke(Ime.Clear, DispatcherPriority.Input);
    }

    private void PasteText(object sender, DataObjectPastingEventArgs e)
    {
        if (e.DataObject.GetData(DataFormats.UnicodeText) is string text) SendText(text);
        e.CancelCommand();
    }

    private void SendText(string text)
    {
        if (ending || !session.TextInput) return;
        var chunk = new StringBuilder();
        int bytes = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (bytes + rune.Utf8SequenceLength > 900)
            {
                session.Send(new Input { Text = chunk.ToString() });
                chunk.Clear();
                bytes = 0;
            }
            chunk.Append(rune.ToString());
            bytes += rune.Utf8SequenceLength;
        }
        if (bytes != 0) session.Send(new Input { Text = chunk.ToString() });
    }

    private void ApplyQuality(object sender, RoutedEventArgs e)
    {
        try
        {
            if (session.Change(Quality.Read())) Apply.IsEnabled = false;
        }
        catch (ArgumentException error) { Notify(error.Message); }
    }

    private void Notify(string value)
    {
        Notice.Text = value;
        Notice.Visibility = value.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ToggleMute(object sender, RoutedEventArgs e)
    {
        muted = !muted;
        session.Mute(muted);
        MuteButton.Content = muted ? "取消静音" : "静音";
    }

    private void ToggleFullscreen(object sender, RoutedEventArgs e) => Fullscreen();

    private void Fullscreen()
    {
        full = !full;
        if (full)
        {
            previous = WindowState;
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Maximized;
        }
        else
        {
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.SingleBorderWindow;
            ResizeMode = ResizeMode.CanResize;
            WindowState = previous;
        }
        Canvas.Focus();
    }

    private async void Disconnect(object sender, RoutedEventArgs e) => await End();

    private async void WindowClosing(object? sender, CancelEventArgs e)
    {
        if (closed) return;
        e.Cancel = true;
        await End();
    }

    internal Task End() => closeTask ??= EndAsync();

    private async Task EndAsync()
    {
        ReleaseInput();
        ending = true;
        IsEnabled = false;
        source?.RemoveHook(HandleMessage);
        try { await session.DisposeAsync(); }
        catch (IOException) { }
        finally
        {
            closed = true;
            Close();
        }
    }
}
