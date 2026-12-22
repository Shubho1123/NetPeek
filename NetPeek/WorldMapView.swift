import CoreLocation
import NetPeekCore
import Observation
import SwiftUI

/// Looks up the rough location (city/country) of the servers apps talk to.
///
/// Privacy: off until the user turns it on. Only the *server* addresses are
/// sent (never this Mac's address or anything about the user), to ipwho.is,
/// over HTTPS; results are cached on disk so each server is looked up once.
@MainActor
@Observable
final class GeoLocator {
    struct Place: Codable, Equatable {
        let country: String
        let city: String
        let latitude: Double
        let longitude: Double
    }

    private(set) var places: [String: Place] = [:]   // ip → place
    private var failed: Set<String> = []
    private var inFlight: Set<String> = []
    private let cacheURL: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NetPeek", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cacheURL = dir.appendingPathComponent("geo-cache.json")
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode([String: Place].self, from: data) {
            places = cached
        }
    }

    /// Look up any addresses not seen before (a few at a time).
    func locate(_ addresses: [String]) async {
        let todo = addresses.filter {
            Self.isPublic($0) && places[$0] == nil && !failed.contains($0) && !inFlight.contains($0)
        }.prefix(8)
        guard !todo.isEmpty else { return }
        inFlight.formUnion(todo)
        await withTaskGroup(of: (String, Place?).self) { group in
            for ip in todo {
                group.addTask { (ip, await Self.fetch(ip)) }
            }
            for await (ip, place) in group {
                inFlight.remove(ip)
                if let place { places[ip] = place } else { failed.insert(ip) }
            }
        }
        if let data = try? JSONEncoder().encode(places) { try? data.write(to: cacheURL, options: .atomic) }
    }

    private nonisolated static func fetch(_ ip: String) async -> Place? {
        guard let url = URL(string: "https://ipwho.is/\(ip)?fields=success,country,city,latitude,longitude") else { return nil }
        struct Reply: Decodable { let success: Bool; let country: String?; let city: String?; let latitude: Double?; let longitude: Double? }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let r = try? JSONDecoder().decode(Reply.self, from: data), r.success,
              let lat = r.latitude, let lon = r.longitude else { return nil }
        return Place(country: r.country ?? "", city: r.city ?? "", latitude: lat, longitude: lon)
    }

    /// Skip private, loopback and link-local addresses — they have no location.
    nonisolated static func isPublic(_ ip: String) -> Bool {
        if ip.contains(":") {
            let l = ip.lowercased()
            return !(l == "::1" || l.hasPrefix("fe80") || l.hasPrefix("fc") || l.hasPrefix("fd") || l.hasPrefix("::ffff:10.") || l.hasPrefix("::ffff:192.168."))
        }
        let o = ip.split(separator: ".").compactMap { Int($0) }
        guard o.count == 4 else { return false }
        switch (o[0], o[1]) {
        case (10, _), (127, _), (0, _), (169, 254), (192, 168): return false
        case (172, 16...31), (100, 64...127): return false
        case (224...255, _): return false
        default: return true
        }
    }
}

/// Where this Mac is. Starts with the main city of its time zone (no
/// permission needed); exact only if the user asks. Never leaves the Mac.
@MainActor
@Observable
final class HomeLocation: NSObject, CLLocationManagerDelegate {
    private(set) var point: GeoPoint
    private(set) var isExact = false
    private(set) var denied = false
    @ObservationIgnored private let manager = CLLocationManager()

    override init() {
        point = Self.timeZoneCity() ?? GeoPoint(0, Double(TimeZone.current.secondsFromGMT()) / 240)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        if manager.authorizationStatus == .authorizedAlways { manager.requestLocation() }
    }

