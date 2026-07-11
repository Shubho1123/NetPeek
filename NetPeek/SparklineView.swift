import SwiftUI
import NetPeekCore

/// A compact live throughput graph: download and upload as overlaid, smoothly
/// interpolated filled areas sharing a baseline, auto-scaled to the visible
/// window's peak. Drawn with `Canvas` (no per-point views) to stay light.
struct SparklineView: View {
    let history: [AppModel.RatePoint]
    var height: CGFloat = 60

    private let minScale: Double = 1_000  // avoid wild scaling when near-idle

    var body: some View {
        Canvas { context, size in
            guard history.count > 1 else { return }
            let peak = max(history.map { max($0.rx, $0.tx) }.max() ?? minScale, minScale)

            drawArea(in: &context, size: size, peak: peak,
                     value: { $0.rx }, color: Theme.download)
            drawArea(in: &context, size: size, peak: peak,
                     value: { $0.tx }, color: Theme.upload)
        }
        .frame(height: height)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Network throughput over the last minute")
    }

    private func drawArea(
        in context: inout GraphicsContext,
        size: CGSize,
        peak: Double,
        value: (AppModel.RatePoint) -> Double,
        color: Color
    ) {
        let points = history.enumerated().map { index, sample -> CGPoint in
            let x = size.width * CGFloat(index) / CGFloat(history.count - 1)
            let y = size.height - CGFloat(value(sample) / peak) * size.height
            return CGPoint(x: x, y: y)
        }

        let line = smoothPath(points)
        var area = line
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()

        context.fill(area, with: .linearGradient(
            Gradient(colors: [color.opacity(0.40), color.opacity(0.03)]),
            startPoint: CGPoint(x: 0, y: 0),
            endPoint: CGPoint(x: 0, y: size.height)))
        context.stroke(line, with: .color(color.opacity(0.9)),
                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
    }

    /// Catmull-Rom spline through the points, emitted as cubic Béziers —
    /// smooth without overshooting, cheap to compute.
    private func smoothPath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            points.dropFirst().forEach { path.addLine(to: $0) }
            return path
        }
        for i in 0..<(points.count - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, points.count - 1)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        return path
    }
}
