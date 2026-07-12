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
        VStack(spacing: 0) {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                List(DashboardSection.allCases, selection: $selection) { section in
                    Label(section.title, systemImage: section.symbol)
                        .tag(section)
                }
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
                .navigationTitle("NetPeek")
            } detail: {
                detail
                    .navigationTitle(selection?.title ?? "NetPeek")
                    .toolbar { toolbarContent }
            }
            .navigationSplitViewStyle(.balanced)

            // Spacer lets the split view claim all available height; the
            // footer stays pinned to the very bottom at any window size.
            Spacer(minLength: 0)
            Divider()
            CreatorFooter(creatorName: "Subha", url: URL(string: "https://netpeek.netlify.app")!)
        }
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
            HistoryView(model: model)
        case .settings:
            SettingsForm(settings: model.settings)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .status) {
            HStack(spacing: 12) {
                rateLabel(model.systemRxRate, symbol: Theme.downloadSymbol, color: Theme.download)
                rateLabel(model.systemTxRate, symbol: Theme.uploadSymbol, color: Theme.upload)
            }
        }
    }

    private func rateLabel(_ value: Double, symbol: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(color)
            Text(RateFormatting.rate(value, units: model.settings.units))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
        }
    }
}
