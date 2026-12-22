import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Persistent network-usage history backed by SQLite (the OS `libsqlite3`,
/// no third-party wrapper). An `actor` that owns the sole connection — the
/// single writer required by the design. WAL mode, `PRAGMA user_version`
/// migrations, indexed range queries, and cheap pruning.
///
/// Schema: minute buckets of *bytes transferred that minute*, so
/// day/week/month totals are exact sums.
///  - `app(id, executable UNIQUE, bundle_id, display_name)`
///  - `sample_interface(bucket, interface, rx_bytes, tx_bytes)` — loopback
///    excluded by the recorder
///  - `sample_app(bucket, app_id, rx_bytes, tx_bytes)`
public actor HistoryStore {

    public enum StoreError: Error, CustomStringConvertible {
        case open(String)
        case exec(String)
        case prepare(String)
        public var description: String {
            switch self {
            case .open(let m): "sqlite open failed: \(m)"
            case .exec(let m): "sqlite exec failed: \(m)"
            case .prepare(let m): "sqlite prepare failed: \(m)"
            }
        }
    }

    /// Owns the raw connection and closes it when the store is deallocated,
    /// so the actor's nonisolated deinit never touches the non-Sendable
    /// pointer directly.
    private final class Handle: @unchecked Sendable {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close_v2(db) }
    }

    private let handle: Handle
    var db: OpaquePointer { handle.db }

    /// Ordered schema migrations; each element's index + 1 is its version.
    /// Append new migrations — never edit existing ones.
    fileprivate static let migrations: [String] = [
        // v1 — initial schema
        """
        CREATE TABLE app (
          id           INTEGER PRIMARY KEY,
          executable   TEXT NOT NULL UNIQUE,
          bundle_id    TEXT,
          display_name TEXT NOT NULL
        );
        CREATE TABLE sample_interface (
          bucket    INTEGER NOT NULL,
          interface TEXT    NOT NULL,
          rx_bytes  INTEGER NOT NULL,
          tx_bytes  INTEGER NOT NULL,
          PRIMARY KEY (bucket, interface)
        );
        CREATE TABLE sample_app (
          bucket   INTEGER NOT NULL,
          app_id   INTEGER NOT NULL REFERENCES app(id),
          rx_bytes INTEGER NOT NULL,
          tx_bytes INTEGER NOT NULL,
          PRIMARY KEY (bucket, app_id)
        );
        CREATE INDEX idx_app_bucket ON sample_app(app_id, bucket);
        CREATE INDEX idx_interface_bucket ON sample_interface(bucket);
        """,
        // v2 — usage synced from a paired phone, kept apart from this Mac's
        // own samples. Times are Unix milliseconds. `sync_meta.apps_since`
        // marks when per-app counting became reliable enough to share.
        """
        CREATE TABLE peer_app (id TEXT PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE peer_total (
          start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, network TEXT NOT NULL,
          rx_bytes INTEGER NOT NULL, tx_bytes INTEGER NOT NULL,
          PRIMARY KEY (start_ms, network)
        );
        CREATE TABLE peer_usage (
          start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, app TEXT NOT NULL, network TEXT NOT NULL,
          rx_bytes INTEGER NOT NULL, tx_bytes INTEGER NOT NULL, fg_bytes INTEGER,
          PRIMARY KEY (start_ms, app, network)
        );
        CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        INSERT INTO sync_meta VALUES ('apps_since', CAST(strftime('%s','now') AS TEXT) || '000');
        """,
        // v3 — data used on each Wi-Fi network (when its name is known), and
        // past speed tests. `day` is the epoch minute of local midnight.
        """
        CREATE TABLE wifi_usage (
          day INTEGER NOT NULL, ssid TEXT NOT NULL, bytes INTEGER NOT NULL,
          PRIMARY KEY (day, ssid)
        );
        CREATE TABLE speed_test (
          time_ms INTEGER PRIMARY KEY, network TEXT NOT NULL,
          down_mbps REAL, up_mbps REAL, latency_ms REAL, jitter_ms REAL
        );
        """
    ]

    /// Open (or create) the database at `path`. Use ":memory:" for tests.
    public init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw StoreError.open(message)
        }
        // Setup runs on the freshly-created handle via non-isolated helpers,
        // so a synchronous actor init can perform it.
        do {
            try sqlConfigure(handle)
            try sqlMigrate(handle)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        self.handle = Handle(handle)
    }

    /// Current schema version (for tests / diagnostics).
    public func schemaVersion() throws -> Int { Int(try sqlUserVersion(db)) }

    // MARK: - Recording

    /// Record one completed minute bucket. Idempotent-additive: re-recording
    /// the same bucket adds to it (so a merged/late flush is safe).
    public func record(
        bucket: Int64,
        interfaces: [InterfaceUsageSample],
        apps: [AppUsageSample]
    ) throws {
        try exec("BEGIN;")
        do {
            for sample in interfaces where sample.rxBytes > 0 || sample.txBytes > 0 {
                try recordInterface(bucket: bucket, sample: sample)
            }
            for sample in apps where sample.rxBytes > 0 || sample.txBytes > 0 {
                let appID = try upsertApp(sample.identity)
                try recordApp(bucket: bucket, appID: appID, sample: sample)
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func recordInterface(bucket: Int64, sample: InterfaceUsageSample) throws {
        let stmt = try prepare("""
            INSERT INTO sample_interface (bucket, interface, rx_bytes, tx_bytes)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(bucket, interface) DO UPDATE SET
              rx_bytes = rx_bytes + excluded.rx_bytes,
              tx_bytes = tx_bytes + excluded.tx_bytes;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, bucket)
        bindText(stmt, 2, sample.interface)
        bindInt(stmt, 3, Int64(bitPattern: sample.rxBytes))
        bindInt(stmt, 4, Int64(bitPattern: sample.txBytes))
        try stepDone(stmt)
    }

    private func recordApp(bucket: Int64, appID: Int64, sample: AppUsageSample) throws {
        let stmt = try prepare("""
            INSERT INTO sample_app (bucket, app_id, rx_bytes, tx_bytes)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(bucket, app_id) DO UPDATE SET
              rx_bytes = rx_bytes + excluded.rx_bytes,
              tx_bytes = tx_bytes + excluded.tx_bytes;
            """)
        defer { sqlite3_finalize(stmt) }
        bindInt(stmt, 1, bucket)
        bindInt(stmt, 2, appID)
        bindInt(stmt, 3, Int64(bitPattern: sample.rxBytes))
        bindInt(stmt, 4, Int64(bitPattern: sample.txBytes))
        try stepDone(stmt)
    }

    private func upsertApp(_ identity: AppIdentity) throws -> Int64 {
        let stmt = try prepare("""
            INSERT INTO app (executable, bundle_id, display_name)
            VALUES (?, ?, ?)
            ON CONFLICT(executable) DO UPDATE SET
              bundle_id = excluded.bundle_id,
              display_name = excluded.display_name
            RETURNING id;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, identity.executable)
        bindTextOrNull(stmt, 2, identity.bundleID)
        bindText(stmt, 3, identity.displayName)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw StoreError.exec("app upsert: \(String(cString: sqlite3_errmsg(db)))")
        }
        return sqlite3_column_int64(stmt, 0)
    }

    // MARK: - Queries

    /// System (or single-interface) throughput per bucket over a date range.
    ///
    /// `bucketMinutes` rolls minute buckets up into coarser ones (e.g. 60 for
    /// hourly, 1440 for daily) so a caller querying a long range — a week or a
    /// month of retention — gets back a chart-sized number of points instead
    /// of one row per minute. Rolling up is done in SQL (integer division on
    /// the indexed `bucket` column), not by pulling every row into Swift.
    /// `bucketMinutes` is internal, code-supplied (never user input), so it's
    /// interpolated directly rather than bound — consistent with `prune(before:)`
    /// below.
    public func systemUsage(from: Date, to: Date, interface: String? = nil, bucketMinutes: Int64 = 1) throws -> [UsageBucket] {
        let size = max(1, bucketMinutes)
        let sql = """
            SELECT (bucket / \(size)) * \(size) AS bucket_group,
                   SUM(rx_bytes), SUM(tx_bytes)
            FROM sample_interface
            WHERE bucket BETWEEN ? AND ?
            \(interface != nil ? "AND interface = ?" : "")
            GROUP BY bucket_group ORDER BY bucket_group;
            """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindRange(stmt, from: from, to: to)
        if let interface { bindText(stmt, 3, interface) }

        var result: [UsageBucket] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(UsageBucket(
                start: TimeBucket.start(of: sqlite3_column_int64(stmt, 0)),
                rxBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 1)),
                txBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 2))))
        }
        return result
    }

    /// Total bytes over a range (optionally one interface).
    public func totalUsage(from: Date, to: Date, interface: String? = nil) throws -> (rxBytes: UInt64, txBytes: UInt64) {
        let sql = """
            SELECT COALESCE(SUM(rx_bytes),0), COALESCE(SUM(tx_bytes),0) FROM sample_interface
            WHERE bucket BETWEEN ? AND ?
            \(interface != nil ? "AND interface = ?" : "");
            """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindRange(stmt, from: from, to: to)
        if let interface { bindText(stmt, 3, interface) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
        return (UInt64(bitPattern: sqlite3_column_int64(stmt, 0)),
                UInt64(bitPattern: sqlite3_column_int64(stmt, 1)))
    }

    /// Start of the oldest recorded bucket, or nil if nothing is recorded yet.
    public func earliestSample() throws -> Date? {
        let stmt = try prepare("SELECT MIN(bucket) FROM sample_interface;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return TimeBucket.start(of: sqlite3_column_int64(stmt, 0))
    }

    /// Distinct interfaces seen in the store.
    public func interfaces() throws -> [String] {
        let stmt = try prepare("SELECT DISTINCT interface FROM sample_interface ORDER BY interface;")
        defer { sqlite3_finalize(stmt) }
        var result: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = text(stmt, 0) { result.append(name) }
        }
        return result
    }

    /// Top apps by total bytes over a range.
    public func appUsage(from: Date, to: Date, limit: Int = 100) throws -> [AppUsage] {
        let stmt = try prepare("""
            SELECT a.executable, a.bundle_id, a.display_name,
                   SUM(s.rx_bytes), SUM(s.tx_bytes)
            FROM sample_app s JOIN app a ON a.id = s.app_id
            WHERE s.bucket BETWEEN ? AND ?
            GROUP BY s.app_id
            ORDER BY SUM(s.rx_bytes + s.tx_bytes) DESC
            LIMIT ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindRange(stmt, from: from, to: to)
        bindInt(stmt, 3, Int64(limit))

        var result: [AppUsage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let identity = AppIdentity(
                executable: text(stmt, 0) ?? "",
                bundleID: text(stmt, 1),
                displayName: text(stmt, 2) ?? "")
            result.append(AppUsage(
                identity: identity,
                rxBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
                txBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 4))))
        }
        return result
    }

    /// Per-bucket history for one app (by executable identity).
    public func appHistory(executable: String, from: Date, to: Date) throws -> [UsageBucket] {
        let stmt = try prepare("""
            SELECT s.bucket, s.rx_bytes, s.tx_bytes
            FROM sample_app s JOIN app a ON a.id = s.app_id
            WHERE a.executable = ? AND s.bucket BETWEEN ? AND ?
            ORDER BY s.bucket;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, executable)
        bindInt(stmt, 2, TimeBucket.index(for: from))
        bindInt(stmt, 3, TimeBucket.index(for: to))

        var result: [UsageBucket] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(UsageBucket(
                start: TimeBucket.start(of: sqlite3_column_int64(stmt, 0)),
                rxBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 1)),
                txBytes: UInt64(bitPattern: sqlite3_column_int64(stmt, 2))))
        }
        return result
    }

    // MARK: - Maintenance

    /// Delete samples older than `date`, and any apps left with no samples.
    public func prune(before date: Date) throws {
        let cutoff = TimeBucket.index(for: date)
        try exec("DELETE FROM sample_interface WHERE bucket < \(cutoff);")
        try exec("DELETE FROM sample_app WHERE bucket < \(cutoff);")
        let ms = Int64(date.timeIntervalSince1970 * 1000)
        try exec("DELETE FROM peer_total WHERE start_ms < \(ms);")
        try exec("DELETE FROM peer_usage WHERE start_ms < \(ms);")
        try exec("DELETE FROM wifi_usage WHERE day < \(cutoff);")
        try exec("DELETE FROM app WHERE id NOT IN (SELECT DISTINCT app_id FROM sample_app);")
    }

    /// Reclaim space (run occasionally, not on the hot path).
    public func vacuum() throws { try exec("VACUUM;") }

    // MARK: - Instance SQLite wrappers (isolated; delegate to file helpers)

    func exec(_ sql: String) throws { try sqlExec(db, sql) }
    func prepare(_ sql: String) throws -> OpaquePointer { try sqlPrepare(db, sql) }

    func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw StoreError.exec("step: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    func bindInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(stmt, index, value)
    }
    func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }
    func bindTextOrNull(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, sqliteTransient) }
        else { sqlite3_bind_null(stmt, index) }
    }
    private func bindRange(_ stmt: OpaquePointer, from: Date, to: Date) {
        bindInt(stmt, 1, TimeBucket.index(for: from))
        bindInt(stmt, 2, TimeBucket.index(for: to))
    }
    func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: cString)
    }
}

