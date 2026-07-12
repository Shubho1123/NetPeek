using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using NetPeek.Models;
using NetPeek.Services;
using NetPeek.ViewModels;
using NetPeek.Views;

namespace NetPeek;

/// <summary>
/// The dashboard window — the Windows analog of the macOS app's dashboard
/// (opened from the tray, not shown by default on launch). Closing it (the
/// titlebar X) hides it back to the tray rather than quitting, matching
/// the macOS app returning to a menu-bar-only agent; only the tray's "Quit"
/// truly exits.
/// </summary>
public sealed partial class MainWindow : Window
{
    public MainViewModel ViewModel { get; }

    private readonly ISettingsService _settingsService;
    private bool _isQuitting;

    public MainWindow(MainViewModel viewModel, ISettingsService settingsService)
    {
        ViewModel = viewModel;
        _settingsService = settingsService;
        InitializeComponent();

        // Mica — the Windows 11 material for primary app surfaces per Fluent
        // Design guidance (matches File Explorer / Settings). Never Acrylic
        // here; Acrylic is reserved for transient surfaces.
        SystemBackdrop = new MicaBackdrop();

        ApplyTheme(_settingsService.Current.Theme);
        _settingsService.SettingsChanged += (_, settings) => ApplyTheme(settings.Theme);

        TrySetTrayIcon();

        ViewModel.OpenDashboardRequested += (_, _) => ShowAndActivate();
        ViewModel.OpenSettingsRequested += (_, _) =>
        {
            ShowAndActivate();
            NavigateTo("Settings");
            NavView.SelectedItem = FindMenuItem("Settings", NavView.FooterMenuItems);
        };
        ViewModel.QuitRequested += (_, _) =>
        {
            _isQuitting = true;
            Microsoft.UI.Xaml.Application.Current.Exit();
        };

        Closed += MainWindow_Closed;
    }

    private void ApplyTheme(AppTheme theme)
    {
        if (Content is FrameworkElement root)
        {
            root.RequestedTheme = theme switch
            {
                AppTheme.Light => ElementTheme.Light,
                AppTheme.Dark => ElementTheme.Dark,
                _ => ElementTheme.Default,
            };
        }
    }

    private void TrySetTrayIcon()
    {
        try
        {
            var iconPath = System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
            if (System.IO.File.Exists(iconPath))
            {
                TrayIcon.Icon = new System.Drawing.Icon(iconPath);
            }
        }
        catch
        {
            // A missing/invalid icon shouldn't crash the app — the tray icon
            // just falls back to whatever default H.NotifyIcon uses.
        }
    }

    private void MainWindow_Closed(object sender, WindowEventArgs args)
    {
        if (_isQuitting)
        {
            return;
        }
        // WinUI 3's Closed event is (despite the name) cancelable via
        // Handled — the documented pattern for "hide to tray instead of
        // exiting." See ../../README.md if this doesn't resolve on your SDK
        // version; it's one of the few genuinely quirky WinUI 3 APIs.
        args.Handled = true;
        AppWindow.Hide();
    }

    private void ShowAndActivate()
    {
        AppWindow.Show();
        Activate();
    }

    private void NavView_Loaded(object sender, RoutedEventArgs e)
    {
        NavigateTo("Overview");
    }

    private void NavView_ItemInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs args)
    {
        if ((args.InvokedItemContainer as NavigationViewItem)?.Tag is string tag)
        {
            NavigateTo(tag);
        }
    }

    private static NavigationViewItem? FindMenuItem(string tag, object items) =>
        (items as System.Collections.IEnumerable)?
            .OfType<NavigationViewItem>()
            .FirstOrDefault(i => (string)i.Tag == tag);

    private void NavigateTo(string tag)
    {
        switch (tag)
        {
            case "Overview":
                ContentFrame.Navigate(typeof(PlaceholderPage), new PlaceholderViewModel(
                    "Overview", "Live rates, peaks, today's usage, and a throughput chart arrive in M2.", ""));
                break;
            case "Applications":
                ContentFrame.Navigate(typeof(PlaceholderPage), new PlaceholderViewModel(
                    "Applications", "A sortable, searchable per-app bandwidth table arrives in M3.", ""));
                break;
            case "Connections":
                ContentFrame.Navigate(typeof(PlaceholderPage), new PlaceholderViewModel(
                    "Connections", "A live connection inspector arrives in M4.", ""));
                break;
            case "History":
                ContentFrame.Navigate(typeof(PlaceholderPage), new PlaceholderViewModel(
                    "History", "Usage history and charts arrive in M5.", ""));
                break;
            case "Settings":
                ContentFrame.Navigate(typeof(SettingsPage));
                break;
        }
    }
}
