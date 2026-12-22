import Foundation

public struct GeoPoint: Sendable, Hashable, Codable {
    public let latitude: Double
    public let longitude: Double
    public init(_ latitude: Double, _ longitude: Double) { self.latitude = latitude; self.longitude = longitude }

    /// Kilometres along the Earth's surface.
    public func distance(to b: GeoPoint) -> Double {
        let r = Double.pi / 180
        let dLat = (b.latitude - latitude) * r, dLon = (b.longitude - longitude) * r
        let h = pow(sin(dLat / 2), 2) + cos(latitude * r) * cos(b.latitude * r) * pow(sin(dLon / 2), 2)
        return 2 * 6371 * asin(min(1, sqrt(h)))
    }
}

/// The likely way data travels between two places: over land when they're
/// close, else along the paths of the big undersea cables. An estimate — the
/// real path of a packet can't be seen from here.
public enum SeaRoutes {
    /// Places nearer than this are joined over land.
    static let overland = 1500.0

    /// Points from `a` to `b`. Longitudes run on past ±180 instead of jumping.
    public static func route(from a: GeoPoint, to b: GeoPoint) -> [GeoPoint] {
        smooth(unwrap(stops(from: a, to: b)))
    }

    public static func length(_ points: [GeoPoint]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }

    /// Every road in the network, as lines to draw.
    public static let roads: [[GeoPoint]] = (paths + slowPaths).map { smooth(unwrap($0.map { nodes[$0]! })) }

    /// The places where the roads meet, by name.
    public static let cities: [(name: String, point: GeoPoint)] = nodes.filter { $0.key.first!.isUppercase && !["Oregon", "Virginia"].contains($0.key) }
        .map { (spelled[$0.key] ?? spaced($0.key), $0.value) }.sorted { $0.0 < $1.0 }

    private static let spelled = [
        "Rio": "Rio de Janeiro", "SaoPaulo": "São Paulo", "Bogota": "Bogotá", "StJohns": "St. John’s", "CoxsBazar": "Cox’s Bazar", "Xian": "Xi’an",
        "DarEsSalaam": "Dar es Salaam", "Brasilia": "Brasília", "Tromso": "Tromsø", "Torshavn": "Tórshavn", "Reykjavik": "Reykjavík",
    ]

    /// "NewYork" → "New York"
    private static func spaced(_ name: String) -> String {
        name.reduce(into: "") { out, c in
            if c.isUppercase, !out.isEmpty { out.append(" ") }
            out.append(c)
        }
    }

    static func stops(from a: GeoPoint, to b: GeoPoint) -> [GeoPoint] {
        if a.distance(to: b) < overland { return [a, b] }
        // Shortest way through the network (Dijkstra; it's tiny). Reaching the
        // network counts double, so nobody "walks" across an ocean.
        var cost: [String: Double] = [:], previous: [String: String] = [:], done: Set<String> = []
        for (name, km) in nearest(a) { cost[name] = km * 2 }
        let ends = Dictionary(uniqueKeysWithValues: nearest(b))
        var best = (total: Double.infinity, end: "")
        while let (name, here) = cost.filter({ !done.contains($0.key) }).min(by: { $0.value < $1.value }), here < best.total {
            done.insert(name)
            if let km = ends[name], here + km * 2 < best.total { best = (here + km * 2, name) }
            for (next, km) in graph[name] ?? [] where here + km < cost[next] ?? .infinity {
                cost[next] = here + km
                previous[next] = name
            }
        }
        var path: [GeoPoint] = []
        var at: String? = best.end
        while let name = at, let point = nodes[name] { path.append(point); at = previous[name] }
        return [a] + path.reversed() + [b]
    }

    /// The closest places on land where data can join the network.
    private static func nearest(_ p: GeoPoint) -> [(String, Double)] {
        nodes.filter { $0.key.first!.isUppercase }.map { ($0.key, $0.value.distance(to: p)) }.sorted { $0.1 < $1.1 }.prefix(3).map { $0 }
    }

    private static func unwrap(_ points: [GeoPoint]) -> [GeoPoint] {
        var out: [GeoPoint] = []
        for p in points {
            var lon = p.longitude
            if let last = out.last?.longitude {
                while lon - last > 180 { lon -= 360 }
                while lon - last < -180 { lon += 360 }
            }
            out.append(GeoPoint(p.latitude, lon))
        }
        return out
    }

    /// A soft curve through every point (centripetal Catmull-Rom), so roads
    /// that meet still meet.
    private static func smooth(_ points: [GeoPoint]) -> [GeoPoint] {
        guard points.count > 2 else { return points }
        func beyond(_ p: GeoPoint, _ q: GeoPoint) -> GeoPoint { GeoPoint(2 * p.latitude - q.latitude, 2 * p.longitude - q.longitude) }
        func mix(_ p: GeoPoint, _ q: GeoPoint, _ from: Double, _ to: Double, _ t: Double) -> GeoPoint {
            let f = (t - from) / (to - from)
            return GeoPoint(p.latitude + (q.latitude - p.latitude) * f, p.longitude + (q.longitude - p.longitude) * f)
        }
        func gap(_ p: GeoPoint, _ q: GeoPoint) -> Double {
            max(sqrt(hypot(p.latitude - q.latitude, p.longitude - q.longitude)), 0.001)
        }
        let all = [beyond(points[0], points[1])] + points + [beyond(points[points.count - 1], points[points.count - 2])]
        var out = [points[0]]
        for i in 1..<(all.count - 2) {
            let (a, b, c, d) = (all[i - 1], all[i], all[i + 1], all[i + 2])
            let t1 = gap(a, b), t2 = t1 + gap(b, c), t3 = t2 + gap(c, d)
            for step in 1...7 {
                let t = t1 + (t2 - t1) * Double(step) / 8
                let ab = mix(a, b, 0, t1, t), bc = mix(b, c, t1, t2, t), cd = mix(c, d, t2, t3, t)
                out.append(mix(mix(ab, bc, 0, t2, t), mix(bc, cd, t1, t3, t), t1, t2, t))
            }
            out.append(c)
        }
        return out
    }

    // MARK: - The network

