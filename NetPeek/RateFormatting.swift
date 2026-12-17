import Foundation

/// Formats byte-per-second rates for display, honoring the user's unit
/// preference (bytes, bits, or fixed Mbps). Decimal (SI) scaling, matching
/// how macOS reports network throughput.
enum RateFormatting {

    /// Full form with unit, e.g. "12.4 MB/s", "99.2 Mbps", "340 Kbit/s".
    static func rate(_ bytesPerSecond: Double, units: Settings.Units) -> String {
        let scaled = scale(bytesPerSecond, units: units)
        return "\(format(scaled.value)) \(scaled.unit)"
    }

    /// Value only, no unit — for the compact menu bar ("12.4").
    static func compactValue(_ bytesPerSecond: Double, units: Settings.Units) -> String {
        format(scale(bytesPerSecond, units: units).value)
    }

    /// The unit string alone for a given rate ("MB/s", "Mbps") — useful when
    /// value and unit are styled separately.
    static func unit(_ bytesPerSecond: Double, units: Settings.Units) -> String {
        scale(bytesPerSecond, units: units).unit
    }

    /// A memory size for the stats footer, e.g. "14.2 MB".
    static func memory(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576  // MiB, matching Activity Monitor
        return String(format: "%.1f MB", mb)
    }

    /// Data volume with an adaptive unit (KB…TB, decimal like data plans).
    static func bytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .decimal)
    }

    // MARK: - Scaling

    private static func scale(_ bytesPerSecond: Double, units: Settings.Units) -> (value: Double, unit: String) {
        let v = max(0, bytesPerSecond)
        switch units {
        case .megabits:
            return (v * 8 / 1_000_000, "Mbps")
        case .bytes:
            return scaleDecimal(v, units: ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"])
        case .bits:
            return scaleDecimal(v * 8, units: ["bit/s", "Kbit/s", "Mbit/s", "Gbit/s", "Tbit/s"])
        }
    }

    private static func scaleDecimal(_ value: Double, units: [String]) -> (value: Double, unit: String) {
        var scaled = value
        var index = 0
        while scaled >= 1_000, index < units.count - 1 {
            scaled /= 1_000
            index += 1
        }
        return (scaled, units[index])
    }

    /// One decimal below 10, none at/above — keeps width stable and readable.
    private static func format(_ value: Double) -> String {
        if value < 10 {
            // Show the base unit (bytes) as whole numbers; only fractions of
            // a larger unit get a decimal.
            let precision = value == value.rounded() ? 0 : 1
            return String(format: "%.\(precision)f", value)
        }
        return String(format: "%.0f", value)
    }
}
