import SwiftUI

/// Shared visual language. Colors are semantic and adapt to light/dark
/// automatically; download and upload get distinct, colorblind-friendly
/// hues (blue vs. orange) rather than red/green.
enum Theme {
    static let download = Color.blue
    static let upload = Color.orange

    static let dropdownWidth: CGFloat = 320
    static let corner: CGFloat = 10

    static let downloadSymbol = "arrow.down"
    static let uploadSymbol = "arrow.up"

    /// Spacing scale (multiples of 2) for consistent rhythm.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
    }
}