    func askForExact() {
        if [.denied, .restricted].contains(manager.authorizationStatus) { denied = true; return }
        manager.requestWhenInUseAuthorization()
        manager.requestLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            if status == .authorizedAlways { self.manager.requestLocation() }
            denied = status == .denied
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate else { return }
        MainActor.assumeIsolated { point = GeoPoint(c.latitude, c.longitude); isExact = true }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    /// macOS lists a coordinate for every time zone, e.g. "+2232+08822".
    private static func timeZoneCity() -> GeoPoint? {
        guard let text = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else { return nil }
        let names = [TimeZone.current.identifier, TimeZone.current.identifier == "Asia/Calcutta" ? "Asia/Kolkata" : ""]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: "\t")
            guard f.count >= 3, names.contains(String(f[2])),
                  let split = f[1].dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }),
                  let lat = degrees(f[1][..<split], digits: 2), let lon = degrees(f[1][split...], digits: 3) else { continue }
            return GeoPoint(lat, lon)
        }
        return nil
    }

    private static func degrees(_ text: Substring, digits: Int) -> Double? {
        let number = text.dropFirst()
        guard let whole = Double(number.prefix(digits)), let minutes = Double(number.dropFirst(digits).prefix(2)) else { return nil }
        return (whole + minutes / 60) * (text.first == "-" ? -1 : 1)
    }
}

/// The world map screen: this Mac, the cities it's talking to right now, and
/// the data travelling between them along the big undersea cables.
struct WorldMapView: View {
    let model: AppModel
    @AppStorage("geoLookupEnabled") private var enabled = false
    @State private var geo = GeoLocator()
    @State private var home = HomeLocation()
    @State private var selected: String?
    @State private var remote = WorldCanvas.Remote()
    @State private var routes: [String: [GeoPoint]] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Spot: Identifiable {
        let id: String            // "city, country"
        let place: GeoLocator.Place
        var bytes: UInt64 = 0
        var down = 0.0
        var up = 0.0
        var apps: Set<String> = []
        var point: GeoPoint { GeoPoint(place.latitude, place.longitude) }
    }

    private var spots: [Spot] {
        var byCity: [String: Spot] = [:]
        for c in model.liveConnections {
            guard let place = geo.places[c.remoteAddress] else { continue }
            let key = place.city.isEmpty ? place.country : "\(place.city), \(place.country)"
            var spot = byCity[key] ?? Spot(id: key, place: place)
            spot.bytes &+= c.totalBytes
            spot.down += c.rxRate
            spot.up += c.txRate
            spot.apps.insert(model.appName(pid: c.pid))
            byCity[key] = spot
        }
        return byCity.values.sorted { ($0.bytes, $0.id) > ($1.bytes, $1.id) }
    }

    var body: some View {
        Group {
            if enabled { content } else { optIn }
        }
        .background(.background)
    }

    private var optIn: some View {
        ContentUnavailableView {
            Label("Watch your data travel the world", systemImage: "globe.europe.africa")
        } description: {
            Text("NetPeek can show the city and country of the servers your apps talk to. To do this it sends those server addresses (never your own) to ipwho.is. Results are saved so each server is only looked up once.")
                .frame(maxWidth: 420)
        } actions: {
            Button("Turn On") { enabled = true }
                .buttonStyle(.borderedProminent)
        }
    }

    private var content: some View {
        let spots = self.spots
        return HSplitView {
            map(spots).frame(minWidth: 420)
            list(spots).frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
        }
        .task(id: model.liveConnections.map(\.remoteAddress)) {
            await geo.locate(Array(Set(model.liveConnections.map(\.remoteAddress))))
        }
        .toolbar {
            ToolbarItem {
                Button("Turn Off") { enabled = false }
                    .help("Stop looking up server locations")
            }
        }
    }

    // MARK: - Map

