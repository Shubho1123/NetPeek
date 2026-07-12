using NetPeek.Models;

namespace NetPeek.Services;

/// <summary>
/// Loads/saves <see cref="AppSettings"/> and notifies subscribers when it changes,
/// so the tray, dashboard, and any future feature can all react live — the
/// same role AppModel.settings + @Observable plays on macOS.
/// </summary>
public interface ISettingsService
{
    AppSettings Current { get; }

    /// <summary>Raised after <see cref="Save"/> persists a change.</summary>
    event EventHandler<AppSettings>? SettingsChanged;

    void Save();
}
