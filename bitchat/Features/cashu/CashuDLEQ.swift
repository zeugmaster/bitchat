//
// CashuDLEQ.swift
// bitchat
//
// Offline NUT-12 DLEQ verification: proves a proof was signed by the mint key
// `A` without contacting the mint. CDK's own verify needs the network after a
// cold start, which defeats offline receive, so this is done locally against
// keys cached in the wallet database.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import P256K

enum CashuDLEQ {
    private typealias Point = P256K.Signing.PublicKey

    /// Verifies the DLEQ carried by a proof (`e`, `s`, `r` hex scalars) against
    /// the mint public key `mintKeyHex` for that proof's amount.
    static func verify(secret: String, cHex: String, eHex: String, sHex: String, rHex: String, mintKeyHex: String) -> Bool {
        guard let c = Data(hexString: cHex), let a = Data(hexString: mintKeyHex),
              let e = Data(hexString: eHex), let s = Data(hexString: sHex), let r = Data(hexString: rHex),
              e.count == 32, s.count == 32, r.count == 32 else { return false }
        do {
            let A = try Point(dataRepresentation: a, format: .compressed)
            let C = try Point(dataRepresentation: c, format: .compressed)
            let Y = try hashToCurve(Data(secret.utf8))
            // Re-blind: C' = C + r·A, B' = Y + r·G
            let cBlind = try C.combine([A.multiply(Array(r))])
            let bBlind = try Y.combine([generatorTimes(r)])
            // R1 = s·G − e·A, R2 = s·B' − e·C'
            let r1 = try generatorTimes(s).combine([A.multiply(Array(e)).negation])
            let r2 = try bBlind.multiply(Array(s)).combine([cBlind.multiply(Array(e)).negation])
            return hashE([r1, r2, A, cBlind]) == e
        } catch {
            return false
        }
    }

    private static func generatorTimes(_ scalar: Data) throws -> Point {
        try P256K.Signing.PrivateKey(dataRepresentation: scalar).publicKey
    }

    /// NUT-00 hash_to_curve.
    private static func hashToCurve(_ message: Data) throws -> Point {
        let msgHash = Data(SHA256.hash(data: Data("Secp256k1_HashToCurve_Cashu_".utf8) + message))
        for counter in UInt32(0)..<65_536 {
            let hash = SHA256.hash(data: msgHash + withUnsafeBytes(of: counter.littleEndian) { Data($0) })
            if let point = try? Point(dataRepresentation: Data([0x02]) + Data(hash), format: .compressed) {
                return point
            }
        }
        throw CocoaError(.coderInvalidValue)
    }

    /// NUT-12 hash_e: SHA-256 over the concatenated hex of the uncompressed points.
    private static func hashE(_ points: [Point]) -> Data {
        let hex = points.map { $0.uncompressedRepresentation.hexEncodedString() }.joined()
        return Data(SHA256.hash(data: Data(hex.utf8)))
    }
}
