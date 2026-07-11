import SwiftUI
import NetPeekCore

/// One app in the "Top Apps" list: icon, name, download/upload rate, and —
/// when the app has known remote peers — an expander revealing its top hosts.
/// (Hosts are peer IPs today; M3 adds reverse-DNS names and services on the
/// same rows.)
struct ProcessRowView: View {
    let process: AppModel.DisplayProcess
    let units: Settings.Units
    @State private var expanded = false

    private var canExpand: Bool { !process.hosts.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if canExpand { withAnimation(.snappy(duration: 0.18)) { expanded.toggle() } }
            } label: {
                appRow
            }
            .buttonStyle(.plain)
            .disabled(!canExpand)

            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(process.hosts.prefix(6)) { host in
                        hostRow(host)
                    }
                }
                .padding(.leading, 30)
                .padding(.top, 2)
                .padding(.bottom, 4)
            }
        }
    }

    private var appRow: some View {
        HStack(spacing: Theme.Space.s) {
            chevron
            icon.frame(width: 20, height: 20)
            Text(process.name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Theme.Space.s)
            RatePairView(rxRate: process.rxRate, txRate: process.txRate, units: units)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var chevron: some View {
        if canExpand {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 10)
        } else {
            Color.clear.frame(width: 10)
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let image = process.icon {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .foregroundStyle(.secondary)
        }
    }

    private func hostRow(_ host: HostUsage) -> some View {
        HStack(spacing: Theme.Space.s) {
            Image(systemName: "globe")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            Text(host.displayName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Theme.Space.s)
            RatePairView(rxRate: host.rxRate, txRate: host.txRate, units: units, compact: true)
        }
    }
}

/// A compact download/upload rate pair, used for apps and hosts.
struct RatePairView: View {
    let rxRate: Double
    let txRate: Double
    let units: Settings.Units
    var compact: Bool = false

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            rate(rxRate, symbol: Theme.downloadSymbol, color: Theme.download)
            rate(txRate, symbol: Theme.uploadSymbol, color: Theme.upload)
        }
    }

    private func rate(_ value: Double, symbol: String, color: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(color)
            Text(RateFormatting.rate(value, units: units))
                .font(.system(size: compact ? 9 : 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(width: compact ? 72 : 82, alignment: .trailing)
    }
}
