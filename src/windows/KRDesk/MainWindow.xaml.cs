using System.ComponentModel;
using System.Globalization;
using System.Security.Cryptography.X509Certificates;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using KRDesk.Desktop;
using KRDesk.Protocol;
using KRDesk.Sessions;
using KRDesk.Transport;

namespace KRDesk;

public partial class MainWindow : Window
{
    private readonly DeviceStore store = DeviceStore.ForUser();
    private readonly DispatcherTimer desktopTimer;
    private X509Certificate2? identity;
    private HostServer? host;
    private ViewerWindow? viewer;
    private bool cleaning, readyToClose;
    private string? hostProblem;

    public MainWindow()
    {
        InitializeComponent();
        desktopTimer = new DispatcherTimer(TimeSpan.FromMilliseconds(350), DispatcherPriority.Background, (_, _) => RefreshDesktop(), Dispatcher);
        desktopTimer.Start();
    }

    private X509Certificate2 Identity => identity ??= store.LoadIdentity();

    private async void ToggleHost(object sender, RoutedEventArgs e)
    {
        ListenButton.IsEnabled = false;
        try
        {
            if (host is not null) { await StopHost(); return; }
            if (!ushort.TryParse(ListenPort.Text, out var port) || port == 0) throw new ArgumentException("请填写 1–65535 的 UDP 端口。");
            var mode = (CodeMode)HostMode.SelectedIndex;
            byte[]? record = null;
            if (mode != CodeMode.Temporary)
            {
                var code = HostPassword.Password;
                record = await Task.Run(() =>
                {
                    if (code.Length == 0) return store.LoadSecret("fixed-code-v1");
                    var verifier = CodeGate.MakeVerifier(code);
                    store.SaveSecret("fixed-code-v1", verifier);
                    return verifier;
                });
                if (record is not { Length: 48 }) throw new ArgumentException("请先设置固定验证码。");
            }
            HostPassword.Clear();
            if (cleaning) return;
            var certificate = Identity;
            var started = await Task.Run(() => new HostServer(port, certificate, mode, record));
            if (cleaning) { await started.DisposeAsync(); return; }
            hostProblem = null;
            host = started;
            started.Changed += () => Dispatcher.InvokeAsync(RefreshDesktop);
            started.Problem += text => Dispatcher.InvokeAsync(() =>
            {
                if (!ReferenceEquals(host, started)) return;
                hostProblem = text;
                RefreshDesktop();
            });
            TemporaryPanel.Visibility = mode == CodeMode.Fixed ? Visibility.Collapsed : Visibility.Visible;
            HostOptions.IsEnabled = FixedPanel.IsEnabled = false;
            ListenButton.Content = "停止接入";
            RefreshDesktop();
        }
        catch (Exception error) { HostStatus.Text = error.GetBaseException().Message; }
        finally { ListenButton.IsEnabled = !cleaning; }
    }

    private async Task StopHost()
    {
        if (host is not { } prior) return;
        host = null;
        await prior.DisposeAsync();
        HostOptions.IsEnabled = FixedPanel.IsEnabled = true;
        ListenButton.Content = "开启接入";
        TemporaryPanel.Visibility = Visibility.Collapsed;
        TemporaryCode.Clear();
        DisconnectHost.IsEnabled = false;
        HostStatus.Text = "接入已关闭";
    }

    private void RefreshDesktop()
    {
        if (host is not { } current) return;
        var available = WindowsDesktop.Available();
        if (available) current.DesktopReturned();
        if (current.Connected && hostProblem is not null && HostStatus.Text != "远程会话已连接") hostProblem = null;
        var label = !available ? "等待本机返回普通桌面" : current.Connected ? "远程会话已连接" :
            hostProblem is { } problem ? $"正在监听 UDP {current.Port}\n上次会话：{problem}" : $"正在监听 UDP {current.Port}";
        if (HostStatus.Text != label) HostStatus.Text = label;
        DisconnectHost.IsEnabled = current.Connected;
        if (TemporaryPanel.Visibility == Visibility.Visible && TemporaryCode.Text != current.TemporaryCode)
            TemporaryCode.Text = current.TemporaryCode;
    }

    private void ModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (FixedPanel is not null) FixedPanel.Visibility = HostMode.SelectedIndex > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void EndHostedSession(object sender, RoutedEventArgs e) => host?.Disconnect();

    private void ShowFingerprint(object sender, RoutedEventArgs e)
    {
        try { MessageBox.Show(this, DevicePin.From(Identity).Display, "本机设备指纹 (SHA-256)"); }
        catch (Exception error) { HostStatus.Text = error.GetBaseException().Message; }
    }

    private async void Connect(object sender, RoutedEventArgs e)
    {
        ConnectButton.IsEnabled = ForgetButton.IsEnabled = false;
        try
        {
            var endpoint = Endpoint.Parse(RemoteHost.Text, RemotePort.Text);
            var code = RemoteCode.Password;
            if (code.Length == 0) throw new ArgumentException("请输入远程设备的验证码。");
            var settings = ParseSettings(RemoteBitrate.Text, RemoteFps.SelectedIndex);
            var remembered = store.LoadPin(endpoint);
            DevicePin pin;
            if (remembered is not null) pin = DevicePin.Parse(remembered);
            else
            {
                ClientStatus.Text = "正在读取设备指纹…";
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
                pin = await QuicLink.Probe(endpoint, timeout.Token);
                if (cleaning) return;
                var answer = MessageBox.Show(this, $"设备 {endpoint}\n\n{pin.Display}\n\n请与远程设备显示的指纹核对。是否信任并连接？",
                    "核验设备指纹", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No);
                if (answer != MessageBoxResult.Yes) { ClientStatus.Text = "连接已取消"; return; }
            }
            if (cleaning) return;
            RemoteCode.Clear();
            ClientStatus.Text = "正在连接…";
            var window = new ViewerWindow(endpoint, settings) { Owner = this };
            viewer = window;
            window.Show();
            await window.Connect(pin, code, () => store.Remember(endpoint, pin));
            ClientStatus.Text = "远程会话已结束";
        }
        catch (OperationCanceledException) { ClientStatus.Text = "连接已取消或超时。"; }
        catch (Exception error) { ClientStatus.Text = error.GetBaseException().Message; }
        finally { viewer = null; ConnectButton.IsEnabled = ForgetButton.IsEnabled = !cleaning; }
    }

    private void Forget(object sender, RoutedEventArgs e)
    {
        try { store.Forget(Endpoint.Parse(RemoteHost.Text, RemotePort.Text)); ClientStatus.Text = "已清除该地址的设备信任。"; }
        catch (Exception error) { ClientStatus.Text = error.GetBaseException().Message; }
    }

    internal static Settings ParseSettings(string mbps, int fps)
    {
        if (!decimal.TryParse(mbps, NumberStyles.AllowDecimalPoint, CultureInfo.CurrentCulture, out var rate) || rate is < 0.5m or > 50m)
            throw new ArgumentException("码率必须在 0.5–50 Mbps 之间。");
        return new((uint)Math.Round(rate * 1_000_000), (ushort)(fps == 0 ? 30 : 60));
    }

    protected override async void OnClosing(CancelEventArgs e)
    {
        base.OnClosing(e);
        if (readyToClose) return;
        e.Cancel = true;
        if (cleaning) return;
        cleaning = true;
        desktopTimer.Stop();
        try
        {
            if (viewer is { } current) await current.Stop();
            await StopHost();
        }
        catch (Exception error) { System.Diagnostics.Trace.TraceError(error.ToString()); }
        finally { identity?.Dispose(); readyToClose = true; Close(); }
    }
}
