using Microsoft.Win32;

namespace NetPeek.Services;

/// <summary>
/// Launch-at-login via the per-user Run registry key
/// (<c>HKCU\Software\Microsoft\Windows\CurrentVersion\Run</c>) — the standard
/// mechanism for unpackaged Win32/WinUI apps (no Task Scheduler, no MSIX
/// startup-task registration, both of which assume packaging models this app
/// deliberately doesn't use — see NetPeek.csproj's WindowsPackageType note).
/// </summary>
public sealed class StartupService : IStartupService
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "NetPeek";

    public bool IsEnabled
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
            return key?.GetValue(ValueName) is not null;
        }
    }

    public void SetEnabled(bool enabled)
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: true)
            ?? Registry.CurrentUser.CreateSubKey(RunKeyPath);
        if (enabled)
        {
            var exePath = Environment.ProcessPath
                ?? throw new InvalidOperationException("Could not determine the running executable's path.");
            key.SetValue(ValueName, $"\"{exePath}\"");
        }
        else
        {
            key.DeleteValue(ValueName, throwOnMissingValue: false);
        }
    }
}
