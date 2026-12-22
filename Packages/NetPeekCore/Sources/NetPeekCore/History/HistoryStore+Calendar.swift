import Foundation
import SQLite3

/// Usage grouped by the user's own hours, days and weeks. Every time zone is
/// offset from UTC by a multiple of 15 minutes, so SQL rolls minutes up to
/// quarter hours and the calendar does the rest (half-hour zones, DST).
extension HistoryStore {

    private static let quarter: Int64 = 15

    public func usage(from: Date, to: Date, by unit: Calendar.Component,
                      calendar: Calendar = .current) throws -> [UsageBucket] {
        try folded(from: from, to: to, by: unit, calendar: calendar, sql: """
            SELECT (bucket / 15) * 15 AS q, '', SUM(rx_bytes), SUM(tx_bytes)
            FROM sample_interface WHERE bucket BETWEEN ? AND ? GROUP BY q ORDER BY q;
            """).map { UsageBucket(start: $0.start, rxBytes: $0.rx, txBytes: $0.tx) }
    }

    /// One app's usage (all of a bundle's executables together).
    public func usage(of app: AppIdentity, from: Date, to: Date, by unit: Calendar.Component,
                      calendar: Calendar = .current) throws -> [UsageBucket] {
        try folded(from: from, to: to, by: unit, calendar: calendar, sql: """
            SELECT (s.bucket / 15) * 15 AS q, '', SUM(s.rx_bytes), SUM(s.tx_bytes)
            FROM sample_app s JOIN app a ON a.id = s.app_id
            WHERE s.bucket BETWEEN ? AND ? AND \(app.bundleID == nil ? "a.executable" : "a.bundle_id") = ?
            GROUP BY q ORDER BY q;
            """, argument: app.bundleID ?? app.executable)
            .map { UsageBucket(start: $0.start, rxBytes: $0.rx, txBytes: $0.tx) }
    }

    struct Folded { var start: Date; var end: Date; var key: String; var rx: UInt64; var tx: UInt64 }

