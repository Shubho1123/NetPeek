using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using NetPeek.Services;

namespace NetPeek.ViewModels;

/// <summary>
/// Backs both the tray icon's context menu and the dashboard window's chrome.
/// Owns no UI itself — MainWindow/App wire these commands to the tray menu
/// and window visibility.
/// </summary>
public sealed partial class MainViewModel : ObservableObject
{
    private readonly ISettingsService _settingsService;

    /// <summary>Raised when the tray/menu asks to show and focus the dashboard window.</summary>
    public event EventHandler? OpenDashboardRequested;

    /// <summary>Raised when the tray/menu asks to navigate straight to Settings.</summary>
    public event EventHandler? OpenSettingsRequested;

    /// <summary>Raised when the tray/menu asks to quit the app.</summary>
    public event EventHandler? QuitRequested;

    [ObservableProperty]
    private string _statusMessage = string.Empty;

    public MainViewModel(ISettingsService settingsService)
    {
        _settingsService = settingsService;
    }

    [RelayCommand]
    private void OpenDashboard() => OpenDashboardRequested?.Invoke(this, EventArgs.Empty);

    [RelayCommand]
    private void OpenSettings() => OpenSettingsRequested?.Invoke(this, EventArgs.Empty);

    [RelayCommand]
    private void CheckForUpdates()
    {
        // Stub for M1 — real implementation (Velopack UpdateManager) lands in M6.
        StatusMessage = "Checking for updates isn't implemented yet (arrives in M6).";
    }

    [RelayCommand]
    private void Quit() => QuitRequested?.Invoke(this, EventArgs.Empty);
}
