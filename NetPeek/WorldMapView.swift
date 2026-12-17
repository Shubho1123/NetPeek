import MapKit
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

/// The world map screen: one dot per city the Mac is talking to right now,
/// sized by traffic, with the apps behind it.
struct WorldMapView: View {
    let model: AppModel
    @AppStorage("geoLookupEnabled") private var enabled = false
    @State private var geo = GeoLocator()
    @State private var selected: String?

    private struct Spot: Identifiable {
        let id: String            // "city, country"
        let place: GeoLocator.Place
        var bytes: UInt64
        var rate: Double
        var apps: Set<String>
        var hosts: Set<String>
    }

    private var spots: [Spot] {
        var byCity: [String: Spot] = [:]
        for c in model.liveConnections {
            guard let place = geo.places[c.remoteAddress] else { continue }
            let key = place.city.isEmpty ? place.country : "\(place.city), \(place.country)"
            var spot = byCity[key] ?? Spot(id: key, place: place, bytes: 0, rate: 0, apps: [], hosts: [])
            spot.bytes &+= c.totalBytes
            spot.rate += c.totalRate
            spot.apps.insert(model.appName(pid: c.pid))
            spot.hosts.insert(c.displayHost)
            byCity[key] = spot
        }
        return byCity.values.sorted { $0.bytes > $1.bytes }
    }

    var body: some View {
        Group {
            if enabled { content } else { optIn }
        }
        .background(.background)
    }

    private var optIn: some View {
        ContentUnavailableView {
            Label("See where your apps connect", systemImage: "globe.europe.africa")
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
        let maxBytes = max(1, spots.map(\.bytes).max() ?? 1)
        return HSplitView {
            Map(selection: $selected) {
                ForEach(spots) { spot in
                    Annotation(spot.id, coordinate: .init(latitude: spot.place.latitude, longitude: spot.place.longitude)) {
                        Circle()
                            .fill(Theme.download.opacity(0.75))
                            .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
                            .frame(width: dot(spot.bytes, max: maxBytes), height: dot(spot.bytes, max: maxBytes))
                            .shadow(color: Theme.download.opacity(0.5), radius: spot.rate > 1000 ? 6 : 0)
                    }
                    .tag(spot.id)
                }
            }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .frame(minWidth: 420)

            List(spots, selection: $selected) { spot in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(spot.id).font(Theme.Typo.body.weight(.medium)).lineLimit(1)
                        Spacer()
                        Text(RateFormatting.bytes(spot.bytes)).font(Theme.Typo.label.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(spot.apps.sorted().joined(separator: ", "))
                        .font(Theme.Typo.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(.vertical, 2)
                .tag(spot.id)
            }
            .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)
            .overlay {
                if spots.isEmpty {
                    ContentUnavailableView("Finding locations…", systemImage: "globe",
                                           description: Text("Live connections appear here as they're located."))
                }
            }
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

    private func dot(_ bytes: UInt64, max: UInt64) -> CGFloat {
        10 + 22 * CGFloat(sqrt(Double(bytes) / Double(max)))
    }
}
