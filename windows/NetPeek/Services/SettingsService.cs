using System.Text.Json;
using System.Text.Json.Serialization;
using NetPeek.Models;

namespace NetPeek.Services;

/// <summary>
/// JSON-file-backed settings store at <c>%LOCALAPPDATA%\NetPeek\settings.json</c>.
///
/// Deliberately plain file I/O rather than <c>Windows.Storage.ApplicationData</c>:
/// that API's "unpackaged app" support depends on Windows App SDK bootstrap
/// details that vary by version and are easy to get subtly wrong — and this
/// project has no Windows machine available to compile-check that assumption
/// against (see ../../README.md's verification note). Plain <see cref="System.IO"/>
/// against a well-known folder has no such failure mode and needs no bootstrap.
/// </summary>
public sealed class SettingsService : ISettingsService
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() },
    };

    private readonly string _filePath;

    public AppSettings Current { get; private set; }

    public event EventHandler<AppSettings>? SettingsChanged;

    public SettingsService()
    {
        var directory = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "NetPeek");
        Directory.CreateDirectory(directory);
        _filePath = Path.Combine(directory, "settings.json");
        Current = Load();
    }

    private AppSettings Load()
    {
        try
        {
            if (File.Exists(_filePath))
            {
                var json = File.ReadAllText(_filePath);
                var loaded = JsonSerializer.Deserialize<AppSettings>(json, JsonOptions);
                if (loaded is not null)
                {
                    return loaded;
                }
            }
        }
        catch (Exception)
        {
            // Corrupt or unreadable settings file: fall back to defaults rather
            // than crash the app on launch. The next Save() overwrites it.
        }
        return new AppSettings();
    }

    public void Save()
    {
        try
        {
            var json = JsonSerializer.Serialize(Current, JsonOptions);
            File.WriteAllText(_filePath, json);
        }
        catch (Exception)
        {
            // Best-effort persistence; a failed write (e.g. disk full, locked
            // file) shouldn't crash the app — the in-memory settings still
            // apply for this session.
        }
        SettingsChanged?.Invoke(this, Current);
    }
}
