namespace NetPeek.ViewModels;

/// <summary>
/// Backs PlaceholderPage — the not-yet-implemented dashboard sections
/// (Overview/Applications/Connections/History arrive in M2-M5). Mirrors the
/// macOS app's DashboardPlaceholderView so the shell reads as intentional,
/// not broken, before those milestones land.
/// </summary>
public sealed class PlaceholderViewModel
{
    public string Title { get; }
    public string Message { get; }
    public string Glyph { get; }

    public PlaceholderViewModel(string title, string message, string glyph)
    {
        Title = title;
        Message = message;
        Glyph = glyph;
    }
}
