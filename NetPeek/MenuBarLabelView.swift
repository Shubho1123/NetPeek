import SwiftUI

/// The status-bar item content: live download/upload rates.
///
/// Uses Unicode arrows (↓ ↑) rather than SF Symbols, which render
/// unreliably inside a `MenuBarExtra` label (they were invisible with
/// `Text(Image(...))` interpolation). Plain glyphs always draw in the menu
/// bar's template color and adapt to light/dark automatically. Monospaced
/// digits keep the width from jittering as values change.
struct MenuBarLabelView: View {
    @Bindable var model: AppModel

    var body: some View {
        Text(labelText)
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .task { model.start() }
    }

    private var labelText: String {
        let units = model.settings.units
        switch model.settings.menuBarMode {
        case .compact:
            let rx = RateFormatting.compactValue(model.systemRxRate, units: units)
            let tx = RateFormatting.compactValue(model.systemTxRate, units: units)
            return "↓\(rx)  ↑\(tx)"
        case .detailed:
            let rx = RateFormatting.rate(model.systemRxRate, units: units)
            let tx = RateFormatting.rate(model.systemTxRate, units: units)
            return "↓\(rx)  ↑\(tx)"
        }
    }
}
