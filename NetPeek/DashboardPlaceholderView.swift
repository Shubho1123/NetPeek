import SwiftUI

/// Tasteful placeholder for dashboard sections not yet implemented (M2.4–M2.6).
/// Communicates intent without looking broken.
struct DashboardPlaceholderView: View {
    let section: DashboardSection
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: section.symbol)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text(section.title)
                .font(.system(size: 18, weight: .semibold))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}
