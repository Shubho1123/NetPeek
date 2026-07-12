namespace NetPeek.Models;

/// <summary>
/// Units for displayed rates. Mirrors the macOS app's Settings.Units.
/// </summary>
public enum RateUnits
{
    Bytes,      // B/s, KB/s, MB/s, GB/s
    Bits,       // bit/s, Kbit/s, Mbit/s, Gbit/s
    Megabits,   // fixed Mbps
}

/// <summary>
/// Tray icon display density. Mirrors the macOS app's Settings.MenuBarMode
/// (compact/detailed), adapted to the Windows tray's tighter space.
/// </summary>
public enum TrayDisplayMode
{
    Compact,    // "↓12.4  ↑142"
    Detailed,   // "↓12.4 MB/s  ↑142 KB/s"
}

/// <summary>
/// History retention window. Mirrors the macOS app's Settings.Retention.
/// </summary>
public enum HistoryRetention
{
    Day = 1,
    Week = 7,
    Month = 30,
}

/// <summary>
/// App theme override. WinUI 3 apps default to following Windows' setting;
/// this lets the user pin Light/Dark explicitly, matching System Settings'
/// own "Choose your mode" convention.
/// </summary>
public enum AppTheme
{
    System,
    Light,
    Dark,
}

/// <summary>
/// Persisted user preferences. Plain POCO, serialized as JSON — see
/// <see cref="Services.SettingsService"/>. Field-for-field mirrors the macOS
/// app's Settings.swift so the two products stay conceptually in sync, while
/// each persists and edits its copy in its own platform-native way (no file
/// sharing between the two apps — that would violate "never compromise the
/// native experience for code sharing").
/// </summary>
public sealed class AppSettings
{
    public RateUnits Units { get; set; } = RateUnits.Bytes;
    public TrayDisplayMode TrayDisplayMode { get; set; } = TrayDisplayMode.Detailed;
    public AppTheme Theme { get; set; } = AppTheme.System;

    /// <summary>Menu-bar/tray update interval, in seconds. Allowed: 0.5, 1, 2, 5.</summary>
    public double UpdateIntervalSeconds { get; set; } = 1.0;

    /// <summary>Idle per-app history sampling cadence, in seconds. Allowed: 10, 5, 2.
    /// Configurable independent of schema/recorder design (see macOS docs/M2 notes)
    /// — lower values improve short-connection accuracy at a small CPU cost.</summary>
    public double HistorySamplingIntervalSeconds { get; set; } = 10.0;

    public bool ShowInactiveApps { get; set; } = false;
    public HistoryRetention Retention { get; set; } = HistoryRetention.Day;
    public bool LaunchAtLogin { get; set; } = false;

    public static readonly double[] UpdateIntervalOptions = [0.5, 1, 2, 5];
    public static readonly double[] HistorySamplingIntervalOptions = [10, 5, 2];

    /// <summary>Rate below which an app is considered inactive and hidden by
    /// default. Mirrors AppModel.inactiveThreshold on macOS (1 KB/s).</summary>
    public const double InactiveThresholdBytesPerSecond = 1_000;
}
