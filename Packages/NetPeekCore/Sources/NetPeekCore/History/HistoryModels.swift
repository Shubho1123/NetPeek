import Foundation

/// Stable identity of an application for history, independent of pid (which
/// is reused). Keyed by executable path; bundle id and display name travel
/// with it for presentation.
public struct AppIdentity: Sendable, Hashable {
    public let executable: String
    public let bundleID: String?
    public let displayName: String

    public init(executable: String, bundleID: String? = nil, displayName: String) {
        self.executable = executable
        self.bundleID = bundleID
        self.displayName = displayName
    }
}

/// Bytes transferred during one time bucket (a minute, or a rolled-up range).
public struct UsageBucket: Sendable, Hashable {
    public let start: Date
    public let rxBytes: UInt64
    public let txBytes: UInt64

    public var totalBytes: UInt64 { rxBytes &+ txBytes }

    public init(start: Date, rxBytes: UInt64, txBytes: UInt64) {
        self.start = start
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

/// Total usage for one app across a queried range.
public struct AppUsage: Sendable, Hashable {
    public let identity: AppIdentity
    public let rxBytes: UInt64
    public let txBytes: UInt64

    public var totalBytes: UInt64 { rxBytes &+ txBytes }

    public init(identity: AppIdentity, rxBytes: UInt64, txBytes: UInt64) {
        self.identity = identity
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

// MARK: - Recording input

/// One interface's bytes for a bucket (loopback excluded by the recorder).
public struct InterfaceUsageSample: Sendable, Hashable {
    public let interface: String
    public let rxBytes: UInt64
    public let txBytes: UInt64

    public init(interface: String, rxBytes: UInt64, txBytes: UInt64) {
        self.interface = interface
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

/// One app's bytes for a bucket.
public struct AppUsageSample: Sendable, Hashable {
    public let identity: AppIdentity
    public let rxBytes: UInt64
    public let txBytes: UInt64

    public init(identity: AppIdentity, rxBytes: UInt64, txBytes: UInt64) {
        self.identity = identity
        self.rxBytes = rxBytes
        self.txBytes = txBytes
    }
}

// MARK: - Time buckets

/// Minute-granularity bucketing shared by the store and recorder.
public enum TimeBucket {
    public static let secondsPerBucket: Int64 = 60

    /// The bucket index (epoch minute) containing `date`.
    public static func index(for date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970).rounded(.down)) / secondsPerBucket
    }

    /// The start `Date` of a bucket index.
    public static func start(of index: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(index * secondsPerBucket))
    }
}