    /// Capitalised: cities and landing points. Lowercase: bends at sea.
    static let nodes: [String: GeoPoint] = [
        // South Asia
        "Mumbai": .init(19.0, 72.8), "Kochi": .init(9.9, 76.2), "Chennai": .init(13.1, 80.3), "Delhi": .init(28.6, 77.2),
        "Kolkata": .init(22.5, 88.3), "Digha": .init(21.6, 87.6), "CoxsBazar": .init(21.4, 91.9), "Colombo": .init(6.9, 79.8), "Karachi": .init(24.8, 66.9),
        "konkan": .init(14.0, 72.6), "comorin": .init(7.3, 77.4), "dondra": .init(5.2, 80.6), "lankaEast": .init(8.0, 82.6),
        "bengal": .init(16.5, 88.5), "bengalSouth": .init(8.5, 90.3), "aceh": .init(6.3, 94.6), "malaccaNorth": .init(5.4, 98.0),
        "malacca": .init(3.4, 100.3), "malaccaSouth": .init(1.8, 102.4),
        // Middle East and the Red Sea
        "Fujairah": .init(25.1, 56.4), "Muscat": .init(23.6, 58.6), "Djibouti": .init(11.6, 43.2), "Jeddah": .init(21.5, 39.1),
        "Suez": .init(29.9, 32.5), "Alexandria": .init(31.2, 29.9), "TelAviv": .init(32.0, 34.8),
        "oman": .init(22.6, 60.5), "masirah": .init(18.0, 59.6), "arabian": .init(14.6, 56.0), "aden": .init(12.4, 47.5),
        "bab": .init(12.6, 43.3), "redSouth": .init(15.5, 41.4), "redMid": .init(20.5, 38.2), "redNorth": .init(25.0, 35.9), "sinai": .init(27.7, 34.0),
        // Mediterranean and Europe
        "Athens": .init(37.9, 23.7), "Palermo": .init(38.2, 13.3), "Marseille": .init(43.3, 5.3), "Lisbon": .init(38.7, -9.2), "Madrid": .init(40.4, -3.7),
        "Milan": .init(45.5, 9.2), "Paris": .init(48.9, 2.3), "Frankfurt": .init(50.1, 8.7), "Amsterdam": .init(52.4, 4.6), "London": .init(51.5, -0.1),
        "Bude": .init(50.8, -4.6), "Dublin": .init(53.3, -6.2), "Copenhagen": .init(55.6, 12.5), "Stockholm": .init(59.3, 18.1),
        "Helsinki": .init(60.2, 24.9), "Warsaw": .init(52.2, 21.0), "Vienna": .init(48.2, 16.4), "Istanbul": .init(41.0, 28.9), "Moscow": .init(55.8, 37.6),
        "levant": .init(33.0, 28.5), "crete": .init(34.2, 23.6), "ionian": .init(35.9, 16.8), "sicily": .init(37.3, 11.6),
        "sardinia": .init(38.3, 7.6), "provence": .init(41.2, 6.3), "algiers": .init(37.6, 1.2), "alboran": .init(36.1, -2.8),
        "gibraltar": .init(35.95, -5.7), "cadiz": .init(36.3, -8.6), "finisterre": .init(43.8, -10.6), "ushant": .init(48.6, -6.6),
        // Atlantic
        "NewYork": .init(40.6, -73.9), "Virginia": .init(36.8, -76.0), "Miami": .init(25.8, -80.2), "Fortaleza": .init(-3.7, -38.5),
        "Rio": .init(-22.9, -43.2), "SaoPaulo": .init(-23.6, -46.6), "BuenosAires": .init(-34.6, -58.4), "Dakar": .init(14.7, -17.4), "Lagos": .init(6.5, 3.4),
        "irishSea": .init(50.4, -11.0), "atlanticMid": .init(48.5, -30.0), "grandBanks": .init(43.3, -50.0), "georges": .init(40.0, -66.5),
        "atlanticSouthEast": .init(37.0, -26.0), "atlanticWest": .init(36.4, -56.0), "carolina": .init(31.5, -78.0), "bahamas": .init(27.4, -77.0),
        "antilles": .init(21.5, -66.5), "barbados": .init(13.0, -55.5), "amazon": .init(4.5, -46.0), "recife": .init(-7.0, -33.9),
        "bahia": .init(-15.0, -37.5), "caboFrio": .init(-23.7, -40.8), "santaCatarina": .init(-29.0, -47.3), "plata": .init(-35.8, -54.0),
        "equator": .init(4.0, -27.0), "sahara": .init(22.0, -18.6), "canaries": .init(30.5, -12.6), "liberia": .init(5.8, -13.0), "ghana": .init(3.6, -5.0),
        // Africa
        "CapeTown": .init(-33.9, 18.4), "Johannesburg": .init(-26.2, 28.0), "Durban": .init(-29.9, 31.0), "Mombasa": .init(-4.0, 39.7),
        "gabon": .init(-4.0, 7.0), "namibia": .init(-22.0, 10.0), "agulhas": .init(-36.0, 20.0), "mozambique": .init(-25.6, 36.5),
        "mozambiqueNorth": .init(-16.5, 41.4), "somalia": .init(2.0, 48.0), "guardafui": .init(9.5, 52.4), "socotra": .init(13.6, 51.2),
        // East and South-East Asia
        "Singapore": .init(1.3, 103.8), "Jakarta": .init(-6.2, 106.8), "KualaLumpur": .init(3.1, 101.7), "Bangkok": .init(13.8, 100.5), "HongKong": .init(22.3, 114.2),
        "Taipei": .init(25.1, 121.6), "Manila": .init(14.6, 121.0), "Shanghai": .init(31.0, 121.8), "Beijing": .init(39.9, 116.4),
        "Busan": .init(35.1, 129.1), "Seoul": .init(37.6, 127.0), "Tokyo": .init(35.6, 139.8), "Osaka": .init(34.6, 135.5),
        "singaporeEast": .init(1.5, 104.7), "southChinaSouth": .init(5.0, 106.6), "southChina": .init(10.0, 110.5), "paracel": .init(17.0, 113.2),
        "pearl": .init(21.3, 115.5), "luzonWest": .init(16.5, 119.2), "luzonStrait": .init(21.2, 120.8), "taiwanEast": .init(23.6, 122.6),
        "eastChina": .init(29.0, 125.5), "tsushima": .init(33.2, 127.8), "kyushu": .init(29.8, 132.0), "nankai": .init(33.0, 137.0), "boso": .init(34.6, 140.4),
        "gaspar": .init(-2.6, 107.1), "sunda": .init(-6.8, 104.6), "christmas": .init(-11.0, 105.2),
        // Australia and the Pacific
        "Perth": .init(-32.0, 115.8), "Melbourne": .init(-37.8, 145.0), "Sydney": .init(-33.9, 151.2), "Auckland": .init(-36.8, 174.8),
        "Guam": .init(13.4, 144.7), "Honolulu": .init(21.3, -157.9), "LosAngeles": .init(34.0, -118.3), "SanFrancisco": .init(37.4, -122.0), "Oregon": .init(45.2, -123.9), "Seattle": .init(47.6, -122.3),
        "exmouth": .init(-22.0, 111.5), "leeuwin": .init(-36.0, 114.3), "bight": .init(-39.0, 130.0), "bass": .init(-39.7, 145.6), "gippsland": .init(-38.3, 150.2),
        "tasman": .init(-34.2, 162.0), "northCape": .init(-33.8, 173.2), "fiji": .init(-20.0, -177.0), "tokelau": .init(-4.0, -168.0),
        "philippineSea": .init(17.8, 131.0), "marianas": .init(24.0, 143.0), "wake": .init(18.0, 170.0), "hawaiiEast": .init(28.0, -138.0),
        "pacificEast": .init(39.5, -138.0), "pacificNorthEast": .init(47.0, -145.0), "pacificNorth": .init(47.0, -172.0), "pacificNorthWest": .init(42.5, 165.0), "sanriku": .init(37.0, 146.0),
        // The Americas
        "Denver": .init(39.7, -105.0), "Chicago": .init(41.9, -87.6), "Dallas": .init(32.8, -96.8), "Toronto": .init(43.7, -79.4), "Mexico": .init(19.4, -99.1),
        "Panama": .init(9.0, -79.5), "Lima": .init(-12.1, -77.0), "Santiago": .init(-33.4, -70.7), "Bogota": .init(4.7, -74.1),
        "baja": .init(24.0, -114.5), "acapulco": .init(14.5, -100.5), "costaRica": .init(6.5, -84.0), "ecuador": .init(-2.0, -82.5), "nazca": .init(-20.0, -73.5),
        "caribbean": .init(16.0, -80.5), "yucatan": .init(21.7, -85.4), "florida": .init(24.1, -82.0),
        // More of the North Atlantic, Nordics and Arctic
        "Boston": .init(42.3, -71.0), "Halifax": .init(44.6, -63.5), "StJohns": .init(47.6, -52.7), "Montreal": .init(45.5, -73.6), "Nuuk": .init(64.2, -51.7), "Reykjavik": .init(64.1, -21.9), "Torshavn": .init(62.0, -6.8), "Aberdeen": .init(57.1, -2.1),
        "Cork": .init(51.8, -8.3), "Galway": .init(53.3, -9.1), "Nantes": .init(47.2, -2.0), "Bilbao": .init(43.4, -3.0), "Bergen": .init(60.4, 5.3), "Tromso": .init(69.6, 18.9), "Longyearbyen": .init(78.2, 15.6), "Esbjerg": .init(55.5, 8.4), "Newcastle": .init(55.0, -1.4), "Gdansk": .init(54.4, 18.7), "Rostock": .init(54.1, 12.1), "Oslo": .init(59.9, 10.7),
        "Bermuda": .init(32.3, -64.8), "PontaDelgada": .init(37.7, -25.6), "Funchal": .init(32.6, -16.9),
        "capeCod": .init(41.5, -67.5), "scotian": .init(43.3, -62.0), "flemish": .init(46.0, -45.0), "mareaWest": .init(38.2, -62.0), "mareaMid": .init(41.5, -38.0), "mareaEast": .init(44.6, -15.0), "biscay": .init(46.3, -9.0), "northMid": .init(52.5, -30.0), "rockall": .init(55.3, -14.5), "hebrides": .init(59.0, -9.0), "fairIsle": .init(59.6, -2.3), "skagerrak": .init(57.7, 7.0), "northSea": .init(57.0, 3.0), "donegal": .init(55.8, -9.5), "celtic": .init(50.9, -9.3),
        "labrador": .init(54.0, -51.5), "davis": .init(62.0, -53.5), "farewell": .init(58.3, -44.0), "irminger": .init(61.0, -31.0), "icelandSouth": .init(62.9, -21.5), "faroeWest": .init(61.6, -12.0), "norwegian": .init(64.0, 6.0), "lofoten": .init(67.8, 10.5), "lofotenNorth": .init(70.6, 16.0), "barents": .init(74.5, 14.0), "svalbard": .init(77.6, 12.0), "norwaySouth": .init(58.5, 4.4),
        "gotland": .init(58.0, 20.6), "bornholm": .init(54.8, 16.3), "aland": .init(59.5, 21.6), "bermudaWest": .init(34.5, -72.0), "azoresWest": .init(38.8, -34.0), "madeiraNorth": .init(35.5, -13.5),
        // Mediterranean and Black Sea
        "Barcelona": .init(41.4, 2.2), "Genoa": .init(44.4, 8.9), "Rome": .init(41.8, 12.2), "Algiers": .init(36.8, 3.1), "Tunis": .init(37.0, 10.2), "Tripoli": .init(32.9, 13.2), "Valletta": .init(35.9, 14.5), "Limassol": .init(34.7, 33.0), "Beirut": .init(33.9, 35.5), "Sofia": .init(42.7, 23.3), "Varna": .init(43.2, 27.9), "Odesa": .init(46.4, 30.8), "Batumi": .init(41.6, 41.6), "Casablanca": .init(33.6, -7.6),
        "balearic": .init(40.6, 5.0), "ligurian": .init(42.9, 7.8), "tyrrhenian": .init(40.0, 11.5), "tunisNorth": .init(37.9, 10.4), "maltaWest": .init(36.2, 13.6), "libya": .init(34.2, 14.4), "cyprusSouth": .init(34.0, 32.6), "morocco": .init(34.0, -9.5), "blackWest": .init(42.6, 30.2), "blackMid": .init(43.0, 35.5), "blackEast": .init(42.2, 40.0), "bosphorus": .init(41.5, 29.3), "blackNorth": .init(45.0, 31.0),
        // Around Africa
        "LasPalmas": .init(28.1, -15.4), "Praia": .init(14.9, -23.5), "Nouakchott": .init(18.1, -16.0), "Freetown": .init(8.5, -13.2), "Abidjan": .init(5.3, -4.0), "Accra": .init(5.6, -0.2), "Kribi": .init(2.9, 9.9), "Luanda": .init(-8.8, 13.2), "Jamestown": .init(-15.9, -5.7), "Nairobi": .init(-1.3, 36.8), "DarEsSalaam": .init(-6.8, 39.3), "Maputo": .init(-25.9, 32.6), "Mogadishu": .init(2.0, 45.3),
        "Toamasina": .init(-18.1, 49.4), "Reunion": .init(-20.9, 55.5), "Mauritius": .init(-20.2, 57.5), "Victoria": .init(-4.6, 55.5), "Male": .init(4.2, 73.5), "Lusaka": .init(-15.4, 28.3), "Harare": .init(-17.8, 31.0), "Cairo": .init(30.0, 31.2), "Khartoum": .init(15.6, 32.5), "AddisAbaba": .init(9.0, 38.7), "PortSudan": .init(19.6, 37.2), "Kinshasa": .init(-4.3, 15.3), "Abuja": .init(9.1, 7.4),
        "outerCanary": .init(28.5, -19.5), "outerVerde": .init(16.0, -27.0), "verdeEast": .init(14.8, -20.0), "outerLiberia": .init(2.0, -14.0), "outerGuinea": .init(-4.0, -3.0), "outerNamibia": .init(-20.0, 5.0), "outerCape": .init(-31.0, 13.5), "accraSea": .init(3.8, -1.0), "angola": .init(-9.0, 10.5), "congo": .init(-5.0, 9.5),
        "sacsMid": .init(-6.5, -14.0), "sailMid": .init(0.0, -18.0), "safeWest": .init(-34.0, 33.0), "safeMid": .init(-28.0, 48.0), "madagascarSouth": .init(-27.5, 46.0), "chagosWest": .init(-2.0, 66.0), "laccadive": .init(5.5, 73.0), "chagosEast": .init(-8.0, 78.0), "ninetyEast": .init(3.5, 90.0), "comoros": .init(-10.5, 46.5), "tanzania": .init(-5.8, 41.5), "amirante": .init(-4.5, 48.5), "seacomMid": .init(7.0, 57.0), "peaceMid": .init(12.0, 61.0), "carlsberg": .init(15.0, 66.5),
        // Gulf, India and Australia
        "Dubai": .init(25.3, 55.2), "Doha": .init(25.3, 51.6), "Manama": .init(26.2, 50.6), "Kuwait": .init(29.3, 48.0), "Basra": .init(30.4, 47.9), "Riyadh": .init(24.7, 46.7), "Hyderabad": .init(17.4, 78.5), "Bengaluru": .init(13.0, 77.6), "Yangon": .init(16.8, 96.2), "Penang": .init(5.4, 100.4), "Medan": .init(3.8, 98.7), "PortBlair": .init(11.7, 92.8),
        "Darwin": .init(-12.4, 130.9), "PortHedland": .init(-20.3, 118.6), "Brisbane": .init(-27.4, 153.1), "Adelaide": .init(-34.9, 138.6), "Hobart": .init(-42.9, 147.4), "PortMoresby": .init(-9.5, 147.2), "Honiara": .init(-9.4, 160.0), "Wellington": .init(-41.3, 174.8), "Christchurch": .init(-43.5, 172.7), "Cocos": .init(-12.2, 96.8),
        "hormuz": .init(26.4, 56.6), "gulfEast": .init(25.9, 54.6), "gulfMid": .init(26.7, 51.6), "gulfNorth": .init(28.6, 49.4), "andamanSea": .init(10.5, 96.0), "myanmar": .init(14.5, 94.0), "omanAustralia": .init(10.0, 64.0), "omanAustraliaMid": .init(-8.0, 84.0), "cocosSouth": .init(-20.0, 102.0), "timorSea": .init(-11.5, 127.0), "savu": .init(-11.6, 121.0), "hedlandNorth": .init(-18.6, 117.5),
        "coralSea": .init(-15.5, 152.0), "coralNorth": .init(-11.6, 150.5), "coralEast": .init(-18.5, 157.0), "louisiade": .init(-12.2, 156.0), "lordHowe": .init(-29.5, 156.5), "cook": .init(-40.8, 173.6), "tasmanSouth": .init(-38.5, 163.0),
        // South-East and East Asia
        "HoChiMinhCity": .init(10.4, 107.0), "DaNang": .init(16.1, 108.2), "Hanoi": .init(21.0, 105.8), "Songkhla": .init(7.2, 100.6), "Brunei": .init(5.0, 114.9), "KotaKinabalu": .init(6.0, 116.0), "Surabaya": .init(-7.1, 112.8), "Bali": .init(-8.7, 115.2), "Makassar": .init(-5.1, 119.4), "Balikpapan": .init(-1.3, 116.9), "Manado": .init(1.5, 124.8), "Davao": .init(7.0, 125.6), "Cebu": .init(10.3, 123.9), "Koror": .init(7.4, 134.5),
        "Kuantan": .init(3.8, 103.4), "PhnomPenh": .init(11.0, 103.0), "Guangzhou": .init(23.1, 113.3), "Chongqing": .init(29.6, 106.5), "Xian": .init(34.3, 108.9), "Qingdao": .init(36.1, 120.4), "Fukuoka": .init(33.6, 130.4), "Naha": .init(26.2, 127.7), "Sapporo": .init(42.7, 141.6), "Sendai": .init(38.2, 141.0), "Niigata": .init(37.9, 139.0), "Vladivostok": .init(43.1, 132.0),
        "siamSouth": .init(7.0, 104.0), "siam": .init(9.8, 101.8), "vietnamSea": .init(9.0, 108.5), "daNangSea": .init(16.0, 110.2), "spratlyWest": .init(6.6, 111.5), "borneoWest": .init(5.6, 113.8), "javaSea": .init(-5.4, 110.5), "flores": .init(-6.6, 117.0), "makassarStrait": .init(-2.5, 118.2), "celebes": .init(2.8, 122.0), "talaud": .init(3.6, 127.8), "palauWest": .init(6.5, 131.5), "yap": .init(10.5, 139.5), "baliSea": .init(-7.6, 115.9), "lombok": .init(-9.2, 115.75),
        "bohaiMouth": .init(35.2, 122.8), "yellowSea": .init(33.0, 123.8), "genkai": .init(34.2, 129.8), "ryukyu": .init(27.2, 126.4), "seaOfJapan": .init(40.0, 135.0), "sanrikuCoast": .init(38.4, 143.0), "hokkaidoSea": .init(41.6, 142.9),
        // More of the Pacific
        "Noumea": .init(-22.3, 166.5), "Suva": .init(-18.2, 178.4), "Apia": .init(-13.8, -171.8), "Nukualofa": .init(-21.1, -175.2), "Papeete": .init(-17.5, -149.5), "PortVila": .init(-17.7, 168.3), "Tarawa": .init(1.4, 173.0), "Majuro": .init(7.1, 171.2), "Pohnpei": .init(6.9, 158.2), "Anchorage": .init(60.0, -152.0), "Juneau": .init(58.3, -134.6), "Vancouver": .init(49.2, -123.0),
        "Kiritimati": .init(1.9, -157.4), "SanDiego": .init(32.7, -117.2), "Rarotonga": .init(-21.2, -159.8),
        "norfolk": .init(-28.0, 165.0), "southernCross": .init(-25.0, -172.0), "line": .init(-5.0, -158.5), "nextNorth": .init(12.0, -140.0), "californiaSouth": .init(30.5, -122.0), "samoaNorth": .init(-8.0, -169.5), "plcnWest": .init(23.5, 133.0), "plcnMid": .init(31.0, 155.0), "plcnDate": .init(35.0, 178.0), "plcnEast": .init(37.5, -150.0), "jupiterMid": .init(39.5, 170.0),
        "seaUsWest": .init(14.5, 158.0), "seaUsMid": .init(19.0, 178.0), "echoWest": .init(20.0, 155.0), "echoMid": .init(31.0, -175.0), "echoEast": .init(35.5, -142.0), "jgaNorth": .init(6.0, 150.0), "jgaMid": .init(-2.0, 158.5), "jgaSouth": .init(-12.5, 163.0), "gulfAlaska": .init(57.0, -147.0), "queenCharlotte": .init(51.0, -133.0), "juanDeFuca": .init(48.3, -126.0), "honotua": .init(5.0, -153.5),
        // More of the Americas
        "SanJuan": .init(18.5, -66.1), "SantoDomingo": .init(18.4, -69.9), "Kingston": .init(17.9, -76.8), "Cancun": .init(21.1, -86.8), "Havana": .init(23.2, -82.4), "Nassau": .init(25.0, -77.4), "PortOfSpain": .init(10.7, -61.5), "Bridgetown": .init(13.1, -59.6), "Caracas": .init(10.6, -67.0), "Willemstad": .init(12.1, -68.9), "Cartagena": .init(10.4, -75.5), "PuertoLimon": .init(10.0, -83.0), "BelizeCity": .init(17.5, -88.2), "Guatemala": .init(14.0, -90.8),
        "Paramaribo": .init(5.9, -55.2), "Cayenne": .init(4.9, -52.3), "Belem": .init(-1.4, -48.5), "Salvador": .init(-13.0, -38.5), "Brasilia": .init(-15.8, -47.9), "Santos": .init(-24.0, -46.3), "PortoAlegre": .init(-30.0, -51.2), "Montevideo": .init(-34.9, -56.0), "Guayaquil": .init(-2.2, -80.9), "Arica": .init(-18.5, -70.3), "Valparaiso": .init(-33.0, -71.6), "PuertoMontt": .init(-41.5, -72.9), "PuntaArenas": .init(-53.1, -70.9), "LaPaz": .init(-16.5, -68.1), "Manaus": .init(-3.1, -60.0),
        "Monterrey": .init(25.7, -100.3), "Mazatlan": .init(23.2, -106.4), "Atlanta": .init(33.7, -84.4), "Houston": .init(29.8, -95.4), "Calgary": .init(51.0, -114.1), "Winnipeg": .init(49.9, -97.1), "SaltLakeCity": .init(40.8, -111.9), "Phoenix": .init(33.4, -112.1),
        "monetNorth": .init(27.5, -72.5), "monetMid": .init(17.5, -56.0), "monetSouth": .init(6.0, -43.0), "seabrasNorth": .init(34.0, -60.0), "seabrasMid": .init(14.0, -44.0), "seabrasEast": .init(-1.0, -32.5), "seabrasSouth": .init(-14.0, -34.0), "frioEast": .init(-24.5, -40.0), "firminaSouth": .init(-31.5, -46.5), "guianaSea": .init(7.5, -52.5), "monaNorth": .init(20.3, -68.3), "windward": .init(19.95, -74.0), "jamaicaEast": .init(17.3, -75.5), "colombiaBasin": .init(13.0, -77.0), "curacaoNorth": .init(13.0, -70.0), "antillesEast": .init(15.8, -59.6), "anegada": .init(18.9, -63.6), "yucatanSea": .init(19.3, -85.8), "honduras": .init(16.4, -84.0), "mosquito": .init(13.0, -82.3),
        "curieNorth": .init(22.0, -116.5), "curieMid": .init(4.0, -98.0), "curieSouth": .init(-20.0, -81.0), "pccs": .init(3.0, -81.0), "peru": .init(-13.5, -78.5), "chile": .init(-30.0, -73.2), "chileSouth": .init(-42.0, -75.8), "gulfMexico": .init(26.0, -90.5), "californiaGulf": .init(21.5, -108.5),
        // Across Russia and Central Asia
        "SaintPetersburg": .init(59.9, 30.3), "Kyiv": .init(50.4, 30.5), "Yekaterinburg": .init(56.8, 60.6), "Novosibirsk": .init(55.0, 82.9), "Irkutsk": .init(52.3, 104.3), "Khabarovsk": .init(48.5, 135.1), "Astana": .init(51.2, 71.4), "Almaty": .init(43.2, 76.9), "Urumqi": .init(43.8, 87.6), "Tashkent": .init(41.3, 69.2), "Tbilisi": .init(41.7, 44.8), "Baku": .init(40.4, 49.8), "Tehran": .init(35.7, 51.4), "Ankara": .init(39.9, 32.9), "Islamabad": .init(33.7, 73.0), "Ulaanbaatar": .init(47.9, 106.9),
        // Round the capes and through the straits
        "malabar": .init(8.3, 76.1), "galle": .init(5.7, 79.7), "hambantota": .init(5.6, 81.8), "suezSouth": .init(28.4, 33.2), "suezNorth": .init(29.2, 32.7), "tadjoura": .init(12.1, 43.7),
        "kythira": .init(35.6, 23.2), "algarve": .init(36.9, -9.7), "scilly": .init(49.9, -6.9), "tuskar": .init(52.2, -5.8), "fastnet": .init(50.8, -8.2), "hatteras": .init(34.9, -74.9),
        "abaco": .init(27.4, -79.2), "natal": .init(-4.5, -34.9), "fuerteventura": .init(28.4, -13.5), "bissau": .init(12.5, -18.0), "algoa": .init(-35.2, 25.5), "wildCoast": .init(-32.0, 30.4),
        "pemba": .init(-5.2, 40.6), "bataan": .init(14.4, 119.7), "kii": .init(33.2, 135.2), "sundaStrait": .init(-5.9, 105.8), "geraldton": .init(-28.5, 113.0), "naturaliste": .init(-33.5, 114.3),
        "otway": .init(-39.2, 143.5), "brett": .init(-34.7, 174.8), "hauraki": .init(-36.1, 175.1), "conception": .init(33.8, -121.2), "azuero": .init(6.6, -80.1), "talara": .init(-5.5, -82.4),
        "paracas": .init(-14.8, -77.4), "coquimbo": .init(-32.4, -72.6), "pinar": .init(23.3, -84.6), "mayo": .init(54.0, -10.8), "isfjord": .init(78.1, 13.0), "stad": .init(62.0, 3.9),
        "rugen": .init(54.85, 13.3), "hel": .init(55.0, 18.3), "canaryNorth": .init(29.2, -17.0), "irrawaddy": .init(15.2, 95.4), "papua": .init(-10.8, 148.0), "mangkalihat": .init(1.6, 119.7),
        "santaCruz": .init(-8.8, 163.0), "kenai": .init(58.8, -152.0), "deFuca": .init(48.4, -124.4), "townsend": .init(48.25, -123.2), "crossSound": .init(57.9, -137.2), "abacoEast": .init(26.5, -76.4),
        "providence": .init(25.8, -76.9), "guajira": .init(12.9, -73.0), "gracias": .init(15.4, -82.2), "tasmanEast": .init(-43.1, 148.7),
    ]