// MARK: - Non-isolated SQLite primitives (usable from init)

private func sqlExec(_ db: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "unknown"
        sqlite3_free(error)
        throw HistoryStore.StoreError.exec(message)
    }
}

private func sqlPrepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
        throw HistoryStore.StoreError.prepare(String(cString: sqlite3_errmsg(db)))
    }
    return stmt
}

private func sqlUserVersion(_ db: OpaquePointer) throws -> Int64 {
    let stmt = try sqlPrepare(db, "PRAGMA user_version;")
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return sqlite3_column_int64(stmt, 0)
}

private func sqlConfigure(_ db: OpaquePointer) throws {
    try sqlExec(db, "PRAGMA journal_mode = WAL;")
    try sqlExec(db, "PRAGMA synchronous = NORMAL;")
    try sqlExec(db, "PRAGMA foreign_keys = ON;")
    try sqlExec(db, "PRAGMA busy_timeout = 3000;")
}

private func sqlMigrate(_ db: OpaquePointer) throws {
    var version = try sqlUserVersion(db)
    while version < HistoryStore.migrations.count {
        try sqlExec(db, "BEGIN;")
        do {
            try sqlExec(db, HistoryStore.migrations[Int(version)])
            version += 1
            try sqlExec(db, "PRAGMA user_version = \(version);")
            try sqlExec(db, "COMMIT;")
        } catch {
            try? sqlExec(db, "ROLLBACK;")
            throw error
        }
    }
}
