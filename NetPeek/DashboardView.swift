import SwiftUI

/// The dashboard window: a native `NavigationSplitView` with a sidebar source
/// list and a detail pane per section. Resizable, adaptive (the sidebar
/// collapses on narrow widths via the standard toolbar control), and it flips
/// the app to a regular (Dock-visible) app while open.
struct DashboardView: View {
    @Bindable var model: AppModel

    @State private var selection: DashboardSection? = .overview
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(DashboardSection.allCases, selection: $selection) { section in
                Label(section.title, systemImage: section.symbol)
                    .tag(section)
            }
            .safeAreaInset(edge: .bottom) { sidebarSpeed }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
            .navigationTitle("NetPeek")
        } detail: {
            detail
                .navigationTitle(selection?.title ?? "NetPeek")
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1000, minHeight: 640)
        .onAppear { model.isDashboardLive = true; model.dashboardSection = selection; DashboardWindow.didOpen() }
        .onDisappear { model.isDashboardLive = false; model.dashboardSection = nil; DashboardWindow.didClose() }
        .onChange(of: selection) { _, newValue in model.dashboardSection = newValue }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection ?? .overview {
        case .overview:
            OverviewView(model: model)
        case .applications:
            ApplicationsView(model: model)
        case .connections:
            ConnectionsView(model: model)
        case .history:
            HistoryView(model: model, limitMonitor: model.limitMonitor)
        case .boost:
            BoostView(units: model.settings.units)
        case .diagnostics:
            DiagnosticsView()
        case .devices:
            DevicesView()
        case .guardian:
            GuardView(model: model)
        case .worldMap:
            WorldMapView(model: model)
        case .settings:
            SettingsForm(settings: model.settings)
        }
    }

    /// Live speed, pinned to the bottom of the sidebar so it's visible on
    /// every page without crowding the title bar.
    private var sidebarSpeed: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Live").font(Theme.Typo.caption).foregroundStyle(.tertiary)
            HStack(spacing: Theme.Space.m) {
                Label(RateFormatting.rate(model.systemRxRate, units: model.settings.units), systemImage: Theme.downloadSymbol)
                    .foregroundStyle(Theme.download)
                Label(RateFormatting.rate(model.systemTxRate, units: model.settings.units), systemImage: Theme.uploadSymbol)
                    .foregroundStyle(Theme.upload)
            }
            .font(Theme.Typo.label.monospacedDigit())
            .labelStyle(.titleAndIcon)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.l)
    }
}