    private func map(_ spots: [Spot]) -> some View {
        let maxBytes = max(1, spots.map(\.bytes).max() ?? 1)
        var shown: [String: WorldCanvas.Route] = [:]
        for spot in spots {
            guard let route = routes[spot.id] else { continue }
            shown[spot.id] = .init(points: route, kilometres: SeaRoutes.length(route), down: spot.down, up: spot.up,
                                   dot: 9 + 11 * sqrt(Double(spot.bytes) / Double(maxBytes)))
        }
        return WorldCanvas(routes: shown, home: home.point, reduceMotion: reduceMotion, remote: remote, selected: $selected)
            .onChange(of: spots.map(\.id), initial: true) { plan(spots) }
            .onChange(of: home.point) { routes = [:]; plan(spots) }
            .overlay(alignment: .bottomLeading) { legend }
            .overlay(alignment: .bottomTrailing) { controls }
            .environment(\.colorScheme, .dark)             // light shows on dark
    }

    private func plan(_ spots: [Spot]) {
        for spot in spots where routes[spot.id] == nil { routes[spot.id] = SeaRoutes.route(from: home.point, to: spot.point) }
        let live = Set(spots.map(\.id))
        routes = routes.filter { live.contains($0.key) }
    }

    /// Like the ones in Apple Maps.
    private var controls: some View {
        VStack(spacing: Theme.Space.s) {
            Button { remote.showEverything() } label: { Image(systemName: "globe").frame(width: 30, height: 30).contentShape(.rect) }
                .help("Show all my connections").accessibilityLabel("Show all my connections")
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            VStack(spacing: 0) {
                Button { remote.zoom(by: 1.8) } label: { Image(systemName: "plus").frame(width: 30, height: 30).contentShape(.rect) }
                    .help("Zoom in").accessibilityLabel("Zoom in")
                Divider().frame(width: 20)
                Button { remote.zoom(by: 1 / 1.8) } label: { Image(systemName: "minus").frame(width: 30, height: 30).contentShape(.rect) }
                    .help("Zoom out").accessibilityLabel("Zoom out")
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .font(.system(size: 13, weight: .medium))
        .buttonStyle(.plain)
        .padding(Theme.Space.m)
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.Space.m) {
                Label("Coming in", systemImage: "circle.fill").foregroundStyle(Theme.download)
                Label("Going out", systemImage: "circle.fill").foregroundStyle(Theme.upload)
            }
            .font(Theme.Typo.label)
            Text("Faint lines: the main internet roads. Routes are estimated.").font(Theme.Typo.caption).foregroundStyle(.secondary)
            if home.denied {
                Text("Location is off for NetPeek in System Settings › Privacy & Security.").font(Theme.Typo.caption).foregroundStyle(.secondary)
            } else if !home.isExact {
                Button("Use my exact location") { home.askForExact() }.controlSize(.small)
                    .help("The house is at your time zone's main city. Your location stays on this Mac.")
            }
        }
        .padding(Theme.Space.s)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(Theme.Space.m)
    }

    // MARK: - List

    private func list(_ spots: [Spot]) -> some View {
        List(spots, selection: $selected) { spot in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(spot.id).font(Theme.Typo.body.weight(.medium)).lineLimit(1)
                    Spacer()
                    Text(RateFormatting.bytes(spot.bytes)).font(Theme.Typo.label.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: Theme.Space.s) {
                    if let route = routes[spot.id] {
                        Text("\(Int(SeaRoutes.length(route)).formatted()) km")
                    }
                    if spot.down >= 1 { Text("↓ \(RateFormatting.rate(spot.down, units: .bytes))").foregroundStyle(Theme.download) }
                    if spot.up >= 1 { Text("↑ \(RateFormatting.rate(spot.up, units: .bytes))").foregroundStyle(Theme.upload) }
                }
                .font(Theme.Typo.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(spot.apps.sorted().joined(separator: ", "))
                    .font(Theme.Typo.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .padding(.vertical, 2)
            .tag(spot.id)
        }
        .overlay {
            if spots.isEmpty {
                ContentUnavailableView("Finding locations…", systemImage: "globe",
                                       description: Text("Live connections appear here as they're located."))
            }
        }
    }
}
