using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.UI.Xaml;
using NetPeek.Services;
using NetPeek.ViewModels;

namespace NetPeek;

/// <summary>
/// Composition root. Boots a generic host purely for its DI container (no
/// hosted services yet — M2's network-monitor polling loop is a natural
/// future <see cref="Microsoft.Extensions.Hosting.IHostedService"/>, which is
/// why this is already host-based rather than a bare ServiceCollection).
///
/// Tray-only on launch, mirroring the macOS app's menu-bar-agent behavior:
/// the dashboard window is constructed (so the tray has something to show)
/// but never activated until the user asks for it.
/// </summary>
public partial class App : Application
{
    private readonly IHost _host;

    public static IServiceProvider Services { get; private set; } = null!;

    public App()
    {
        InitializeComponent();

        _host = Host.CreateDefaultBuilder()
            .ConfigureServices((_, services) =>
            {
                services.AddSingleton<ISettingsService, SettingsService>();
                services.AddSingleton<IStartupService, StartupService>();
                services.AddSingleton<MainViewModel>();
                services.AddSingleton<MainWindow>();
                services.AddTransient<SettingsViewModel>();
            })
            .Build();

        Services = _host.Services;
        _host.Start();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        // Resolving MainWindow constructs it (and the tray icon within it)
        // but does not show it — see MainWindow's constructor.
        _ = Services.GetRequiredService<MainWindow>();
    }
}
