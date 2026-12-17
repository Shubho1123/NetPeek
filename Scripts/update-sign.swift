// Release-key tool for NetPeek auto-updates (Ed25519 via CryptoKit).
//
//   swift Scripts/update-sign.swift keygen
//       Creates the private key at ~/.config/netpeek/update_ed25519.key
//       (mode 600, never commit it) and prints the public key to put in
//       NetPeek/UpdatePublicKey.swift.
//   swift Scripts/update-sign.swift sign <file>
//       Prints the base64 signature of <file>.
import CryptoKit
import Foundation

let keyURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/netpeek/update_ed25519.key")

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "keygen":
    if FileManager.default.fileExists(atPath: keyURL.path) {
        fail("\(keyURL.path) already exists; refusing to overwrite the release key")
    }
    let key = Curve25519.Signing.PrivateKey()
    try FileManager.default.createDirectory(
        at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    try key.rawRepresentation.base64EncodedString()
        .write(to: keyURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard args.count == 3 else { fail("usage: sign <file>") }
    guard let b64 = try? String(contentsOf: keyURL, encoding: .utf8),
          let raw = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("no release key at \(keyURL.path); run keygen first") }
    let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    print(try key.signature(for: data).base64EncodedString())
default:
    fail("usage: update-sign.swift keygen | sign <file>")
}
