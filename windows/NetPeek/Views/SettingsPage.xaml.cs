using Microsoft.UI.Xaml.Controls;
using NetPeek.Models;
using NetPeek.ViewModels;

namespace NetPeek.Views;

/// <summary>
/// Code-behind maps each control's selection directly to/from
/// <see cref="SettingsViewModel"/> properties. Deliberately uses plain
/// ComboBoxItem/SelectedIndex mapping rather than x:Bind-to-enum converters —
/// fewer moving parts to get exactly right without a compiler available in
/// this environment to check against (see ../../README.md).
/// </summary>
public sealed partial class SettingsPage : Page
{
    private readonly SettingsViewModel _viewModel;
    private bool _isInitializing = true;

    // HistoryRetention's underlying values are 1/7/30, not 0/1/2, so this
    // maps ComboBox index -> enum value explicitly (see Models/AppSettings.cs).
    private static readonly HistoryRetention[] RetentionByIndex =
    [
        HistoryRetention.Day, HistoryRetention.Week, HistoryRetention.Month,
    ];

    public SettingsPage()
    {
        InitializeComponent();
        _viewModel = App.Services.GetRequiredService<SettingsViewModel>();
        LoadFromViewModel();
        _isInitializing = false;
    }

    private void LoadFromViewModel()
    {
        UnitsCombo.SelectedIndex = (int)_viewModel.Units;
        TrayDisplayModeCombo.SelectedIndex = (int)_viewModel.TrayDisplayMode;
        ThemeCombo.SelectedIndex = (int)_viewModel.Theme;
        ShowInactiveAppsToggle.IsOn = _viewModel.ShowInactiveApps;
        LaunchAtLoginToggle.IsOn = _viewModel.LaunchAtLogin;

        RetentionCombo.SelectedIndex = Array.IndexOf(RetentionByIndex, _viewModel.Retention);
        UpdateIntervalCombo.SelectedIndex = Array.IndexOf(_viewModel.UpdateIntervalOptions.ToArray(), _viewModel.UpdateIntervalSeconds);
        HistorySamplingCombo.SelectedIndex = Array.IndexOf(_viewModel.HistorySamplingIntervalOptions.ToArray(), _viewModel.HistorySamplingIntervalSeconds);
    }

    private void UnitsCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        _viewModel.Units = (RateUnits)UnitsCombo.SelectedIndex;
    }

    private void TrayDisplayModeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        _viewModel.TrayDisplayMode = (TrayDisplayMode)TrayDisplayModeCombo.SelectedIndex;
    }

    private void ThemeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        _viewModel.Theme = (AppTheme)ThemeCombo.SelectedIndex;
    }

    private void RetentionCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing || RetentionCombo.SelectedIndex < 0) return;
        _viewModel.Retention = RetentionByIndex[RetentionCombo.SelectedIndex];
    }

    private void UpdateIntervalCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing || UpdateIntervalCombo.SelectedIndex < 0) return;
        _viewModel.UpdateIntervalSeconds = _viewModel.UpdateIntervalOptions[UpdateIntervalCombo.SelectedIndex];
    }

    private void HistorySamplingCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing || HistorySamplingCombo.SelectedIndex < 0) return;
        _viewModel.HistorySamplingIntervalSeconds = _viewModel.HistorySamplingIntervalOptions[HistorySamplingCombo.SelectedIndex];
    }

    private void ShowInactiveAppsToggle_Toggled(object sender, Microsoft.UI.Xaml.RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _viewModel.ShowInactiveApps = ShowInactiveAppsToggle.IsOn;
    }

    private void LaunchAtLoginToggle_Toggled(object sender, Microsoft.UI.Xaml.RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _viewModel.LaunchAtLogin = LaunchAtLoginToggle.IsOn;
    }
}
