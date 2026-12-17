import SwiftUI

/// Shared visual language: one type scale, one spacing scale, one surface.
///
/// Hierarchy rules used across NetPeek:
/// 1. One hero number per screen (live speed), set in `Type.hero`.
/// 2. Supporting metrics use `Type.metric`; labels are small, medium-weight,
///    secondary — never louder than the value they label.
/// 3. Color carries meaning only: blue = download, orange = upload,
///    green/orange/red = data-plan status. Everything else is neutral.
/// 4. One card style (`Card`), one corner radius, consistent 8-pt spacing.
enum Theme {
    static let download = Color.blue
    static let upload = Color.orange

    static let dropdownWidth: CGFloat = 340
    static let corner: CGFloat = 12

    static let downloadSymbol = "arrow.down"
    static let uploadSymbol = "arrow.up"

    /// Spacing scale for consistent rhythm.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Type scale. Numbers are rounded + monospaced so live values don't jitter.
    enum Typo {
        static let hero = Font.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit()
        static let heroCompact = Font.system(size: 24, weight: .semibold, design: .rounded).monospacedDigit()
        static let metric = Font.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit()
        static let title = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 12)
        static let label = Font.system(size: 11, weight: .medium)
        static let caption = Font.system(size: 10)
    }

    /// Color for a data-plan fraction used.
    static func planTint(_ fraction: Double) -> Color {
        fraction >= 1 ? .red : fraction >= 0.8 ? .orange : .green
    }
}

/// The one surface style: a soft filled rounded rectangle with a hairline.
struct Surface: ViewModifier {
    var padding: CGFloat = Theme.Space.l + 2
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
    }
}

extension View {
    func surface(padding: CGFloat = Theme.Space.l + 2) -> some View {
        modifier(Surface(padding: padding))
    }
}

/// A small uppercase-free label with an optional colored glyph.
struct MetricLabel: View {
    let text: String
    var symbol: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
            }
            Text(text)
                .font(Theme.Typo.label)
                .foregroundStyle(.secondary)
        }
    }
}

/// Live download/upload hero: two big numbers side by side.
struct HeroRates: View {
    let rx: Double
    let tx: Double
    let units: Settings.Units
    var compact = false

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.xl) {
            figure("Download", rx, Theme.downloadSymbol, Theme.download)
            figure("Upload", tx, Theme.uploadSymbol, Theme.upload)
            Spacer(minLength: 0)
        }
    }

    private func figure(_ title: String, _ value: Double, _ symbol: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            MetricLabel(text: title, symbol: symbol, tint: tint)
            Text(RateFormatting.rate(value, units: units))
                .font(compact ? Theme.Typo.heroCompact : Theme.Typo.hero)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }
}
