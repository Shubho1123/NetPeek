import SwiftUI

/// A supporting metric: small label on top, one clear value, optional
/// secondary line. Deliberately quieter than the hero figures.
struct DashboardStatCard: View {
    let title: String
    let value: String
    var subtitle: String?
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MetricLabel(text: title, symbol: symbol, tint: tint)
            Text(value)
                .font(Theme.Typo.metric)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typo.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .surface(padding: Theme.Space.l)
    }
}
