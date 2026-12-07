// EdDSA (ed25519) helper for scripts/release/dry-run.sh, via CryptoKit. Never used for real release keys.
//   swift ed25519.swift generate PRIVATE_OUT PUBLIC_OUT   (base64 seed, as Sparkle's generate_keys -x exports)
//   swift ed25519.swift verify PUBLIC_BASE64 SIGNATURE_BASE64 FILE
import CryptoKit
import Foundation

let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "generate":
    let k = Curve25519.Signing.PrivateKey()
    try k.rawRepresentation.base64EncodedString().write(toFile: a[2], atomically: true, encoding: .utf8)
    try k.publicKey.rawRepresentation.base64EncodedString().write(toFile: a[3], atomically: true, encoding: .utf8)
case "verify":
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: a[2])!)
    let ok = key.isValidSignature(Data(base64Encoded: a[3])!, for: try Data(contentsOf: URL(fileURLWithPath: a[4])))
    print(ok ? "signature valid" : "signature INVALID")
    exit(ok ? 0 : 1)
default:
    print("usage: ed25519.swift generate PRIV PUB | verify PUB SIG FILE")
    exit(2)
}
