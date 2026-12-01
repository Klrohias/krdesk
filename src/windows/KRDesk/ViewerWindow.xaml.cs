using System.ComponentModel;
using System.Globalization;
using System.Windows;
using KRDesk.Desktop;
using KRDesk.Protocol;
using KRDesk.Sessions;
using KRDesk.Transport;

namespace KRDesk;

public partial class ViewerWindow : Window
{
    private readonly Endpoint endpoint;
    private readonly Settings requested;
    private readonly VideoHost canvas = new();
    private readonly CancellationTokenSource lifetime = new();
    private readonly TaskCompletionSource completed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private ViewerSession? session;
    private bool finished, full;
    private WindowState priorState;
    private int frameRate;
    private double rtt;

    internal ViewerWindow(Endpoint endpoint, Settings settings)
    {
        this.endpoint = endpoint;
        requested = settings;
        InitializeComponent();
        Title = $"krdesk · {endpoint}";
        VideoSlot.Child = canvas;
        canvas.SendInput += input => session?.Input(input);
        canvas.SendPointer += pointer => session?.Pointer(pointer);
        canvas.ToggleFullScreen += ToggleFullScreen;
        SetSettings(settings);
        Deactivated += (_, _) => canvas.Release();
    }

    internal async Task Connect(DevicePin pin, string code, Action verified)
    {
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(12));
            var handle = await canvas.Ready.WaitAsync(timeout.Token);
            session = await ViewerSession.Open(async token => await QuicLink.Connect(endpoint, pin, token),
                code, requested, handle, verified, timeout.Token);
            session.Configured += config => Dispatcher.InvokeAsync(() =>
            {
                canvas.SetSize(config.Width, config.Height);
                Status.Text = $"H.264 硬件串流 · {config.Width} × {config.Height}";
            });
            session.SettingsChanged += reply => Dispatcher.InvokeAsync(() =>
            {
                SetSettings(ControlPayload.DecodeSettings(reply.Settings));
                if (reply.Result != Result.Accepted) Status.Text = ViewerSession.Describe(reply.Result);
                ApplyButton.IsEnabled = true;
            });
            session.FrameRate += rate => Dispatcher.InvokeAsync(() => { frameRate = rate; ShowMetrics(); });
            session.RoundTrip += latency => Dispatcher.InvokeAsync(() => { rtt = latency; ShowMetrics(); });
            session.Mute(MuteButton.IsChecked == true);
            SetSettings(session.Settings);
            Status.Text = "已连接，正在等待远程画面…";
            ApplyButton.IsEnabled = true;
            await session.Run(lifetime.Token);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        finally
        {
            session = null;
            finished = true;
            canvas.Dispose();
            lifetime.Dispose();
            completed.TrySetResult();
            Close();
        }
    }

    internal Task Stop()
    {
        if (!finished)
        {
            canvas.Release();
            lifetime.Cancel();
        }
        return completed.Task;
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        base.OnClosing(e);
        if (finished) return;
        e.Cancel = true;
        _ = Stop();
    }

    private void ShowMetrics() => Metrics.Text = $"{frameRate} fps · {rtt:F1} ms RTT";

    private void SetSettings(Settings settings)
    {
        Bitrate.Text = (settings.Bitrate / 1_000_000m).ToString("0.###", CultureInfo.CurrentCulture);
        Fps.SelectedIndex = settings.Fps == 30 ? 0 : 1;
    }

    private void Apply(object sender, RoutedEventArgs e)
    {
        try
        {
            var settings = MainWindow.ParseSettings(Bitrate.Text, Fps.SelectedIndex);
            if (session is null) return;
            ApplyButton.IsEnabled = false;
            session.Change(settings);
        }
        catch (ArgumentException error) { Status.Text = error.Message; }
    }

    private void Mute(object sender, RoutedEventArgs e) => session?.Mute(MuteButton.IsChecked == true);
    private void Disconnect(object sender, RoutedEventArgs e) => _ = Stop();
    private void FullScreen(object sender, RoutedEventArgs e) => ToggleFullScreen();

    private void ToggleFullScreen()
    {
        canvas.Release();
        if (!full)
        {
            priorState = WindowState;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            WindowState = WindowState.Maximized;
            FullScreenButton.Content = "退出全屏";
        }
        else
        {
            WindowState = WindowState.Normal;
            WindowStyle = WindowStyle.SingleBorderWindow;
            ResizeMode = ResizeMode.CanResize;
            WindowState = priorState;
            FullScreenButton.Content = "全屏";
        }
        full = !full;
        canvas.FocusVideo();
    }
}
