import CryptoKit
import Foundation
import Testing
@testable import NetPeekCore

@Suite("Auto-update policy and verification")
struct UpdatePolicyTests {

    private static let os14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 0)

    private func manifest(_ v: String, consent: Bool? = nil, minOS: String? = nil) -> UpdateManifest {
        UpdateManifest(version: v, url: URL(string: "https://example.com/a.zip")!,
                       sha256: "", signature: "", requiresConsent: consent,
                       minimumSystemVersion: minOS)
    }

    private func decide(_ cur: String, _ m: UpdateManifest, auto: Bool = true) -> UpdateDecision {
        UpdatePolicy.decide(current: SemanticVersion(cur)!, manifest: m,
                            autoInstallPatches: auto, systemVersion: Self.os14)
    }

    @Test("parses and orders versions")
    func versions() {
        #expect(SemanticVersion("v0.2.1")! == SemanticVersion(major: 0, minor: 2, patch: 1))
        #expect(SemanticVersion("0.3")!.patch == 0)
        #expect(SemanticVersion("0.3.0-beta")! < SemanticVersion("0.3.0")!)
        #expect(SemanticVersion("0.2.9")! < SemanticVersion("0.2.10")!)
        #expect(SemanticVersion("abc") == nil)
        #expect(SemanticVersion("1.2.3.4") == nil)
    }

    @Test("patch bump installs silently")
    func patch() {
        #expect(decide("0.2.1", manifest("0.2.2")) == .installSilently(SemanticVersion("0.2.2")!))
    }

    @Test("minor and major bumps notify")
    func bigger() {
        #expect(decide("0.2.1", manifest("0.3.0")) == .notifyUser(SemanticVersion("0.3.0")!))
        #expect(decide("0.2.1", manifest("1.0.0")) == .notifyUser(SemanticVersion("1.0.0")!))
    }

    @Test("patch notifies when silent installs are off or the release asks for consent")
    func consent() {
        #expect(decide("0.2.1", manifest("0.2.2"), auto: false) == .notifyUser(SemanticVersion("0.2.2")!))
        #expect(decide("0.2.1", manifest("0.2.2", consent: true)) == .notifyUser(SemanticVersion("0.2.2")!))
    }

    @Test("same, older, or unparseable versions are up to date")
    func upToDate() {
        #expect(decide("0.2.1", manifest("0.2.1")) == .upToDate)
        #expect(decide("0.2.1", manifest("0.2.0")) == .upToDate)
        #expect(decide("0.2.1", manifest("garbage")) == .upToDate)
    }

    @Test("too-old macOS is reported, not installed")
    func minOS() {
        #expect(decide("0.2.1", manifest("0.2.2", minOS: "15.0")) == .unsupportedSystem(SemanticVersion("0.2.2")!))
    }

    @Test("verifies checksum and Ed25519 signature")
    func verify() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let data = Data("netpeek-update".utf8)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var m = manifest("0.2.2")
        m.sha256 = sha
        m.signature = try key.signature(for: data).base64EncodedString()
        try UpdateVerifier.verify(data: data, manifest: m, publicKeyBase64: pub)

        #expect(throws: UpdateVerifier.Failure.checksumMismatch) {
            try UpdateVerifier.verify(data: Data("tampered".utf8), manifest: m, publicKeyBase64: pub)
        }
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(throws: UpdateVerifier.Failure.badSignature) {
            try UpdateVerifier.verify(data: data, manifest: m, publicKeyBase64: other)
        }
    }

    @Test("manifest decodes from JSON")
    func decodes() throws {
        let json = #"{"version":"0.2.2","url":"https://x/y.zip","sha256":"ab","signature":"cd","notes":"Fixes"}"#
        let m = try JSONDecoder().decode(UpdateManifest.self, from: Data(json.utf8))
        #expect(m.version == "0.2.2" && m.notes == "Fixes" && m.requiresConsent == nil)
    }
}
