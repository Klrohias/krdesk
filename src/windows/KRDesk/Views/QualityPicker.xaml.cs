using System.Globalization;
using System.Windows;
using System.Windows.Controls;

namespace KRDesk.Views;

public partial class QualityPicker : UserControl
{
    private static readonly uint[] Presets = [2_000_000, 8_000_000, 20_000_000];

    public QualityPicker()
    {
        InitializeComponent();
        Show(new Settings { Bitrate = 8_000_000, Fps = 60 });
    }

    internal void Show(Settings value)
    {
        int index = Array.IndexOf(Presets, value.Bitrate);
        Custom.Text = (value.Bitrate / 1_000_000m).ToString(CultureInfo.CurrentCulture);
        Bitrate.SelectedIndex = index < 0 ? Presets.Length : index;
        FrameRate.SelectedIndex = value.Fps == 30 ? 0 : 1;
    }

    internal Settings Read()
    {
        uint bitrate;
        if (Bitrate.SelectedIndex is >= 0 and < 3) bitrate = Presets[Bitrate.SelectedIndex];
        else if (decimal.TryParse(Custom.Text, NumberStyles.Number, CultureInfo.CurrentCulture, out decimal mbps) && mbps is >= 0.5m and <= 50m)
            bitrate = (uint)(mbps * 1_000_000);
        else throw new ArgumentException("请输入 0.5–50 Mbps 范围内的码率。");

        return new Settings { Bitrate = bitrate, Fps = FrameRate.SelectedIndex == 0 ? 30u : 60u };
    }

    private void SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Custom is not null) Custom.Visibility = Bitrate.SelectedIndex == Presets.Length ? Visibility.Visible : Visibility.Collapsed;
    }
}
