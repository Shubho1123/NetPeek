import NetPeekCore
import SwiftUI

/// NetPeek's own world map, in the look of Apple Maps at night: the whole
/// world at once (Apple's map stops at half), every internet road, faint; the
/// roads this Mac is using; and light running along them, out and in. Core
/// Animation moves the light outside the app, so it's smooth and costs little.
struct WorldCanvas: NSViewRepresentable {
    struct Route: Equatable {
        /// From this Mac to the city.
        var points: [GeoPoint]
        var kilometres: Double
        var down = 0.0
        var up = 0.0
        /// Dot size, in points.
        var dot = 10.0
    }

    /// Lets the buttons on the map move it.
    @MainActor
    final class Remote {
        fileprivate weak var view: WorldView?
        func zoom(by factor: Double) { view?.zoom(by: factor) }
        func showEverything() { view?.showEverything() }
    }

    let routes: [String: Route]
    let home: GeoPoint
    let reduceMotion: Bool
    let remote: Remote
    @Binding var selected: String?

    func makeNSView(context: Context) -> WorldView {
        let view = WorldView()
        remote.view = view
        return view
    }

    func updateNSView(_ view: WorldView, context: Context) {
        view.onSelect = { selected = $0 }
        view.show(self)
    }
}

final class WorldView: NSView {
    var onSelect: (String?) -> Void = { _ in }

    /// Where the map is: the middle in map units (the world is 1 wide and
    /// repeats sideways), and how many points wide the world is on screen.
    private struct Camera { var x = 0.5, y = 0.42, world = 0.0 }

    /// The map's drawing size; everything on it is drawn once, then scaled.
    private nonisolated static let size = 4096.0

    // Colours of Apple Maps at night.
    private static let water = NSColor(srgbRed: 0.075, green: 0.125, blue: 0.19, alpha: 1)
    private static let land = NSColor(srgbRed: 0.17, green: 0.18, blue: 0.195, alpha: 1)
    private static let border = NSColor(srgbRed: 0.33, green: 0.34, blue: 0.36, alpha: 1)

    /// Top-left origin, like the view. (AppKit resets the flip on a view's own layer.)
    private let stage = CALayer()
    /// The world three times side by side, so there's no edge to run into.
    private let globe = CAReplicatorLayer()
    /// The roads in use and their light, only as often as they're in view.
    private let traffic = CAReplicatorLayer()
    private let land = CAShapeLayer(), borders = CAShapeLayer(), roads = CAShapeLayer()
    /// A picture of the land and roads, shown while the map stands still, so
    /// only the light is drawn anew for every frame.
    private let still = CALayer()
    private let used = CALayer(), lights = CALayer(), signs = CALayer()
    private var base: [String: CAShapeLayer] = [:]
    private var light: [String: Light] = [:]
    private var dots: [String: CALayer] = [:]
    private let house = CALayer()
    private var names: [MapName] = []
    private var spotNames: [String: MapName] = [:]

    private var shown: WorldCanvas?
    private var camera = Camera()
    private var flight: (from: Camera, to: Camera, start: CFTimeInterval)?
    private var ticker: CADisplayLink?
    private var pictured: [Double] = []
    /// How far the roads in use go, west to east, in map units.
    private var reach = 0.0...1.0
    private var movedByHand = false
    private var dragged = false
    private var grabbed = CGPoint.zero

    override var acceptsFirstResponder: Bool { true }

    // MARK: - Setting up

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.masksToBounds = true
        root.backgroundColor = Self.water.cgColor
        layer = root                    // set first: this view only hosts layers
        wantsLayer = true
        stage.isGeometryFlipped = true
        root.addSublayer(stage)

