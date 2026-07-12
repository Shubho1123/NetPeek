using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using NetPeek.ViewModels;

namespace NetPeek.Views;

/// <summary>
/// Reused for every dashboard section not yet implemented. The specific
/// title/message/glyph arrive as the navigation parameter — see
/// MainWindow.xaml.cs's NavigationView_ItemInvoked.
/// </summary>
public sealed partial class PlaceholderPage : Page
{
    public PlaceholderPage()
    {
        InitializeComponent();
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is PlaceholderViewModel vm)
        {
            TitleText.Text = vm.Title;
            MessageText.Text = vm.Message;
            GlyphIcon.Glyph = vm.Glyph;
        }
    }
}
