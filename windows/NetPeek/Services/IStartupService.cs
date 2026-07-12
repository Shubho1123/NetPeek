namespace NetPeek.Services;

/// <summary>
/// Launch-at-login control. The Windows analog of macOS's SMAppService.
/// </summary>
public interface IStartupService
{
    bool IsEnabled { get; }
    void SetEnabled(bool enabled);
}
