using System.ComponentModel;
using System.Security.Cryptography.X509Certificates;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using KRDesk.Network;
using KRDesk.Platform;
using KRDesk.Sessions;

namespace KRDesk.Views;

public partial class HomeWindow : Window
{
    private readonly DeviceSettings store = new();
    private readonly CancellationTokenSource lifetime = new();
    private readonly DispatcherTimer desktopStatus;
    private HostService? host;
    private RemoteWindow? viewer;
    private X509Certificate2? identity;
    private Task? hostAction, connecting;
    private string? hostProblem;
    private bool closing, closed;

    public HomeWindow()
    {
        InitializeComponent();
        DefaultQuality.Show(store.Quality);
        UpdateDevices();
        desktopStatus = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        desktopStatus.Tick += (_, _) => UpdateHost();
        desktopStatus.Start();
    }

    private X509Certificate2 Identity => identity ??= store.Identity();

    private void NavigationChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Assistance is null || Devices is null || SettingsPage is null) return;
        Assistance.Visibility = Navigation.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        Devices.Visibility = Navigation.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
        SettingsPage.Visibility = Navigation.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (FixedPanel is not null) FixedPanel.Visibility = CodeModePicker.SelectedIndex == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ToggleHosting(object sender, RoutedEventArgs e) => hostAction = ToggleHostingAsync();

    private async Task ToggleHostingAsync()
    {
        HostButton.IsEnabled = false;
        try
        {
            if (host is { } current)
            {
                host = null;
                await current.DisposeAsync();
                hostProblem = null;
                HostStatus.Text = "接入已关闭";
            }
            else
            {
                if (!int.TryParse(ListenPort.Text, out int port) || port is < 1 or > 65535)
                    throw new ArgumentException("请输入有效的 UDP 端口。");
                var mode = (CodeMode)CodeModePicker.SelectedIndex;
                var secret = FixedCode.Password;
                FixedCode.Clear();
                var verifier = mode == CodeMode.Temporary ? null : await Task.Run(() =>
                {
                    if (secret.Length == 0)
                        return store.ReadProtected("fixed-code-v1") ?? throw new ArgumentException("请先输入固定验证码。");
                    var value = AccessCodes.MakeVerifier(secret);
                    store.WriteProtected("fixed-code-v1", value);
                    return value;
                });
                hostProblem = null;
                host = await HostService.Start(port, Identity, mode, verifier,
                    () => Dispatcher.InvokeAsync(UpdateHost),
                    message => Dispatcher.InvokeAsync(() => { hostProblem = message; UpdateHost(); }), lifetime.Token);
            }
            UpdateHost();
        }
        catch (OperationCanceledException) when (closing) { }
        catch (Exception error) { HostStatus.Text = error.GetBaseException().Message; }
        finally { HostButton.IsEnabled = !closing; }
    }

    private void UpdateHost()
    {
        bool listening = host is not null;
        HostOptions.IsEnabled = !listening;
        HostButton.Content = listening ? "停止接入" : "开启接入";
        DisconnectHost.IsEnabled = host?.Connected == true;
        CodePanel.Visibility = listening && CodeModePicker.SelectedIndex != 1 ? Visibility.Visible : Visibility.Collapsed;
        if (TemporaryCode.Text != (host?.Code ?? "")) TemporaryCode.Text = host?.Code ?? "";
        if (host is null) return;
        host.DesktopReturned();
        HostStatus.Text = host.Connected ? "远程会话已连接" : $"正在监听 UDP {ListenPort.Text}";
        if (hostProblem is { } problem) HostStatus.Text += $"\n{problem}";
    }

    private void DisconnectGuest(object sender, RoutedEventArgs e) => host?.Disconnect();

    private void CopyCode(object sender, RoutedEventArgs e)
    {
        try { Clipboard.SetText(TemporaryCode.Text); }
        catch (System.Runtime.InteropServices.ExternalException error) { HostStatus.Text = error.Message; }
    }

    private void ShowFingerprint(object sender, RoutedEventArgs e)
    {
        try { MessageBox.Show(this, DisplayFingerprint(DirectConnection.Fingerprint(Identity)), "本机设备指纹", MessageBoxButton.OK); }
        catch (Exception error) { HostStatus.Text = error.GetBaseException().Message; }
    }

    private void Connect(object sender, RoutedEventArgs e) => connecting = ConnectAsync();

    private async Task ConnectAsync()
    {
        if (viewer is not null) { viewer.Activate(); return; }
        ConnectButton.IsEnabled = ForgetButton.IsEnabled = false;
        ConnectStatus.Text = "正在连接…";
        try
        {
            var address = Address.Parse(RemoteHost.Text, RemotePort.Text);
            var code = RemoteCode.Password;
            RemoteCode.Clear();
            if (code.Length == 0) throw new ArgumentException("请输入远程设备的验证码。");
            var quality = DefaultQuality.Read();
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(12));
            var fingerprint = store.Pin(address);
            if (fingerprint is null)
            {
                fingerprint = await DirectConnection.Discover(address, deadline.Token);
                deadline.CancelAfter(Timeout.InfiniteTimeSpan);
                var decision = MessageBox.Show(this, $"{address}\n\n{DisplayFingerprint(fingerprint)}\n\n请向被控端核对指纹。是否信任并连接？",
                    "核对设备指纹", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No);
                if (decision != MessageBoxResult.Yes) { ConnectStatus.Text = "已取消连接。"; return; }
                deadline.CancelAfter(TimeSpan.FromSeconds(12));
            }
            var session = await Viewer.Connect(token => DirectConnection.Connect(address, fingerprint, token), code, quality,
                () => store.Remember(address, fingerprint, connected: false), deadline.Token);
            try
            {
                if (closing) return;
                store.Remember(address, fingerprint, connected: true);
                UpdateDevices();
                var window = new RemoteWindow(address, session) { Owner = this };
                window.Closed += (_, _) => viewer = null;
                window.Show();
                viewer = window;
            }
            finally
            {
                if (viewer is null) await session.DisposeAsync();
            }
            ConnectStatus.Text = "已建立会话。";
        }
        catch (OperationCanceledException) { ConnectStatus.Text = closing ? "" : "连接超时。"; }
        catch (Exception error) { ConnectStatus.Text = error.GetBaseException().Message; }
        finally { ConnectButton.IsEnabled = ForgetButton.IsEnabled = !closing; }
    }

    private void UpdateDevices()
    {
        DeviceList.ItemsSource = store.Recent.ToArray();
        EmptyDevices.Visibility = store.Recent.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ChooseDevice(object sender, RoutedEventArgs e)
    {
        if (DeviceList.SelectedItem is not RecentDevice device) return;
        RemoteHost.Text = device.Host;
        RemotePort.Text = device.Port.ToString();
        Navigation.SelectedIndex = 0;
        RemoteCode.Focus();
    }

    private void ForgetEntered(object sender, RoutedEventArgs e)
    {
        try { Forget(Address.Parse(RemoteHost.Text, RemotePort.Text)); }
        catch (Exception error) { ConnectStatus.Text = error.Message; }
    }

    private void ForgetSelected(object sender, RoutedEventArgs e)
    {
        if (DeviceList.SelectedItem is not RecentDevice device) return;
        try { Forget(new(device.Host, device.Port)); }
        catch (Exception error) { MessageBox.Show(this, error.Message, "krdesk"); }
    }

    private void Forget(Address address)
    {
        store.Forget(address);
        UpdateDevices();
        ConnectStatus.Text = "已忘记设备指纹。";
    }

    private void SaveQuality(object sender, RoutedEventArgs e)
    {
        try { store.SaveQuality(DefaultQuality.Read()); QualityStatus.Text = "已保存。"; }
        catch (Exception error) { QualityStatus.Text = error.Message; }
    }

    private async void WindowClosing(object? sender, CancelEventArgs e)
    {
        if (closed) return;
        e.Cancel = true;
        if (closing) return;
        closing = true;
        IsEnabled = false;
        desktopStatus.Stop();
        await lifetime.CancelAsync();
        try
        {
            if (connecting is not null) await connecting;
            if (hostAction is not null) await hostAction;
            if (viewer is not null) await viewer.End();
            if (host is not null) await host.DisposeAsync();
        }
        finally
        {
            identity?.Dispose();
            lifetime.Dispose();
            closed = true;
            Close();
        }
    }

    private static string DisplayFingerprint(string value) =>
        string.Join(" ", value[..32].Chunk(4).Select(chunk => new string(chunk))) + "\n" +
        string.Join(" ", value[32..].Chunk(4).Select(chunk => new string(chunk)));
}
