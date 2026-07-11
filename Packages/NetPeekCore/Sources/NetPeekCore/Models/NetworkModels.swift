import Darwin
import Foundation

/// Live network usage for one remote host (a peer IP now; reverse-DNS
/// hostnames arrive in M2.5, a service catalog and DB-backed host history
/// later). `country`/`asn` are reserved for future geo/ASN enrichment and
/// are nil until then — present now so the model needn't reshape.
public struct HostUsage: Identifiable, Sendable, Hashable {
    /// The remote peer identity — currently an IP address string.
    public let host: String
    /// Reverse-DNS hostname / service name, once resolved. nil for now.
    public let hostname: String?
    public let rxRate: Double
    public let txRate: Double
    /// Reserved for future enrichment (nullable, not yet populated).
    public let country: String?
    public let asn: String?

    public var id: String { host }
    public var totalRate: Double { rxRate + txRate }
    /// Best label available: resolved hostname if present, else the IP.
    public var displayName: String { hostname ?? host }

    public init(
        host: String, hostname: String? = nil, rxRate: Double, txRate: Double,
        country: String? = nil, asn: String? = nil
    ) {
        self.host = host
        self.hostname = hostname
        self.rxRate = rxRate
        self.txRate = txRate
        self.country = country
        self.asn = asn
    }
}

/// One live connection (flow) with full metadata, for the connection
/// inspector (M2.5). Assembled from ntstat flow data. Fields the inspector
/// will fill progressively (`remoteHostname`, `tcpState`) and future-use
/// enrichment (`country`, `asn`) are nullable so the model is stable.
public struct ConnectionDetail: Identifiable, Sendable, Hashable {
    /// Kernel source reference — a stable per-flow id.
    public let id: UInt64
    public let pid: pid_t
    public let transport: TransportProtocol
    public let localPort: UInt16
    public let remoteAddress: String
    public let remotePort: UInt16
    public let remoteHostname: String?
    /// Human-readable TCP state (e.g. "ESTABLISHED"); nil for UDP/unknown.
    public let tcpState: String?
    /// Cumulative bytes for the flow.
    public let rxBytes: UInt64
    public let txBytes: UInt64
    /// Bytes/sec over the sampling interval.
    public let rxRate: Double
    public let txRate: Double
    /// When the flow was first observed (for duration). nil if unknown.
    public let openedAt: Date?
    /// Reserved for future geo/ASN enrichment (nullable).
    public let country: String?
    public let asn: String?

    public var totalRate: Double { rxRate + txRate }
    public var totalBytes: UInt64 { rxBytes &+ txBytes }
    public var displayHost: String { remoteHostname ?? remoteAddress }

    public init(
        id: UInt64, pid: pid_t, transport: TransportProtocol,
        localPort: UInt16, remoteAddress: String, remotePort: UInt16,
        remoteHostname: String? = nil, tcpState: String? = nil,
        rxBytes: UInt64, txBytes: UInt64, rxRate: Double, txRate: Double,
        openedAt: Date? = nil, country: String? = nil, asn: String? = nil
    ) {
        self.id = id
        self.pid = pid
        self.transport = transport
        self.localPort = localPort
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
        self.remoteHostname = remoteHostname
        self.tcpState = tcpState
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.rxRate = rxRate
        self.txRate = txRate
        self.openedAt = openedAt
        self.country = country
        self.asn = asn
    }

    /// A copy with the TCP state and/or resolved hostname filled in.
    public func enriched(tcpState: String? = nil, remoteHostname: String? = nil) -> ConnectionDetail {
        ConnectionDetail(
            id: id, pid: pid, transport: transport, localPort: localPort,
            remoteAddress: remoteAddress, remotePort: remotePort,
            remoteHostname: remoteHostname ?? self.remoteHostname,
            tcpState: tcpState ?? self.tcpState,
            rxBytes: rxBytes, txBytes: txBytes, rxRate: rxRate, txRate: txRate,
            openedAt: openedAt, country: country, asn: asn)
    }
}

/// Live network usage for one process, aggregated from its flows.
public struct ProcessUsage: Identifiable, Sendable, Hashable {
    public var id: pid_t { pid }
    public let pid: pid_t
    /// Process name from the flow descriptor (e.g. "com.apple.WebKit.Net").
    /// The app layer resolves this to a display name + icon via the pid.
    public let name: String
    /// Bytes per second, averaged over the sampling interval.
    public let rxRate: Double
    public let txRate: Double
    /// Raw bytes transferred during the sampling interval (the deltas the
    /// rates are derived from) — used to accrue history without re-deriving.
    public let rxBytes: UInt64
    public let txBytes: UInt64
    /// Number of active flows contributing to this process.
    public let flowCount: Int
    /// Per-remote-host breakdown, sorted by total rate descending.
    public let hosts: [HostUsage]

    public var totalRate: Double { rxRate + txRate }

    public init(
        pid: pid_t, name: String, rxRate: Double, txRate: Double,
        rxBytes: UInt64 = 0, txBytes: UInt64 = 0,
        flowCount: Int, hosts: [HostUsage] = []
    ) {
        self.pid = pid
        self.name = name
        self.rxRate = rxRate
        self.txRate = txRate
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.flowCount = flowCount
        self.hosts = hosts
    }
}

/// One coherent reading of network state: system-wide throughput plus the
/// per-process breakdown, taken at `timestamp`.
public struct NetworkSnapshot: Sendable {
    public let timestamp: ContinuousClock.Instant
    /// System-wide rates across physical interfaces (loopback excluded).
    public let systemRxRate: Double
    public let systemTxRate: Double
    /// Per-process usage, sorted by total rate descending.
    public let processes: [ProcessUsage]
    /// Per-interface byte deltas this interval (non-loopback) — for history.
    public let interfaceDeltas: [InterfaceUsageSample]

    public init(
        timestamp: ContinuousClock.Instant,
        systemRxRate: Double,
        systemTxRate: Double,
        processes: [ProcessUsage],
        interfaceDeltas: [InterfaceUsageSample] = []
    ) {
        self.timestamp = timestamp
        self.systemRxRate = systemRxRate
        self.systemTxRate = systemTxRate
        self.processes = processes
        self.interfaceDeltas = interfaceDeltas
    }

    public static func empty(at timestamp: ContinuousClock.Instant) -> NetworkSnapshot {
        NetworkSnapshot(timestamp: timestamp, systemRxRate: 0, systemTxRate: 0, processes: [])
    }
}

/// Identity of a flow's owning process plus its endpoints, parsed from an
/// ntstat source descriptor.
public struct FlowDescriptor: Sendable, Hashable {
    public let pid: pid_t
    public let processName: String
    /// Remote peer IP (v4 or v6), if the descriptor carried a usable address.
    public let remoteAddress: String?
    public let remotePort: UInt16?
    public let localPort: UInt16?

    public init(
        pid: pid_t, processName: String,
        remoteAddress: String? = nil, remotePort: UInt16? = nil, localPort: UInt16? = nil
    ) {
        self.pid = pid
        self.processName = processName
        self.remoteAddress = remoteAddress
        self.remotePort = remotePort
        self.localPort = localPort
    }
}
