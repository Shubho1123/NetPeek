import CryptoKit
import Foundation

/// The locking used between NetPeek and Flux. See docs/SYNC-PLAN.md; the
/// Android side must produce byte-identical results (there are test values).
public enum SyncCrypto {
    public enum Failure: Error { case badMessage, tooLarge, unknownPhone }

    public static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    static func derive(_ secret: Data, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                               info: Data(info.utf8), outputByteCount: 32)
    }

    /// One direction of a live connection: AES-256-GCM with a counter nonce,
    /// so a repeated, dropped or reordered frame fails to open.
    struct Lane {
        let key: SymmetricKey
        private var counter: UInt64 = 0
        init(key: SymmetricKey) { self.key = key }

        private mutating func nextNonce() throws -> AES.GCM.Nonce {
            defer { counter += 1 }
            return try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
        }
        mutating func seal(_ plain: Data) throws -> Data {
            let box = try AES.GCM.seal(plain, using: key, nonce: nextNonce())
            return box.ciphertext + box.tag
        }
        mutating func open(_ sealed: Data) throws -> Data {
            guard sealed.count >= 16 else { throw Failure.badMessage }
            return try AES.GCM.open(.init(nonce: nextNonce(), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)), using: key)
        }
    }

    static func lanes(secret: Data, phoneHello: Data, macHello: Data) -> (fromPhone: Lane, toPhone: Lane) {
        let salt = Data(SHA256.hash(data: phoneHello + macHello))
        return (Lane(key: derive(secret, salt: salt, info: "netpeek-flux/1 phone-to-mac")),
                Lane(key: derive(secret, salt: salt, info: "netpeek-flux/1 mac-to-phone")))
    }
}

extension Data {
    public var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
