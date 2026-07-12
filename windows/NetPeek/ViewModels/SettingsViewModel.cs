using CommunityToolkit.Mvvm.ComponentModel;
using NetPeek.Models;
using NetPeek.Services;

namespace NetPeek.ViewModels;

/// <summary>
/// Backs SettingsPage. Each property setter both updates the live
/// <see cref="AppSettings"/> instance and persists it immediately — matching
/// the macOS app's Settings.swift (a didSet-per-property @Observable class)
/// rather than a "Save" button, which isn't the Windows 11 Settings-app
/// convention (Settings pages there apply changes as you make them).
/// </summary>
public sealed partial class SettingsViewModel : ObservableObject
{
    private readonly ISettingsService _settingsService;
    private readonly IStartupService _startupService;

    public IReadOnlyList<double> UpdateIntervalOptions { get; } = AppSettings.UpdateIntervalOptions;
    public IReadOnlyList<double> HistorySamplingIntervalOptions { get; } = AppSettings.HistorySamplingIntervalOptions;

    [ObservableProperty]
    private RateUnits _units;

    [ObservableProperty]
    private TrayDisplayMode _trayDisplayMode;

    [ObservableProperty]
    private AppTheme _theme;

    [ObservableProperty]
    private double _updateIntervalSeconds;

    [ObservableProperty]
    private double _historySamplingIntervalSeconds;

    [ObservableProperty]
    private bool _showInactiveApps;

    [ObservableProperty]
    private HistoryRetention _retention;

    [ObservableProperty]
    private bool _launchAtLogin;

    public SettingsViewModel(ISettingsService settingsService, IStartupService startupService)
    {
        _settingsService = settingsService;
        _startupService = startupService;

        var current = settingsService.Current;
        _units = current.Units;
        _trayDisplayMode = current.TrayDisplayMode;
        _theme = current.Theme;
        _updateIntervalSeconds = current.UpdateIntervalSeconds;
        _historySamplingIntervalSeconds = current.HistorySamplingIntervalSeconds;
        _showInactiveApps = current.ShowInactiveApps;
        _retention = current.Retention;
        // Reflect the real registry state, not just whatever was last saved —
        // matches macOS's Settings.init reading SMAppService.mainApp.status.
        _launchAtLogin = startupService.IsEnabled;
    }

    partial void OnUnitsChanged(RateUnits value) => Persist(s => s.Units = value);
    partial void OnTrayDisplayModeChanged(TrayDisplayMode value) => Persist(s => s.TrayDisplayMode = value);
    partial void OnThemeChanged(AppTheme value) => Persist(s => s.Theme = value);
    partial void OnUpdateIntervalSecondsChanged(double value) => Persist(s => s.UpdateIntervalSeconds = value);
    partial void OnHistorySamplingIntervalSecondsChanged(double value) => Persist(s => s.HistorySamplingIntervalSeconds = value);
    partial void OnShowInactiveAppsChanged(bool value) => Persist(s => s.ShowInactiveApps = value);
    partial void OnRetentionChanged(HistoryRetention value) => Persist(s => s.Retention = value);

    partial void OnLaunchAtLoginChanged(bool value)
    {
        _startupService.SetEnabled(value);
        Persist(s => s.LaunchAtLogin = value);
    }

    private void Persist(Action<AppSettings> apply)
    {
        apply(_settingsService.Current);
        _settingsService.Save();
    }
}
