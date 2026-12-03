using System.Windows;
using System.Windows.Controls;
using KRDesk.Cloud;
using KRDesk.Platform;

namespace KRDesk.Views;

public partial class CloudPanel : UserControl
{
    private readonly CloudDirectory service = new(new DeviceSettings());
    private CancellationTokenSource? operation;
    private bool loaded;

    public CloudPanel() => InitializeComponent();

    private async void PageLoaded(object sender, RoutedEventArgs e)
    {
        if (loaded) return;
        loaded = true;
        var options = service.Options;
        Enabled.IsChecked = options.Enabled;
        ServiceAddress.Text = options.Address;
        await Execute(token => service.Open(options, token));
    }

    private void PageUnloaded(object sender, RoutedEventArgs e)
    {
        loaded = false;
        operation?.Cancel();
    }

    private async void Save(object sender, RoutedEventArgs e)
    {
        var options = new CloudOptions(Enabled.IsChecked == true, ServiceAddress.Text.Trim());
        await Execute(token => service.Open(options, token, save: true));
    }

    private async void SignIn(object sender, RoutedEventArgs e)
    {
        var name = Username.Text;
        var password = Password.Password;
        Password.Clear();
        await Execute(token => service.SignIn(name, password, token));
    }

    private async void SignOut(object sender, RoutedEventArgs e) => await Execute(service.SignOut);
    private async void Refresh(object sender, RoutedEventArgs e) => await Execute(service.Refresh);

    private void DeviceSelected(object sender, SelectionChangedEventArgs e) =>
        DeviceName.Text = (CloudDevices.SelectedItem as CloudDevice)?.Name ?? "";

    private async void Rename(object sender, RoutedEventArgs e)
    {
        if (CloudDevices.SelectedItem is CloudDevice device)
        {
            string name = DeviceName.Text.Trim();
            await Execute(token => service.Rename(device, name, token));
        }
    }

    private async Task Execute(Func<CancellationToken, Task> work)
    {
        if (operation is not null) return;
        using var current = new CancellationTokenSource();
        operation = current;
        Actions.IsEnabled = false;
        Feedback.Text = "正在请求云平台…";
        try
        {
            await work(current.Token);
            Feedback.Text = "";
        }
        catch (OperationCanceledException) when (current.IsCancellationRequested) { }
        catch (Exception error) { Feedback.Text = error.GetBaseException().Message; }
        finally
        {
            operation = null;
            Actions.IsEnabled = true;
            Login.Visibility = service.Enabled && service.Session is null ? Visibility.Visible : Visibility.Collapsed;
            Account.Visibility = service.Session is null ? Visibility.Collapsed : Visibility.Visible;
            AccountName.Text = service.Session?.Account.Username;
            CloudDevices.ItemsSource = service.Devices;
        }
    }
}