    private static let paths: [[String]] = [
        // India and around
        ["Karachi", "oman"], ["Mumbai", "arabian"], ["Mumbai", "oman"], ["Mumbai", "konkan", "Kochi"], ["konkan", "comorin"], ["Kochi", "malabar", "comorin", "dondra", "aceh"],
        ["Colombo", "comorin"], ["Colombo", "galle", "dondra", "hambantota", "lankaEast", "Chennai"], ["comorin", "arabian"], ["Chennai", "bengalSouth", "aceh"],
        ["Chennai", "bengal"], ["Digha", "bengal", "bengalSouth"], ["CoxsBazar", "bengal"], ["Kolkata", "Digha"], ["Kolkata", "CoxsBazar"],
        ["Mumbai", "Delhi", "Kolkata", "Chennai", "Mumbai"], ["Chennai", "Kochi"], ["aceh", "malaccaNorth", "malacca", "malaccaSouth", "Singapore"],
        // To Europe
        ["Fujairah", "Muscat", "oman", "masirah", "arabian", "socotra", "aden", "bab", "redSouth", "redMid", "redNorth", "sinai", "suezSouth", "suezNorth", "Suez"],
        ["bab", "tadjoura", "Djibouti"], ["redMid", "Jeddah"], ["Suez", "Alexandria", "levant", "crete", "ionian", "sicily", "sardinia", "provence", "Marseille"],
        ["TelAviv", "levant"], ["crete", "kythira", "Athens"], ["sicily", "Palermo"], ["sardinia", "algiers", "alboran", "gibraltar", "cadiz", "algarve", "Lisbon"],
        ["Lisbon", "finisterre", "ushant", "scilly", "Bude", "London"], ["ushant", "irishSea"], ["Lisbon", "Madrid", "Marseille", "Paris", "London", "Amsterdam", "Frankfurt"],
        ["Marseille", "Milan", "Frankfurt", "Paris", "Amsterdam"], ["Milan", "Vienna", "Warsaw", "Moscow"], ["Vienna", "Istanbul", "Athens"], ["Vienna", "Frankfurt", "Warsaw"],
        ["Frankfurt", "Copenhagen", "Stockholm", "Helsinki", "Moscow"], ["London", "Dublin", "tuskar", "fastnet", "irishSea"],
        // Atlantic
        ["Bude", "irishSea", "atlanticMid", "grandBanks", "georges", "NewYork"], ["cadiz", "atlanticSouthEast", "atlanticWest", "Virginia"], ["finisterre", "atlanticMid"],
        ["Virginia", "hatteras", "carolina", "bahamas", "abaco", "Miami"], ["bahamas", "antilles", "barbados", "amazon", "Fortaleza", "natal", "recife", "bahia", "caboFrio", "Rio"],
        ["caboFrio", "santaCatarina", "plata", "BuenosAires"], ["Rio", "SaoPaulo", "santaCatarina"], ["Fortaleza", "equator", "Dakar", "sahara", "fuerteventura", "canaries", "cadiz"],
        ["Dakar", "bissau", "liberia", "ghana", "Lagos", "gabon", "namibia", "CapeTown"], ["CapeTown", "agulhas", "algoa", "wildCoast", "Durban", "mozambique", "mozambiqueNorth", "pemba", "Mombasa", "somalia", "guardafui", "socotra"],
        ["CapeTown", "Johannesburg", "Durban"],
        // Asia
        ["Singapore", "KualaLumpur", "Bangkok"], ["Singapore", "singaporeEast", "southChinaSouth", "southChina", "paracel", "pearl", "HongKong"],
        ["paracel", "luzonWest", "bataan", "Manila"], ["luzonWest", "luzonStrait", "pearl"], ["luzonStrait", "taiwanEast", "Taipei"], ["taiwanEast", "eastChina", "Shanghai", "Beijing"],
        ["HongKong", "Shanghai"], ["eastChina", "tsushima", "Busan", "Seoul"], ["eastChina", "kyushu", "nankai", "boso", "Tokyo"], ["taiwanEast", "kyushu"], ["nankai", "kii", "Osaka", "Tokyo"],
        ["singaporeEast", "gaspar", "Jakarta", "sundaStrait", "sunda", "christmas", "exmouth", "geraldton", "Perth"],
        // Pacific
        ["Perth", "naturaliste", "leeuwin", "bight", "otway", "bass", "gippsland", "Sydney", "Melbourne"], ["bass", "Melbourne"], ["Sydney", "tasman", "northCape", "brett", "hauraki", "Auckland"], ["northCape", "fiji", "tokelau", "Honolulu"],
        ["Honolulu", "hawaiiEast", "LosAngeles"], ["Honolulu", "wake", "Guam", "philippineSea", "luzonStrait"], ["Guam", "marianas", "boso"],
        ["boso", "sanriku", "pacificNorthWest", "pacificNorth", "pacificNorthEast", "Oregon", "Seattle"], ["pacificNorthEast", "pacificEast", "SanFrancisco"], ["pacificEast", "conception", "LosAngeles"],
        // The Americas
        ["LosAngeles", "SanFrancisco", "Oregon"], ["LosAngeles", "Dallas", "Miami"], ["SanFrancisco", "Denver", "Chicago", "NewYork", "Virginia", "Dallas"], ["Seattle", "Denver", "Dallas", "Chicago", "Toronto", "NewYork"], ["Virginia", "Miami"],
        ["Dallas", "Mexico"], ["LosAngeles", "baja", "acapulco", "costaRica", "azuero", "Panama"], ["costaRica", "ecuador", "talara", "Lima", "paracas", "nazca", "coquimbo", "Santiago", "BuenosAires"],
        ["Panama", "caribbean", "yucatan", "pinar", "florida", "Miami"], ["Panama", "Bogota"],
        // More of the North Atlantic, Nordics and Arctic
        ["Virginia", "mareaWest", "mareaMid", "mareaEast", "Bilbao", "Madrid"], ["mareaEast", "biscay", "Nantes", "Paris"], ["NewYork", "Boston", "capeCod", "scotian", "Halifax", "Montreal", "Toronto"], ["scotian", "grandBanks", "flemish", "northMid", "celtic", "Cork", "Dublin"], ["celtic", "Bude"],
        ["northMid", "rockall", "donegal", "mayo", "Galway", "Dublin"], ["donegal", "hebrides", "fairIsle", "northSea", "Esbjerg", "Copenhagen"], ["StJohns", "labrador", "davis", "Nuuk"], ["davis", "farewell", "irminger", "icelandSouth", "Reykjavik"], ["flemish", "StJohns", "Halifax"], ["icelandSouth", "faroeWest", "Torshavn"], ["faroeWest", "hebrides"], ["fairIsle", "Aberdeen", "Newcastle", "London"],
        ["Tromso", "lofotenNorth", "barents", "svalbard", "isfjord", "Longyearbyen"], ["lofotenNorth", "lofoten", "norwegian", "stad", "norwaySouth", "Bergen"], ["norwaySouth", "northSea", "Newcastle"], ["norwaySouth", "skagerrak", "Esbjerg"], ["Bergen", "Oslo", "Stockholm"], ["Oslo", "Copenhagen"],
        ["Helsinki", "aland", "gotland", "bornholm", "rugen", "Rostock", "Frankfurt"], ["gotland", "Stockholm"], ["bornholm", "hel", "Gdansk", "Warsaw"], ["NewYork", "bermudaWest", "Bermuda"], ["Bermuda", "mareaWest"], ["Lisbon", "madeiraNorth", "Funchal"], ["Lisbon", "PontaDelgada", "azoresWest", "mareaMid"],
        // Mediterranean and Black Sea
        ["Marseille", "balearic", "Algiers"], ["balearic", "Barcelona", "Madrid"], ["Barcelona", "Marseille"], ["Genoa", "ligurian", "balearic"], ["Milan", "Genoa"], ["ligurian", "provence"], ["Rome", "tyrrhenian", "sicily"], ["Genoa", "Rome"], ["sicily", "tunisNorth", "Tunis"], ["sicily", "maltaWest", "Valletta", "libya", "Tripoli"], ["maltaWest", "ionian"],
        ["levant", "cyprusSouth", "Limassol"], ["cyprusSouth", "Beirut"], ["cyprusSouth", "TelAviv"], ["Casablanca", "morocco", "cadiz"], ["Istanbul", "bosphorus", "blackWest", "Varna", "Sofia", "Vienna"], ["blackWest", "blackMid", "blackEast", "Batumi", "Tbilisi"], ["blackWest", "blackNorth", "Odesa", "Kyiv", "Warsaw"], ["Sofia", "Athens"],
        // Around Africa
        ["Lisbon", "outerCanary", "outerVerde", "outerLiberia", "outerGuinea", "outerNamibia", "outerCape", "CapeTown"], ["Funchal", "LasPalmas", "canaries"], ["LasPalmas", "canaryNorth", "outerCanary"], ["outerVerde", "Praia", "verdeEast", "Dakar"], ["sahara", "Nouakchott"], ["liberia", "Freetown"], ["ghana", "Abidjan"], ["ghana", "accraSea", "Accra"], ["accraSea", "Lagos", "Abuja"],
        ["gabon", "Kribi"], ["gabon", "congo", "angola", "Luanda", "Kinshasa"], ["congo", "namibia"], ["outerGuinea", "Jamestown", "outerNamibia"], ["angola", "sacsMid", "Fortaleza"], ["gabon", "sailMid", "Fortaleza"], ["Praia", "equator"],
        ["Durban", "safeWest", "madagascarSouth", "safeMid", "Reunion", "Mauritius", "chagosWest", "laccadive", "Kochi"], ["laccadive", "comorin"], ["Mauritius", "chagosEast", "ninetyEast", "aceh"], ["Toamasina", "safeMid"], ["Maputo", "mozambique"], ["Male", "laccadive"], ["Mombasa", "tanzania", "DarEsSalaam"], ["tanzania", "comoros"], ["tanzania", "amirante", "Victoria"],
        ["Mombasa", "Nairobi", "AddisAbaba", "Djibouti"], ["amirante", "somalia"], ["somalia", "Mogadishu"], ["somalia", "seacomMid", "peaceMid", "carlsberg", "Mumbai"], ["peaceMid", "Karachi"], ["Suez", "Cairo", "Alexandria"], ["Cairo", "Khartoum", "PortSudan", "redMid"], ["Khartoum", "AddisAbaba"], ["Johannesburg", "Harare", "Lusaka", "Nairobi"], ["Johannesburg", "Maputo"],
        // Gulf, India and Australia
        ["oman", "hormuz", "gulfEast", "Dubai", "Fujairah"], ["gulfEast", "gulfMid", "Doha"], ["gulfMid", "Manama"], ["gulfMid", "gulfNorth", "Kuwait", "Basra"], ["Kuwait", "Riyadh", "Jeddah"], ["Mumbai", "Hyderabad", "Chennai"], ["Hyderabad", "Bengaluru", "Chennai"], ["Chennai", "PortBlair"], ["bengalSouth", "PortBlair", "andamanSea", "malaccaNorth"], ["andamanSea", "myanmar", "irrawaddy", "Yangon", "Bangkok"], ["malaccaNorth", "Penang", "KualaLumpur"], ["malaccaNorth", "Medan"],
        ["masirah", "omanAustralia", "omanAustraliaMid", "cocosSouth", "Perth"], ["omanAustraliaMid", "Cocos", "cocosSouth"], ["Perth", "Adelaide", "Melbourne"], ["Sydney", "Brisbane"], ["Adelaide", "Darwin", "timorSea", "savu", "lombok"], ["savu", "hedlandNorth", "PortHedland", "Perth"], ["Hobart", "tasmanEast", "gippsland"],
        ["Sydney", "lordHowe", "coralEast", "louisiade", "Honiara"], ["coralEast", "coralSea", "coralNorth", "papua", "PortMoresby"], ["Brisbane", "lordHowe"], ["Auckland", "Wellington", "Christchurch"], ["Wellington", "cook", "tasmanSouth", "gippsland"],
        // South-East and East Asia
        ["southChinaSouth", "siamSouth", "siam", "Songkhla"], ["siam", "PhnomPenh"], ["siamSouth", "Kuantan", "KualaLumpur"], ["vietnamSea", "HoChiMinhCity", "Hanoi", "Guangzhou", "HongKong"], ["southChinaSouth", "vietnamSea", "southChina"], ["paracel", "daNangSea", "DaNang"], ["southChinaSouth", "spratlyWest", "borneoWest", "Brunei", "KotaKinabalu"], ["spratlyWest", "luzonWest"],
        ["Jakarta", "javaSea", "flores", "makassarStrait", "Balikpapan"], ["flores", "Makassar"], ["javaSea", "Surabaya", "Bali"], ["flores", "baliSea", "lombok", "hedlandNorth"], ["makassarStrait", "mangkalihat", "celebes", "Manado"], ["celebes", "talaud", "palauWest", "Koror", "yap", "Guam"], ["Davao", "talaud"], ["Manila", "Cebu", "Davao"],
        ["Shanghai", "bohaiMouth", "Qingdao", "Beijing"], ["bohaiMouth", "yellowSea", "eastChina"], ["yellowSea", "tsushima"], ["Busan", "genkai", "Fukuoka", "Osaka"], ["eastChina", "ryukyu", "Naha", "kyushu"], ["Niigata", "seaOfJapan", "Vladivostok"], ["Niigata", "Tokyo", "Sendai", "Sapporo"], ["sanriku", "sanrikuCoast", "Sendai"], ["sanrikuCoast", "hokkaidoSea", "Sapporo"], ["Guangzhou", "Chongqing", "Xian", "Beijing"], ["Shanghai", "Chongqing"],
        // More of the Pacific
        ["Sydney", "norfolk", "Noumea"], ["norfolk", "northCape"], ["norfolk", "Suva", "Apia", "samoaNorth", "Honolulu"], ["Noumea", "PortVila"], ["Suva", "Nukualofa", "southernCross", "northCape"], ["southernCross", "line", "Kiritimati", "nextNorth", "californiaSouth", "LosAngeles"], ["line", "Honolulu"], ["Apia", "Rarotonga", "Papeete", "honotua", "Honolulu"],
        ["taiwanEast", "plcnWest", "plcnMid", "plcnDate", "plcnEast", "LosAngeles"], ["philippineSea", "plcnWest"], ["boso", "jupiterMid", "plcnEast", "SanFrancisco"], ["jupiterMid", "pacificNorth"], ["Guam", "echoWest", "echoMid", "echoEast", "SanFrancisco"], ["Guam", "seaUsWest", "seaUsMid", "Honolulu"], ["seaUsWest", "Pohnpei", "Majuro", "Tarawa"],
        ["Guam", "jgaNorth", "jgaMid", "santaCruz", "jgaSouth", "coralEast"], ["jgaNorth", "Pohnpei"], ["Anchorage", "kenai", "gulfAlaska", "queenCharlotte", "juanDeFuca", "deFuca", "townsend", "Seattle", "Vancouver", "Calgary", "Winnipeg", "Toronto"], ["gulfAlaska", "pacificNorthEast"], ["Juneau", "crossSound", "queenCharlotte"], ["Honolulu", "californiaSouth", "SanDiego", "Phoenix", "Dallas"],
        // More of the Americas
        ["bahamas", "monetNorth", "monetMid", "monetSouth", "Fortaleza"], ["NewYork", "seabrasNorth", "seabrasMid", "seabrasEast", "seabrasSouth", "frioEast", "Santos", "SaoPaulo"], ["frioEast", "firminaSouth", "plata", "Montevideo", "BuenosAires"], ["Santos", "firminaSouth"], ["bahia", "Salvador"], ["firminaSouth", "PortoAlegre"],
        ["antilles", "anegada", "SanJuan", "SantoDomingo"], ["Bermuda", "anegada"], ["anegada", "antillesEast", "Bridgetown", "PortOfSpain"], ["barbados", "antillesEast"], ["PortOfSpain", "Caracas"], ["monaNorth", "SantoDomingo"], ["bahamas", "monaNorth"], ["bahamas", "abacoEast", "providence", "Nassau", "Miami"], ["bahamas", "windward", "jamaicaEast", "Kingston"], ["jamaicaEast", "colombiaBasin", "Cartagena", "Bogota"], ["colombiaBasin", "Panama"], ["SantoDomingo", "curacaoNorth", "Willemstad", "Caracas", "Bogota"],
        ["Cartagena", "guajira", "curacaoNorth"], ["Panama", "PuertoLimon", "mosquito", "gracias", "honduras", "yucatanSea", "Cancun", "yucatan"], ["honduras", "BelizeCity"], ["florida", "Havana"], ["florida", "gulfMexico", "Houston", "Dallas"], ["amazon", "guianaSea", "barbados"], ["guianaSea", "Cayenne", "Paramaribo"], ["amazon", "Belem", "Brasilia", "SaoPaulo"], ["Brasilia", "Fortaleza"], ["Belem", "Manaus"],
        ["LosAngeles", "curieNorth", "curieMid", "curieSouth", "Valparaiso", "Santiago"], ["curieMid", "costaRica"], ["costaRica", "pccs", "Guayaquil"], ["pccs", "Panama"], ["Guayaquil", "talara", "peru", "Lima"], ["peru", "nazca", "Arica", "LaPaz"], ["nazca", "chile", "Valparaiso"], ["chile", "chileSouth", "PuertoMontt", "PuntaArenas"], ["acapulco", "Guatemala", "Mexico", "Monterrey", "Dallas"], ["baja", "californiaGulf", "Mazatlan", "Mexico"],
        ["Virginia", "Atlanta", "Miami"], ["Atlanta", "Dallas"], ["Dallas", "Houston"], ["Chicago", "Winnipeg"], ["Denver", "SaltLakeCity", "SanFrancisco"], ["Denver", "Calgary"], ["LosAngeles", "Phoenix"],
    ]

    /// Long ways over land that carry less traffic: drawn, but seldom chosen.
    private static let slowPaths: [[String]] = [
        ["Helsinki", "SaintPetersburg", "Moscow", "Yekaterinburg", "Novosibirsk", "Irkutsk", "Khabarovsk", "Vladivostok"], ["Irkutsk", "Ulaanbaatar", "Beijing"], ["Yekaterinburg", "Astana", "Almaty", "Urumqi", "Xian"], ["Almaty", "Tashkent", "Islamabad", "Karachi"], ["Islamabad", "Delhi"], ["Kyiv", "Moscow"], ["Tbilisi", "Baku", "Tehran", "Ankara", "Istanbul"], ["Tbilisi", "Ankara"], ["Tehran", "Dubai"],
    ]

    static let graph: [String: [(String, Double)]] = {
        var graph: [String: [(String, Double)]] = [:]
        for (path, weight) in paths.map({ ($0, 1.0) }) + slowPaths.map({ ($0, 2.5) }) {
            for (a, b) in zip(path, path.dropFirst()) {
                let km = nodes[a]!.distance(to: nodes[b]!) * weight
                graph[a, default: []].append((b, km))
                graph[b, default: []].append((a, km))
            }
        }
        return graph
    }()
}
