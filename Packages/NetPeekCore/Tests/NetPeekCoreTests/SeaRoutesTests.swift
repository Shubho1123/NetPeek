import Testing
@testable import NetPeekCore

@Suite("Sea routes")
struct SeaRoutesTests {
    private let kolkata = GeoPoint(22.5, 88.3)
    private func names(_ a: GeoPoint, _ b: GeoPoint) -> [String] {
        SeaRoutes.stops(from: a, to: b).compactMap { p in SeaRoutes.nodes.first { $0.value == p }?.key }
    }

    @Test("every place on the network is reachable")
    func connected() {
        var seen: Set<String> = ["Mumbai"], todo = ["Mumbai"]
        while let n = todo.popLast() { for (m, _) in SeaRoutes.graph[n] ?? [] where seen.insert(m).inserted { todo.append(m) } }
        #expect(seen == Set(SeaRoutes.nodes.keys))
    }

    @Test("data takes the well-known ways round")
    func ways() {
        #expect(names(kolkata, GeoPoint(50.1, 8.7)).contains("bab"))                    // to Germany: Red Sea
        #expect(names(kolkata, GeoPoint(1.3, 103.8)).contains("malacca"))               // to Singapore
        #expect(names(GeoPoint(35.6, 139.8), GeoPoint(37.4, -122.0)).contains("jupiterMid"))   // Japan to California, straight over
        #expect(names(GeoPoint(51.5, -0.1), GeoPoint(39.0, -77.5)).contains("atlanticMid"))
        #expect(SeaRoutes.route(from: kolkata, to: GeoPoint(28.6, 77.2)).count == 2)    // Delhi: over land, near enough not to matter
    }

    @Test("roads that meet on the network meet on the map")
    func roadsMeet() {
        let drawn = Set(SeaRoutes.roads.joined().map { GeoPoint($0.latitude, $0.longitude - 360 * (($0.longitude + 180) / 360).rounded(.down)) })
        #expect(SeaRoutes.nodes.values.filter { n in !drawn.contains { abs($0.latitude - n.latitude) < 1e-6 && abs($0.longitude - n.longitude) < 1e-6 } }.isEmpty)
        #expect(SeaRoutes.cities.contains { $0.name == "New York" })
    }

    @Test("lines never jump across the map edge")
    func noJumps() {
        let route = SeaRoutes.route(from: kolkata, to: GeoPoint(37.4, -122.0))
        for (p, q) in zip(route, route.dropFirst()) { #expect(abs(p.longitude - q.longitude) < 90) }
        #expect(SeaRoutes.length(route) > 12_000)
    }
}
