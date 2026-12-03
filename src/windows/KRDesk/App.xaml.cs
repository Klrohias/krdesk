using System.Security.Principal;
using System.Windows;
using KRDesk.Views;

namespace KRDesk;

public partial class App : Application
{
    private Mutex? instance;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        using var user = WindowsIdentity.GetCurrent();
        instance = new(false, $"Local\\com.klrotech.krdesk.{user.User?.Value}", out bool first);
        if (!first)
        {
            MessageBox.Show("krdesk 已在运行。", "krdesk", MessageBoxButton.OK, MessageBoxImage.Information);
            Shutdown();
            return;
        }
        MainWindow = new HomeWindow();
        MainWindow.Show();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        instance?.Dispose();
        base.OnExit(e);
    }
}
