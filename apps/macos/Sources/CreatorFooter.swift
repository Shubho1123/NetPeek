import SwiftUI

/// A subtle attribution line for the bottom of a window/popover — sized and
/// colored like other secondary metadata in the app (e.g. the version
/// label), not a promotional banner. Center-aligned; the whole line is a
/// link that opens `url` and shows a pointing-hand cursor on hover.
struct CreatorFooter: View {
    let creatorName: String
    let url: URL
    var prefixText: String = "Built with ❤️ by"

    var body: some View {
        Link(destination: url) {
            Text("\(prefixText) \(creatorName)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, Theme.Space.s)
        .onHover { hovering in
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}