    /// Runs a `(quarter, key, rx, tx)` query and sums it per calendar unit + key.
    func folded(from: Date, to: Date, by unit: Calendar.Component, calendar: Calendar,
                sql: String, argument: String? = nil) throws -> [Folded] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, TimeBucket.index(for: from))
        bindInt(stmt, 2, TimeBucket.index(for: to))
        if let argument { bindText(stmt, 3, argument) }

        var result: [Folded] = []
        var span: DateInterval?
        var current: [String: Int] = [:]      // key → index in `result` for this span
        while sqlite3_step(stmt) == SQLITE_ROW {
            let start = TimeBucket.start(of: sqlite3_column_int64(stmt, 0))
            if span == nil || start >= span!.end {
                span = calendar.dateInterval(of: unit, for: start)
                    ?? DateInterval(start: start, duration: TimeInterval(Self.quarter * 60))
                current.removeAll(keepingCapacity: true)
            }
            let key = text(stmt, 1) ?? ""
            let rx = UInt64(bitPattern: sqlite3_column_int64(stmt, 2))
            let tx = UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
            if let i = current[key] {
                result[i].rx &+= rx
                result[i].tx &+= tx
            } else {
                current[key] = result.count
                result.append(Folded(start: span!.start, end: span!.end, key: key, rx: rx, tx: tx))
            }
        }
        return result
    }

    // MARK: - Wi-Fi networks and speed tests

    public func addWiFiUsage(ssid: String, bytes: UInt64, at date: Date = Date(), calendar: Calendar = .current) throws {
        guard bytes > 0 else { return }
        let stmt = try prepare("""
            INSERT INTO wifi_usage VALUES (?, ?, ?)
            ON CONFLICT(day, ssid) DO UPDATE SET bytes = bytes + excluded.bytes;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, TimeBucket.index(for: calendar.startOfDay(for: date)))
        bindText(stmt, 2, ssid)
        bindInt(stmt, 3, Int64(clamping: bytes))
        try stepDone(stmt)
    }

    public func wifiUsage(from: Date, to: Date) throws -> [(ssid: String, bytes: UInt64)] {
        let stmt = try prepare("""
            SELECT ssid, SUM(bytes) FROM wifi_usage WHERE day BETWEEN ? AND ?
            GROUP BY ssid ORDER BY SUM(bytes) DESC;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, TimeBucket.index(for: from))
        bindInt(stmt, 2, TimeBucket.index(for: to))
        var result: [(ssid: String, bytes: UInt64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append((text(stmt, 0) ?? "", UInt64(clamping: sqlite3_column_int64(stmt, 1))))
        }
        return result
    }

    public func addSpeedTest(_ test: SpeedTestRecord) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO speed_test VALUES (?, ?, ?, ?, ?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, Int64(test.time.timeIntervalSince1970 * 1000))
        bindText(stmt, 2, test.network)
        for (i, value) in [test.downloadMbps, test.uploadMbps, test.latencyMs, test.jitterMs].enumerated() {
            if let value { sqlite3_bind_double(stmt, Int32(i + 3), value) } else { sqlite3_bind_null(stmt, Int32(i + 3)) }
        }
        try stepDone(stmt)
    }

    public func speedTests(limit: Int = 20) throws -> [SpeedTestRecord] {
        let stmt = try prepare("SELECT * FROM speed_test ORDER BY time_ms DESC LIMIT ?;")
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, Int64(limit))
        func number(_ i: Int32) -> Double? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
        }
        var result: [SpeedTestRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(SpeedTestRecord(
                time: Date(timeIntervalSince1970: Double(sqlite3_column_int64(stmt, 0)) / 1000),
                network: text(stmt, 1) ?? "",
                downloadMbps: number(2), uploadMbps: number(3), latencyMs: number(4), jitterMs: number(5)))
        }
        return result
    }

    // MARK: - Export

    /// Each day's use for the whole Mac and for every app, as a spreadsheet.
    public func csv(calendar: Calendar = .current, now: Date = Date()) throws -> String {
        let from = try earliestSample() ?? now
        func cell(_ s: String) -> String {
            // A leading = + - @ would run as a formula in a spreadsheet.
            let safe = s.first.map { "=+-@".contains($0) } == true ? "'" + s : s
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let format = DateFormatter()
        format.calendar = calendar; format.timeZone = calendar.timeZone
        format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyy-MM-dd"

        var lines = ["Date,App,Downloaded (bytes),Uploaded (bytes)"]
        for day in try usage(from: from, to: now, by: .day, calendar: calendar) {
            lines.append("\(format.string(from: day.start)),\(cell("Whole Mac")),\(day.rxBytes),\(day.txBytes)")
        }
        for row in try folded(from: from, to: now, by: .day, calendar: calendar, sql: """
            SELECT (s.bucket / 15) * 15 AS q, a.display_name, SUM(s.rx_bytes), SUM(s.tx_bytes)
            FROM sample_app s JOIN app a ON a.id = s.app_id
            WHERE s.bucket BETWEEN ? AND ? GROUP BY q, a.display_name ORDER BY q;
            """) {
            lines.append("\(format.string(from: row.start)),\(cell(row.key)),\(row.rx),\(row.tx)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Backup

    /// Writes a complete, consistent copy of the database to a new file.
    public func backUp(to url: URL) throws {
        let stmt = try prepare("VACUUM INTO ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, url.path)
        try stepDone(stmt)
    }
}

public struct SpeedTestRecord: Sendable, Hashable, Identifiable {
    public let time: Date
    public let network: String
    public let downloadMbps: Double?
    public let uploadMbps: Double?
    public let latencyMs: Double?
    public let jitterMs: Double?
    public var id: Date { time }

    public init(time: Date, network: String, downloadMbps: Double?, uploadMbps: Double?, latencyMs: Double?, jitterMs: Double?) {
        self.time = time; self.network = network
        self.downloadMbps = downloadMbps; self.uploadMbps = uploadMbps
        self.latencyMs = latencyMs; self.jitterMs = jitterMs
    }
}
