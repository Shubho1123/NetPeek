import Foundation
import SQLite3

/// Sharing this Mac's history with the paired phone, and keeping the phone's.
/// The two are never mixed: phone rows live in `peer_*` tables.
extension HistoryStore {

    // MARK: - Sending this Mac's usage

    /// Everything the phone is missing, oldest first: daily rows for older
    /// days, hourly rows for the last week. `have` is the end of what the
    /// phone already holds (0 = nothing).
    public func usageToShare(have: Int64, now: Date = Date(), calendar: Calendar = .current) throws -> [SyncUsage] {
        let today = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .day, value: -90, to: today)!
        let hourlyFrom = calendar.date(byAdding: .day, value: -6, to: today)!
        let hourEnd = calendar.dateInterval(of: .hour, for: now)!.end

        // Two hours of overlap, because recent rows still grow.
        var from = max(oldest, Date(ms: have).addingTimeInterval(-2 * 3600))
        if from > now { from = now.addingTimeInterval(-2 * 3600) }
        from = calendar.dateInterval(of: from < hourlyFrom ? .day : .hour, for: from)!.start

        var chunks: [SyncUsage] = []
        while from < hourlyFrom {
            let to = min(hourlyFrom, calendar.date(byAdding: .day, value: 30, to: from)!)
            chunks.append(try share(from: from, to: to, by: .day, calendar: calendar))
            from = to
        }
        while from < hourEnd {
            let to = min(hourEnd, calendar.dateInterval(of: .day, for: from)!.end)
            chunks.append(try share(from: from, to: to, by: .hour, calendar: calendar))
            from = to
        }
        return chunks
    }

    private func share(from: Date, to: Date, by unit: Calendar.Component, calendar: Calendar) throws -> SyncUsage {
        let last = to.addingTimeInterval(-1)
        // Physical connections only: VPN traffic also crosses en*.
        let totals = try folded(from: from, to: last, by: unit, calendar: calendar, sql: """
            SELECT (bucket / 15) * 15 AS q, '', SUM(rx_bytes), SUM(tx_bytes) FROM sample_interface
            WHERE bucket BETWEEN ? AND ? AND interface LIKE 'en%' GROUP BY q ORDER BY q;
            """).map {
                SyncUsage.Total(start: $0.start.ms, end: $0.end.ms, network: "any",
                                rx: Int64(clamping: $0.rx), tx: Int64(clamping: $0.tx))
            }

        var apps: [SyncUsage.App] = []
        var index: [String: Int] = [:]
        var rows: [SyncUsage.Row] = []
        // Per-app counts from before this were incomplete, so whole units only.
        let since = Date(ms: try syncValue("apps_since").flatMap(Int64.init) ?? 0)
        let appsFrom = max(from, calendar.dateInterval(of: unit, for: since)!.start)
        if appsFrom < to {
            let names = try shareableApps()
            // Several programs can share one id, so sum again by id.
            var sums: [String: Int] = [:]
            for f in try folded(from: appsFrom, to: last, by: unit, calendar: calendar, sql: """
                SELECT (bucket / 15) * 15 AS q, app_id, SUM(rx_bytes), SUM(tx_bytes) FROM sample_app
                WHERE bucket BETWEEN ? AND ? GROUP BY q, app_id ORDER BY q;
                """) {
                guard let app = names[f.key] else { continue }
                let i = index[app.id] ?? { apps.append(app); index[app.id] = apps.count - 1; return apps.count - 1 }()
                let key = "\(f.start.ms)|\(i)"
                if let r = sums[key] {
                    rows[r].rx += Int64(clamping: f.rx)
                    rows[r].tx += Int64(clamping: f.tx)
                } else {
                    sums[key] = rows.count
                    rows.append(.init(start: f.start.ms, end: f.end.ms, app: i, network: "any",
                                      rx: Int64(clamping: f.rx), tx: Int64(clamping: f.tx), foreground: nil))
                }
            }
        }
        return SyncUsage(from: from.ms, to: to.ms, apps: apps, totals: totals, rows: rows)
    }

    /// App row id → what the phone sees. Paths can hold a user name, so a
    /// program without a bundle ID is shared by its name only.
    private func shareableApps() throws -> [String: SyncUsage.App] {
        let stmt = try prepare("SELECT id, executable, bundle_id, display_name FROM app;")
        defer { sqlite3_finalize(stmt) }
        var result: [String: SyncUsage.App] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let program = ((text(stmt, 1) ?? "") as NSString).lastPathComponent
            let display = text(stmt, 3) ?? ""
            let name = display.contains("/") || display.isEmpty ? program : display
            let id = text(stmt, 2) ?? "mac:\(program.isEmpty ? name : program)"
            result[text(stmt, 0) ?? ""] = .init(id: String(id.prefix(256)), name: String(name.prefix(256)))
        }
        return result
    }

    // MARK: - Keeping the phone's usage

    /// Replaces the phone's rows in the message's range, all or nothing.
    public func replacePhoneUsage(_ usage: SyncUsage, now: Date = Date()) throws {
        guard usage.isValid(now: now) else { throw SyncCrypto.Failure.badMessage }
        try exec("BEGIN IMMEDIATE;")
        do {
            for table in ["peer_total", "peer_usage"] {
                try exec("DELETE FROM \(table) WHERE start_ms >= \(usage.from) AND start_ms < \(usage.to);")
            }
            try run("INSERT INTO peer_app VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name;", usage.apps) {
                bindText($0, 1, $1.id); bindText($0, 2, $1.name)
            }
            try run("INSERT OR REPLACE INTO peer_total VALUES (?, ?, ?, ?, ?);", usage.totals) {
                bindInt($0, 1, $1.start); bindInt($0, 2, $1.end); bindText($0, 3, $1.network)
                bindInt($0, 4, $1.rx); bindInt($0, 5, $1.tx)
            }
            try run("""
                INSERT INTO peer_usage VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(start_ms, app, network) DO UPDATE SET rx_bytes = rx_bytes + excluded.rx_bytes,
                  tx_bytes = tx_bytes + excluded.tx_bytes, fg_bytes = fg_bytes + excluded.fg_bytes;
                """, usage.rows) {
                bindInt($0, 1, $1.start); bindInt($0, 2, $1.end)
                bindText($0, 3, usage.apps[$1.app].id); bindText($0, 4, $1.network)
                bindInt($0, 5, $1.rx); bindInt($0, 6, $1.tx)
                if let fg = $1.foreground { bindInt($0, 7, fg) } else { sqlite3_bind_null($0, 7) }
            }
            try setSyncValue("have", String(max(phoneHave(), usage.to)))
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func run<Item>(_ sql: String, _ items: [Item], bind: (OpaquePointer, Item) -> Void) throws {
        guard !items.isEmpty else { return }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for item in items {
            bind(stmt, item)
            try stepDone(stmt)
            sqlite3_reset(stmt)
        }
    }

    /// End of the newest range held from the phone (0 = nothing).
    public func phoneHave() -> Int64 { ((try? syncValue("have")) ?? nil).flatMap(Int64.init) ?? 0 }

    public func setPhonePlan(_ plan: PhonePlan) throws {
        try setSyncValue("plan", String(decoding: JSONEncoder().encode(plan), as: UTF8.self))
    }
    public func phonePlan() -> PhonePlan? {
        ((try? syncValue("plan")) ?? nil).flatMap { try? JSONDecoder().decode(PhonePlan.self, from: Data($0.utf8)) }
    }

    /// Forget the phone's data (on unpairing, or before pairing another phone).
    public func clearPhone() throws {
        for table in ["peer_total", "peer_usage", "peer_app"] { try exec("DELETE FROM \(table);") }
        try exec("DELETE FROM sync_meta WHERE key IN ('have', 'plan', 'letter_seen', 'letter_sent', 'phone_have');")
    }

    public func syncValue(_ key: String) throws -> String? {
        let stmt = try prepare("SELECT value FROM sync_meta WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        return sqlite3_step(stmt) == SQLITE_ROW ? text(stmt, 0) : nil
    }
    public func setSyncValue(_ key: String, _ value: String) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO sync_meta VALUES (?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key); bindText(stmt, 2, value)
        try stepDone(stmt)
    }

    // MARK: - Showing the phone's usage

    public struct PhoneBucket: Sendable, Hashable { public let start: Date; public let network: String; public let bytes: UInt64 }
    public struct PhoneApp: Sendable, Hashable, Identifiable {
        public let id, name: String
        public let mobile, wifi, foreground: UInt64
        public var total: UInt64 { mobile &+ wifi }
    }

    public func phoneUsage(from: Date, to: Date, by unit: Calendar.Component, calendar: Calendar = .current) throws -> [PhoneBucket] {
        let stmt = try prepare("""
            SELECT start_ms, network, rx_bytes + tx_bytes FROM peer_total
            WHERE start_ms >= ? AND start_ms < ? ORDER BY start_ms;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, from.ms); bindInt(stmt, 2, to.ms)
        var sums: [Date: [String: UInt64]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let start = calendar.dateInterval(of: unit, for: Date(ms: sqlite3_column_int64(stmt, 0)))!.start
            sums[start, default: [:]][text(stmt, 1) ?? "any", default: 0] &+= UInt64(clamping: sqlite3_column_int64(stmt, 2))
        }
        return sums.flatMap { day, nets in nets.map { PhoneBucket(start: day, network: $0.key, bytes: $0.value) } }
            .sorted { ($0.start, $0.network) < ($1.start, $1.network) }
    }

    public func phoneApps(from: Date, to: Date, limit: Int = 12) throws -> [PhoneApp] {
        let stmt = try prepare("""
            SELECT u.app, COALESCE(a.name, u.app),
                   SUM(CASE WHEN u.network = 'mobile' THEN u.rx_bytes + u.tx_bytes ELSE 0 END),
                   SUM(CASE WHEN u.network = 'mobile' THEN 0 ELSE u.rx_bytes + u.tx_bytes END),
                   COALESCE(SUM(u.fg_bytes), 0)
            FROM peer_usage u LEFT JOIN peer_app a ON a.id = u.app
            WHERE u.start_ms >= ? AND u.start_ms < ?
            GROUP BY u.app ORDER BY SUM(u.rx_bytes + u.tx_bytes) DESC LIMIT ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, from.ms); bindInt(stmt, 2, to.ms); bindInt(stmt, 3, Int64(limit))
        var result: [PhoneApp] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(PhoneApp(id: text(stmt, 0) ?? "", name: text(stmt, 1) ?? "",
                                   mobile: UInt64(clamping: sqlite3_column_int64(stmt, 2)),
                                   wifi: UInt64(clamping: sqlite3_column_int64(stmt, 3)),
                                   foreground: UInt64(clamping: sqlite3_column_int64(stmt, 4))))
        }
        return result
    }
}
