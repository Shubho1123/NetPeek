import CryptoKit
import Foundation

/// A `MAJOR.MINOR.PATCH[-prerelease]` version. Prerelease tags are kept for
/// display and ordering (`0.3.0-beta < 0.3.0`) but never change the update
/// *kind*, which is decided by which numeric component moved.
public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    /// Parses "0.2.1", "v0.2.1", "0.2.1-beta", "0.3". Returns nil otherwise.
    public init?(_ string: String) {
        var s = string.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let parts = s.split(separator: "-", maxSplits: 1)
        guard let core = parts.first else { return nil }
        let nums = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(nums.count) else { return nil }
        let ints = nums.compactMap { Int($0) }
        guard ints.count == nums.count, ints.allSatisfy({ $0 >= 0 }) else { return nil }
        self.init(
            major: ints[0], minor: ints[1], patch: ints.count == 3 ? ints[2] : 0,
            prerelease: parts.count == 2 ? String(parts[1]) : nil)
    }

    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.map { "-\($0)" } ?? "")
    }

    public static func < (a: Self, b: Self) -> Bool {
        if a.major != b.major { return a.major < b.major }
        if a.minor != b.minor { return a.minor < b.minor }
        if a.patch != b.patch { return a.patch < b.patch }
        switch (a.prerelease, b.prerelease) {
        case (nil, nil): return false
        case (nil, _): return false          // release > prerelease
        case (_, nil): return true
        case let (x?, y?): return x.compare(y, options: .numeric) == .orderedAscending
        }
    }
}

/// The release feed, published as `update.json` next to each GitHub release.
public struct UpdateManifest: Codable, Sendable, Equatable {
    public var version: String
    /// HTTPS URL of the zipped `NetPeek.app`.
    public var url: URL
    /// Lowercase hex SHA-256 of the zip.
    public var sha256: String
    /// Base64 Ed25519 signature of the zip bytes.
    public var signature: String
    public var notes: String?
    /// Publisher override: always ask the user, even for a patch.
    public var requiresConsent: Bool?
    /// Oldest macOS the build runs on, e.g. "14.0".
    public var minimumSystemVersion: String?

    public init(version: String, url: URL, sha256: String, signature: String,
                notes: String? = nil, requiresConsent: Bool? = nil,
                minimumSystemVersion: String? = nil) {
        self.version = version
        self.url = url
        self.sha256 = sha256
        self.signature = signature
        self.notes = notes
        self.requiresConsent = requiresConsent
        self.minimumSystemVersion = minimumSystemVersion
    }
}

public enum UpdateDecision: Equatable, Sendable {
    case upToDate
    /// Small (patch) update — install silently.
    case installSilently(SemanticVersion)
    /// Big (minor/major) update, or the user turned silent installs off —
    /// notify and wait for the user.
    case notifyUser(SemanticVersion)
    /// Newer, but this Mac's OS is too old for it.
    case unsupportedSystem(SemanticVersion)
}

public enum UpdatePolicy {
    /// Decides what to do with a manifest.
    /// - Patch bump (same major.minor) → silent, if `autoInstallPatches`.
    /// - Minor or major bump → always ask.
    /// - `requiresConsent` in the manifest → always ask.
    public static func decide(
        current: SemanticVersion,
        manifest: UpdateManifest,
        autoInstallPatches: Bool,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> UpdateDecision {
        guard let latest = SemanticVersion(manifest.version), latest > current else {
            return .upToDate
        }
        if let min = manifest.minimumSystemVersion.flatMap(SemanticVersion.init) {
            let os = SemanticVersion(major: systemVersion.majorVersion,
                                     minor: systemVersion.minorVersion,
                                     patch: systemVersion.patchVersion)
            if os < min { return .unsupportedSystem(latest) }
        }
        let isPatch = latest.major == current.major && latest.minor == current.minor
        if isPatch, autoInstallPatches, manifest.requiresConsent != true {
            return .installSilently(latest)
        }
        return .notifyUser(latest)
    }
}

public enum UpdateVerifier {
    public enum Failure: Error, Equatable {
        case checksumMismatch
        case badSignature
        case badPublicKey
    }

    /// Checks the zip against both the manifest checksum and the Ed25519
    /// signature made with the release key. Both must pass; the signature is
    /// what makes silent install safe, since the manifest and the zip come
    /// from the same place.
    public static func verify(data: Data, manifest: UpdateManifest, publicKeyBase64: String) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == manifest.sha256.lowercased() else { throw Failure.checksumMismatch }
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        else { throw Failure.badPublicKey }
        guard let sig = Data(base64Encoded: manifest.signature),
              key.isValidSignature(sig, for: data)
        else { throw Failure.badSignature }
    }
}