        for side in [globe, traffic] {
            side.anchorPoint = .zero
            side.instanceTransform = CATransform3DMakeTranslation(Self.size, 0, 0)
        }
        globe.instanceCount = 3
        land.path = Self.outline.land
        land.fillColor = Self.land.cgColor
        land.fillRule = .evenOdd
        borders.path = Self.outline.borders
        borders.strokeColor = Self.border.cgColor
        roads.path = Self.roadPath
        roads.strokeColor = NSColor(srgbRed: 0.72, green: 0.8, blue: 0.9, alpha: 0.2).cgColor
        for line in [borders, roads] { line.fillColor = nil; line.lineJoin = .round }
        for sub in [land, borders, roads] { globe.addSublayer(sub) }
        for sub in [used, lights] { traffic.addSublayer(sub) }
        still.isHidden = true
        stage.addSublayer(still)
        stage.addSublayer(globe)
        stage.addSublayer(traffic)
        stage.addSublayer(signs)

        house.contents = Self.houseImage
        house.bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
        house.zPosition = 2
        signs.addSublayer(house)
        names = MapName.all
        for name in names { signs.addSublayer(name.layer) }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("World map of your internet connections")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.frame = bounds
        CATransaction.commit()
        if !movedByHand, flight == nil { camera = everything }
        place()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for case let line as CAShapeLayer in (globe.sublayers ?? []) + (used.sublayers ?? []) { line.contentsScale = scale }
        for l in light.values { l.setScale(scale) }
        pictured = []
        place()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { ticker?.invalidate(); ticker = nil; flight = nil }
    }

    // MARK: - The drawing

    /// A place in map units (Mercator, counted from the top).
    private nonisolated static func unit(_ p: GeoPoint) -> CGPoint {
        let s = sin(min(max(p.latitude, -85.05), 85.05) * .pi / 180)
        return CGPoint(x: (p.longitude + 180) / 360, y: 0.5 - log((1 + s) / (1 - s)) / (4 * .pi))
    }

    private nonisolated static func drawn(_ p: GeoPoint) -> CGPoint {
        let u = unit(p)
        return CGPoint(x: u.x * size, y: u.y * size)
    }

    private static let roadPath: CGPath = {
        let path = CGMutablePath()
        for road in SeaRoutes.roads {
            path.addLines(between: road.map(drawn))
        }
        return path
    }()

    /// Coastlines and borders from Natural Earth (public domain), as
    /// hundredths of a degree: longitude, latitude, longitude, …
    private static let outline: (land: CGPath, borders: CGPath) = {
        struct File: Decodable { let land: [[Int]], borders: [[Int]] }
        let land = CGMutablePath(), borders = CGMutablePath()
        if let url = Bundle.main.url(forResource: "world-map", withExtension: "json"),
           let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) {
            func points(_ flat: [Int]) -> [CGPoint] {
                stride(from: 0, to: flat.count - 1, by: 2).map { drawn(GeoPoint(Double(flat[$0 + 1]) / 100, Double(flat[$0]) / 100)) }
            }
            for shape in file.land { land.addLines(between: points(shape)); land.closeSubpath() }
            for line in file.borders { borders.addLines(between: points(line)) }
        }
        // Antarctica goes on below the map.
        land.addRect(CGRect(x: 0, y: size, width: size, height: size))
        return (land, borders)
    }()

    private static let houseImage: CGImage? = MapName.image(size: CGSize(width: 26, height: 26)) { rect in
        NSColor.white.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
        NSColor.systemGreen.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5)).fill()
        let style = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold).applying(.init(paletteColors: [.white]))
        guard let symbol = NSImage(systemSymbolName: "house.fill", accessibilityDescription: nil)?.withSymbolConfiguration(style) else { return }
        symbol.draw(at: CGPoint(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2),
                    from: .zero, operation: .sourceOver, fraction: 1)
    }

    func show(_ new: WorldCanvas) {
        let old = shown
        shown = new
        let across = new.routes.values.flatMap(\.points).map { Self.unit($0).x }
        reach = (across.min() ?? 0)...(across.max() ?? 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, line) in base where new.routes[id] == nil {
            line.removeFromSuperlayer()
            base[id] = nil
            dots.removeValue(forKey: id)?.removeFromSuperlayer()
            spotNames.removeValue(forKey: id)?.layer.removeFromSuperlayer()
        }
        for (key, l) in light where new.routes[l.route] == nil {
            l.removeFromSuperlayer()
            light[key] = nil
        }

        // Light only the busiest few; a dozen at once is just noise.
        let busy = Set(new.routes.sorted { $0.value.down + $0.value.up > $1.value.down + $1.value.up }.prefix(8).map(\.key))
        for (id, route) in new.routes {
            let changed = old?.routes[id]?.points != route.points, isSelected = new.selected == id
            let points = changed ? route.points.map(Self.drawn) : []
            let line = base[id] ?? makeBase(id, at: route.points.last)
            if changed {
                let path = CGMutablePath()
                path.addLines(between: points)
                line.path = path
            }
            line.strokeColor = NSColor(srgbRed: 1, green: 0.72, blue: 0.4, alpha: isSelected ? 0.85 : 0.32).cgColor
            if let dot = dots[id] {
                dot.bounds.size = CGSize(width: route.dot, height: route.dot)
                dot.cornerRadius = route.dot / 2
                dot.borderColor = NSColor.white.withAlphaComponent(isSelected ? 1 : 0.85).cgColor
                dot.borderWidth = isSelected ? 2.5 : 1.5
                dot.zPosition = isSelected ? 1 : 0
            }

            for inbound in [false, true] {
                let key = id + (inbound ? "<" : ">")
                let rate = inbound ? route.down : route.up
                let wanted = !new.reduceMotion && busy.contains(id) && rate >= 1
                if wanted, light[key] == nil {
                    // Really it's a tenth of a second; this is as fast as the eye can follow.
                    let l = Light(route: id, inbound: inbound, seconds: 1.1 + min(route.kilometres, 20_000) / 11_000,
                                  scale: window?.backingScaleFactor ?? 2)
                    lights.addSublayer(l)
                    light[key] = l
                    l.follow(route.points.map(Self.drawn))
                } else if changed {
                    light[key]?.follow(points)
                }
                light[key]?.set(rate: wanted ? rate : 0)
            }
        }
        for (key, l) in light where l.isSpent {
            l.removeFromSuperlayer()
            light[key] = nil
        }
        CATransaction.commit()

        if !movedByHand, old.map({ Set($0.routes.keys) != Set(new.routes.keys) || $0.home != new.home }) ?? true {
            if old?.routes.isEmpty ?? true { camera = everything } else { fly(to: everything) }
        }
        place()
    }

    private func makeBase(_ id: String, at end: GeoPoint?) -> CAShapeLayer {
        let line = CAShapeLayer()
        line.fillColor = nil
        line.lineJoin = .round
        line.contentsScale = window?.backingScaleFactor ?? 2
        used.addSublayer(line)
        base[id] = line
        let dot = CALayer()
        dot.backgroundColor = NSColor.systemBlue.cgColor
        signs.addSublayer(dot)
        dots[id] = dot
        if let end {
            let name = MapName(String(id.split(separator: ",")[0]), end, .spot)
            signs.addSublayer(name.layer)
            spotNames[id] = name
        }
        return line
    }

    // MARK: - Where the map is

    private var smallest: Double { max(bounds.width, 1) }
    private static let largest = 30_000.0

    /// Everything this Mac is talking to, or the whole world if that's more.
    private var everything: Camera {
        guard let shown, bounds.width > 0 else { return Camera(world: smallest) }
        let points = (shown.routes.values.flatMap(\.points) + [shown.home]).map(Self.unit)
        let xs = points.map(\.x), ys = points.map(\.y)
        let wide = max(xs.max()! - xs.min()!, 0.08), high = max(ys.max()! - ys.min()!, 0.05)
        return kept(Camera(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2,
                           world: min(bounds.width * 0.86 / wide, bounds.height * 0.75 / high)))
    }

    private func kept(_ c: Camera) -> Camera {
        var c = c
        c.world = min(max(c.world, smallest), Self.largest)
        let half = bounds.height / 2 / c.world
        c.y = half >= 0.5 ? 0.46 : min(max(c.y, half), 1 - half)
        return c
    }

    private func place() {
        guard bounds.width > 0, let shown else { return }
        camera = kept(camera)
        camera.x -= camera.x.rounded(.down)
        let scale = camera.world / Self.size, pixel = 1 / scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        func world(_ copy: Double) -> CATransform3D {
            CATransform3DScale(CATransform3DMakeTranslation(bounds.midX + (copy - camera.x) * camera.world, bounds.midY - camera.y * camera.world, 0), scale, scale, 1)
        }
        globe.transform = world(-1)
        let half = bounds.width / 2 / camera.world + 0.005
        let first = (camera.x - half - reach.upperBound).rounded(.up), last = (camera.x + half - reach.lowerBound).rounded(.down)
        traffic.isHidden = last < first
        traffic.instanceCount = max(1, Int(last - first) + 1)
        traffic.transform = world(first)
        borders.lineWidth = 0.6 * pixel
        roads.lineWidth = 0.8 * pixel
        for (id, line) in base { line.lineWidth = (shown.selected == id ? 1.7 : 1) * pixel }
        for l in light.values { l.setPixel(pixel) }

        house.position = screen(shown.home)
        for (id, dot) in dots { if let end = shown.routes[id]?.points.last { dot.position = screen(end) } }
        CATransaction.commit()
        placeNames(shown)
        moved()
    }

    /// Back to live drawing while the map moves; a picture once it rests.
    private func moved() {
        let now = [camera.x, camera.y, camera.world, bounds.width, bounds.height]
        guard now != pictured else { return }
        pictured = now
        showStill(nil)
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(takeStill), object: nil)
        perform(#selector(takeStill), with: nil, afterDelay: 0.3, inModes: [.common])
    }

    @objc private func takeStill() {
        let sharp = window?.backingScaleFactor ?? 2, scale = camera.world / Self.size
        guard flight == nil, let context = CGContext(
            data: nil, width: Int(bounds.width * sharp), height: Int(bounds.height * sharp), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.setFillColor(Self.water.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.translateBy(x: 0, y: Double(context.height))
        context.scaleBy(x: sharp, y: -sharp)
        context.translateBy(x: bounds.midX - camera.x * camera.world, y: bounds.midY - camera.y * camera.world)
        context.scaleBy(x: scale, y: scale)
        context.setLineJoin(.round)
        for copy in [-Self.size, 0, Self.size] {
            context.saveGState()
            context.translateBy(x: copy, y: 0)
            context.addPath(Self.outline.land)
            context.setFillColor(Self.land.cgColor)
            context.fillPath(using: .evenOdd)
            for line in [borders, roads] {
                guard let path = line.path, let color = line.strokeColor else { continue }
                context.addPath(path)
                context.setStrokeColor(color)
                context.setLineWidth(line.lineWidth)
                context.strokePath()
            }
            context.restoreGState()
        }
        showStill(context.makeImage())
    }

    private func showStill(_ picture: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        still.frame = bounds
        still.contents = picture
        still.isHidden = picture == nil
        for line in [land, borders, roads] { line.isHidden = picture != nil }
        CATransaction.commit()
    }

    private func screen(_ p: GeoPoint) -> CGPoint {
        let u = Self.unit(p)
        var x = u.x - camera.x
        x -= x.rounded()
        return CGPoint(x: bounds.midX + x * camera.world, y: bounds.midY + (u.y - camera.y) * camera.world)
    }

    /// Shows the names that fit, most important first, fading as they come and go.
    private func placeNames(_ shown: WorldCanvas) {
        var taken = [house.frame.insetBy(dx: -2, dy: -2)]
        let view = bounds.insetBy(dx: -40, dy: -10)
        let spots = shown.routes.sorted {
            (($0.key == shown.selected ? 1 : 0), $0.value.dot, $0.key) > (($1.key == shown.selected ? 1 : 0), $1.value.dot, $1.key)
        }
        for id in spots.map(\.key) { if let dot = dots[id] { taken.append(dot.frame) } }
        for (id, route) in spots { spotNames[id]?.drop = route.dot / 2 + 11 }
        for name in spots.compactMap({ spotNames[$0.key] }) + names {
            var fits = name.zooms.contains(camera.world)
            if fits {
                var at = screen(name.point)
                at.y += name.drop
                let frame = CGRect(x: at.x - name.size.width / 2, y: at.y - name.size.height / 2, width: name.size.width, height: name.size.height)
                fits = view.intersects(frame) && !taken.contains { $0.intersects(frame) }
                if fits { taken.append(frame) }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                name.layer.position = CGPoint(x: at.x.rounded(), y: at.y.rounded())
                CATransaction.commit()
            }
            name.layer.opacity = fits ? 1 : 0
        }
    }

    // MARK: - Moving it

    func showEverything() { movedByHand = false; fly(to: everything) }

    func zoom(by factor: Double) {
        movedByHand = true
        var to = flight?.to ?? camera
        to.world *= factor
        fly(to: kept(to))
    }

    private func zoom(by factor: Double, around point: CGPoint) {
        flight = nil
        movedByHand = true
        camera = zoomed(by: factor, around: point)
        place()
    }

    /// The place under the pointer stays under the pointer.
    private func zoomed(by factor: Double, around point: CGPoint) -> Camera {
        var to = camera
        to.world = min(max(camera.world * factor, smallest), Self.largest)
        to.x += (point.x - bounds.midX) * (1 / camera.world - 1 / to.world)
        to.y += (point.y - bounds.midY) * (1 / camera.world - 1 / to.world)
        return kept(to)
    }

    private func pan(_ dx: Double, _ dy: Double) {
        flight = nil
        movedByHand = true
        camera.x -= dx / camera.world
        camera.y -= dy / camera.world
        place()
    }

    private func fly(to: Camera) {
        guard shown?.reduceMotion == false, window != nil, camera.world > 0 else { camera = to; place(); return }
        var to = to
        to.x -= (to.x - camera.x).rounded()                 // the short way round
        flight = (camera, to, CACurrentMediaTime())
        if ticker == nil {
            ticker = displayLink(target: self, selector: #selector(tick))
            ticker?.add(to: .main, forMode: .common)
        }
    }

    @objc private func tick() {
        guard let flight else { ticker?.invalidate(); ticker = nil; return }
        let t = min(1, (CACurrentMediaTime() - flight.start) / 0.55)
        let ease = 1 - pow(1 - t, 3)
        let (a, b) = (flight.from, flight.to)
        camera = Camera(x: a.x + (b.x - a.x) * ease, y: a.y + (b.y - a.y) * ease, world: a.world * pow(b.world / a.world, ease))
        place()
        if t >= 1 { self.flight = nil }
    }

    /// Where the pointer is, counted from the top left.
    private func spot(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) {
            pan(event.scrollingDeltaX, event.scrollingDeltaY)
        } else {
            let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 120 : event.scrollingDeltaY / 8
            zoom(by: exp(min(max(step, -0.5), 0.5)), around: spot(event))
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, around: spot(event))
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        dragged = false
        grabbed = spot(event)
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            movedByHand = true
            fly(to: zoomed(by: 2, around: spot(event)))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let to = spot(event)
        guard dragged || hypot(to.x - grabbed.x, to.y - grabbed.y) > 3 else { return }
        dragged = true
        NSCursor.closedHand.set()
        pan(to.x - grabbed.x, to.y - grabbed.y)
        grabbed = to
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.arrow.set()
        guard !dragged, event.clickCount == 1 else { return }
        let at = spot(event)
        let near = dots.map { ($0.key, hypot($0.value.position.x - at.x, $0.value.position.y - at.y)) }.min { $0.1 < $1.1 }
        onSelect(near.flatMap { $0.1 < 16 ? $0.0 : nil })
    }
}

/// A name on the map, drawn once and then only moved.
@MainActor
private final class MapName {
    enum Kind { case spot, ocean, country, bigCity, city }

    let point: GeoPoint
    let layer = CALayer()
    let size: CGSize
    /// Shown while the world is this many points wide.
    let zooms: ClosedRange<Double>
    /// How far under its place it stands.
    var drop: CGFloat = 0

    init(_ text: String, _ point: GeoPoint, _ kind: Kind) {
        self.point = point
        let font: NSFont, color: NSColor, spacing: CGFloat
        switch kind {
        case .spot: (font, color, spacing) = (.systemFont(ofSize: 11, weight: .semibold), .white, 0)
        case .ocean:
            let italic = NSFontManager.shared.convert(.systemFont(ofSize: 11, weight: .medium), toHaveTrait: .italicFontMask)
            (font, color, spacing) = (italic, NSColor(srgbRed: 0.36, green: 0.5, blue: 0.66, alpha: 1), 0.8)
        case .country: (font, color, spacing) = (.systemFont(ofSize: 10.5, weight: .semibold), NSColor(white: 0.62, alpha: 1), 0.3)
        case .bigCity, .city: (font, color, spacing) = (.systemFont(ofSize: 10, weight: .regular), NSColor(white: 0.72, alpha: 1), 0)
        }
        zooms = switch kind {
        case .spot: 0...100_000
        case .ocean: 0...6_000
        case .country: 1_300...14_000
        case .bigCity: 2_200...100_000
        case .city: 4_500...100_000
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let halo = NSShadow()                                   // keeps it readable over lines
        halo.shadowColor = NSColor.black.withAlphaComponent(0.9)
        halo.shadowBlurRadius = 2
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .kern: spacing, .shadow: halo, .paragraphStyle: paragraph])
        let measured = string.size()
        let size = CGSize(width: measured.width.rounded(.up) + 8, height: measured.height.rounded(.up) + 4)
        self.size = size
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.contents = Self.image(size: size) { string.draw(in: $0.insetBy(dx: 2, dy: 2)) }
        layer.contentsScale = 2
        layer.opacity = 0
    }

    static func image(size: CGSize, _ draw: (CGRect) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: 2, y: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Most important first.
    static var all: [MapName] {
        let big: Set<String> = ["Mumbai", "Delhi", "Kolkata", "Chennai", "Singapore", "Tokyo", "Seoul", "Shanghai", "Beijing", "Hong Kong", "Sydney", "Dubai",
                                "Istanbul", "Moscow", "London", "Paris", "Frankfurt", "Madrid", "Cairo", "Lagos", "Nairobi", "Johannesburg", "New York", "Miami",
                                "Chicago", "Los Angeles", "San Francisco", "Seattle", "Dallas", "Toronto", "Mexico", "São Paulo", "Buenos Aires", "Lima", "Honolulu", "Jakarta"]
        let cities = SeaRoutes.cities
        return oceans.map { MapName($0.0, GeoPoint($0.1, $0.2), .ocean) } + countries.map { MapName($0.0, GeoPoint($0.1, $0.2), .country) }
            + cities.filter { big.contains($0.name) }.map { MapName($0.name, $0.point, .bigCity) }
            + cities.filter { !big.contains($0.name) }.map { MapName($0.name, $0.point, .city) }
    }

    private static let oceans: [(String, Double, Double)] = [
        ("North\nPacific Ocean", 24, -160), ("South\nPacific Ocean", -38, -128), ("North\nAtlantic Ocean", 31, -42), ("South\nAtlantic Ocean", -32, -14),
        ("Indian\nOcean", -26, 78), ("Arctic Ocean", 80.5, -10), ("Southern Ocean", -61, 95), ("Arabian\nSea", 12, 66), ("Bay of\nBengal", 12.6, 86.6),
        ("Philippine\nSea", 19, 132), ("Tasman\nSea", -37, 159.5), ("Caribbean Sea", 14.6, -74), ("Coral\nSea", -17, 155), ("Bering Sea", 57.5, -178),
    ]

    private static let countries: [(String, Double, Double)] = [
        ("United States", 39.5, -99), ("Canada", 58, -106), ("Brazil", -10, -53), ("Russia", 62, 97), ("China", 35.5, 102), ("India", 22, 79), ("Australia", -25, 134),
        ("Argentina", -36, -65.5), ("Mexico", 24.3, -103), ("Greenland", 73, -41), ("Kazakhstan", 48.3, 67), ("Mongolia", 46.5, 103.5), ("Saudi Arabia", 23.5, 45),
        ("Iran", 32.5, 54.5), ("Algeria", 28, 2.6), ("Libya", 27, 17.5), ("Egypt", 26.3, 29.3), ("Sudan", 15.5, 30), ("Nigeria", 9.6, 8), ("DR Congo", -3, 23.5),
        ("South Africa", -30.3, 23.5), ("Ethiopia", 8.4, 39.7), ("Kenya", 0.6, 38), ("Tanzania", -6.5, 34.8), ("Angola", -12.3, 17.5), ("Mali", 18, -2), ("Niger", 17.5, 9.5), ("Chad", 15, 18.7),
        ("Madagascar", -19.5, 46.6), ("Türkiye", 39, 35), ("Ukraine", 49, 31.5), ("Poland", 52.2, 19.3), ("Germany", 51, 10.2), ("France", 46.6, 2.4), ("Spain", 39.8, -3.6),
        ("Italy", 42.8, 12.6), ("United Kingdom", 53, -1.6), ("Sweden", 62.5, 15.5), ("Norway", 61.3, 9), ("Finland", 63.5, 26.5), ("Iceland", 65, -18.5), ("Pakistan", 29.5, 68.5),
        ("Afghanistan", 33.7, 65.8), ("Bangladesh", 24.2, 90), ("Myanmar", 21.3, 96), ("Thailand", 15.8, 101.3), ("Vietnam", 14, 108.3), ("Indonesia", -1.2, 113.5), ("Philippines", 12.6, 122.6),
        ("Japan", 36.6, 138.5), ("South Korea", 36.4, 128), ("Malaysia", 4.3, 102.2), ("Papua New Guinea", -6.6, 144.3), ("New Zealand", -42.5, 172), ("Colombia", 3.8, -73), ("Peru", -9.5, -75.3),
        ("Chile", -27, -70), ("Bolivia", -17, -64.7), ("Venezuela", 7.3, -65.8), ("Sri Lanka", 7.6, 80.8), ("Nepal", 28.3, 84), ("Oman", 20.8, 56.8), ("Iraq", 33, 43.5), ("Morocco", 31.8, -6.3),
    ]
}

/// Light travelling one way along one route: a hot, glowing middle on a thin
/// bright line that thins out to nothing on both sides.
private final class Light: CALayer {
    let route: String
    private let inbound: Bool
    private let seconds: Double
    private let began: CFTimeInterval
    private var strokes: [(line: CAShapeLayer, width: CGFloat)] = []
    private var lastTraffic = CACurrentMediaTime()

    /// Two lights per direction, half a trip apart.
    private static let count = 2
    /// Strokes of the line itself on top of each other, so the glow bends
    /// with it: a soft, tight halo, then the thin bright line, longest and
    /// faintest first. `half` is half the length, as a part of the route.
    private static let pieces: [(half: Double, width: CGFloat, alpha: CGFloat, white: CGFloat)] = [
        (0.062, 9.0, 0.05, 0), (0.052, 7.0, 0.07, 0), (0.042, 5.2, 0.11, 0), (0.032, 3.8, 0.18, 0),
        (0.170, 0.7, 0.16, 0.1), (0.140, 0.8, 0.18, 0.1), (0.112, 0.9, 0.20, 0.1), (0.086, 1.0, 0.24, 0.2),
        (0.062, 1.2, 0.30, 0.3), (0.042, 1.5, 0.40, 0.5), (0.025, 1.9, 0.55, 0.7), (0.012, 2.3, 0.85, 0.95),
    ]

    init(route: String, inbound: Bool, seconds: Double, scale: CGFloat) {
        self.route = route
        self.inbound = inbound
        self.seconds = seconds
        // Out and in pass each other instead of moving as one.
        began = CACurrentMediaTime() - (inbound ? seconds * 0.27 : 0)
        super.init()
        opacity = 0
        let tint = inbound ? NSColor(srgbRed: 0.25, green: 0.6, blue: 1, alpha: 1) : NSColor(srgbRed: 1, green: 0.58, blue: 0.14, alpha: 1)
        for i in 0..<Self.count {
            for piece in Self.pieces {
                let line = CAShapeLayer()
                line.fillColor = nil
                line.lineCap = .round
                line.lineJoin = .round
                line.strokeColor = tint.blended(withFraction: piece.white, of: .white)?.withAlphaComponent(piece.alpha).cgColor
                line.contentsScale = scale
                addSublayer(line)
                strokes.append((line, piece.width))
                run(line, half: piece.half, offset: Double(i) / Double(Self.count))
            }
        }
    }

    override init(layer: Any) {
        let other = layer as! Light
        route = other.route; inbound = other.inbound; seconds = other.seconds; began = other.began
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setScale(_ scale: CGFloat) { for (line, _) in strokes { line.contentsScale = scale } }

    /// Keeps the light equally thick at every zoom.
    func setPixel(_ pixel: CGFloat) { for (line, width) in strokes { line.lineWidth = width * pixel } }

    /// Faded out some time ago: safe to drop.
    var isSpent: Bool { CACurrentMediaTime() - lastTraffic > 6 }

    /// Traffic comes in bursts; stay lit through short gaps, then fade.
    func set(rate: Double) {
        let now = CACurrentMediaTime()
        if rate >= 1 { lastTraffic = now }
        let strength = min(1, max(0, log10(max(rate, 1)) / 7))            // 10 MB/s is full
        CATransaction.begin()
        CATransaction.setDisableActions(false)
        CATransaction.setAnimationDuration(1.2)
        CATransaction.setAnimationTimingFunction(.init(name: .easeInEaseOut))
        if rate >= 1 {
            opacity = Float(0.65 + 0.35 * strength)
        } else if now - lastTraffic > 4 {
            opacity = 0
        }
        CATransaction.commit()
    }

    /// Puts the light on its line.
    func follow(_ points: [CGPoint]) {
        let path = CGMutablePath()
        path.addLines(between: inbound ? points.reversed() : points)
        for (line, _) in strokes { line.path = path }
    }

    /// Sets off slowly, is fastest halfway, and glides in slowly; it grows
    /// out of the start and is drawn into the end.
    private func run(_ line: CAShapeLayer, half: Double, offset: Double) {
        var starts: [Double] = [], ends: [Double] = [], times: [NSNumber] = []
        for step in 0...80 {
            let t = Double(step) / 80
            let at = t * t * t * (t * (6 * t - 15) + 10)
            let reach = half * min(1, at / 0.12, (1 - at) / 0.12)
            starts.append(max(0, at - reach))
            ends.append(min(1, at + reach))
            times.append(NSNumber(value: t))
        }
        let start = CAKeyframeAnimation(keyPath: "strokeStart"), end = CAKeyframeAnimation(keyPath: "strokeEnd")
        start.values = starts
        end.values = ends
        for a in [start, end] { a.keyTimes = times }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.15, 0.85, 1]
        for (key, a) in [("start", start), ("end", end), ("fade", fade)] {
            repeatForever(a, offset: offset)
            line.add(a, forKey: key)
        }
    }

    private func repeatForever(_ a: CAAnimation, offset: Double) {
        a.duration = seconds
        a.repeatCount = .infinity
        a.beginTime = began - offset * seconds
        a.isRemovedOnCompletion = false
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    }
}
