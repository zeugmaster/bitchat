//
// CashuWalletTests.swift
// bitchatTests
//
// Denomination inventory, exact selection, fee and token round-trip logic.
// This is free and unencumbered software released into the public domain.
//

import Cdk
import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct CashuWalletTests {
    @Test func crashAfterOutboxReservationCannotSpendCoinsAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mint = CashuWallet.mintURL
        let host = try #require(URL(string: mint)?.host)
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-\(host).sqlite").path))
        let proof = Proof(amount: Amount(value: 8), secret: "synthetic-reservation", c: "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
            keysetId: "0000000000000000", witness: nil, dleq: ProofDleq(e: String(repeating: "0", count: 63) + "1", s: String(repeating: "0", count: 63) + "1", r: String(repeating: "0", count: 63) + "1"), p2pkE: nil)
        let y = try PublicKey(hex: proofY(proof: proof))
        try await db.updateProofs(added: [ProofInfo(proof: proof, y: y, mintUrl: MintUrl(url: mint), state: .unspent,
            spendingCondition: nil, unit: .sat, usedByOperation: nil, createdByOperation: nil)], removedYs: [])
        let wallet = CashuWallet(keychain: MockKeychain(), directory: directory)
        #expect(try await wallet.summary().balance == 8)
        // Simulate a crash between the durable outbox write and removal of the original proof.
        let token = CashuWallet.encodeToken(mint: mint, proofs: [proof])
        try await wallet.setOutbox(id: "reserved", data: JSONEncoder().encode(CashuOutgoing(peerKey: Data(repeating: 1, count: 32), token: token)))
        #expect(try await wallet.summary().balance == 0)
        do {
            _ = try await wallet.takeToken(amount: 8, id: "second", receiverKey: Data(repeating: 2, count: 32))
            Issue.record("reserved coins were available for a second payment")
        } catch CashuWallet.WalletError.noExactChange { }
        await wallet.markDelivered(id: "reserved")
        #expect(try await wallet.summary().balance == 0)
        #expect(await wallet.undelivered().isEmpty)
        #expect(try await db.getProofsByYs(ys: [y]).isEmpty)

        // Even two interleaved actor calls must reserve the next proof only once.
        let next = Proof(amount: proof.amount, secret: "synthetic-concurrent", c: proof.c, keysetId: proof.keysetId,
                         witness: nil, dleq: proof.dleq, p2pkE: nil)
        let nextY = try PublicKey(hex: proofY(proof: next))
        try await db.updateProofs(added: [ProofInfo(proof: next, y: nextY, mintUrl: MintUrl(url: mint), state: .unspent,
            spendingCondition: nil, unit: .sat, usedByOperation: nil, createdByOperation: nil)], removedYs: [])
        let debits = await withTaskGroup(of: Bool.self) { group in
            for id in ["first", "second"] {
                group.addTask { (try? await wallet.takeToken(amount: 8, id: id, receiverKey: Data(repeating: 3, count: 32))) != nil }
            }
            var successes = 0
            for await success in group where success { successes += 1 }
            return successes
        }
        #expect(debits == 1)

        // Pending token and its bound receipt share one write, before the seen index is updated.
        let sender = Data(repeating: 4, count: 32)
        let receipt = Data(SHA256.hash(data: sender + Data(token.utf8)))
        let pending = CashuWallet.Pending(id: "received", token: token, sender: "synthetic", amount: 8, receipt: receipt)
        try await db.kvWrite(primaryNamespace: "bitchat", secondaryNamespace: "pending", key: pending.id,
                             value: JSONEncoder().encode(pending))
        #expect(try await wallet.hasReceived(id: pending.id, token: token, senderKey: sender))
        #expect(try await !wallet.hasReceived(id: pending.id, token: token, senderKey: Data(repeating: 5, count: 32)))
        #expect(try await !wallet.hasReceived(id: pending.id, token: token + "changed", senderKey: sender))
    }

    @Test func splitTargetBuildsCompleteSets() {
        // Empty wallet, 2100 sat: two full 1…512 sets, mint splits the 54 left over.
        let target = CashuWallet.splitTarget(incoming: 2100, have: [:])
        #expect(target.sorted() == (CashuWallet.setAmounts + CashuWallet.setAmounts).sorted())
        // Below one set nothing is forced.
        #expect(CashuWallet.splitTarget(incoming: 500, have: [:]).isEmpty)
    }

    @Test func splitTargetOnlyFillsWhatIsMissing() {
        // One set minus the 64 and the 1; receiving 100 restores both.
        var have = Dictionary(uniqueKeysWithValues: CashuWallet.setAmounts.map { ($0, 1) })
        have[64] = nil
        have[1] = nil
        #expect(CashuWallet.splitTarget(incoming: 100, have: have).sorted() == [1, 64])
        // Too little to complete the set: nothing is forced.
        #expect(CashuWallet.splitTarget(incoming: 40, have: have).isEmpty)
    }

    @Test func oneSetPaysEveryAmountExactly() {
        let amounts = CashuWallet.setAmounts
        for amount in 1...CashuWallet.maxOfflineAmount {
            let picked = CashuWallet.selectExact(amount: amount, from: amounts)
            #expect(picked?.reduce(0) { $0 + amounts[$1] } == amount)
        }
        #expect(CashuWallet.selectExact(amount: 1024, from: amounts) == nil)
        #expect(CashuWallet.selectExact(amount: 3, from: [2, 2, 4]) == nil)
        #expect(CashuWallet.selectExact(amount: 12, from: [4, 4, 4, 8])?.count == 2)
    }

    @Test func feeRoundsUpPerBatch() {
        #expect(CashuWallet.fee(proofCount: 1, feePpk: 150) == 1)
        #expect(CashuWallet.fee(proofCount: 6, feePpk: 150) == 1)
        #expect(CashuWallet.fee(proofCount: 7, feePpk: 150) == 2)
        #expect(CashuWallet.fee(proofCount: 3, feePpk: 0) == 0)
    }

    @Test func tokenRoundTripsAndIsReadableByTheChipDecoder() throws {
        let proofs = [8, 2].map {
            Proof(amount: Amount(value: $0), secret: "s\($0)", c: "02ab", keysetId: "01ff", witness: nil,
                  dleq: ProofDleq(e: "0e", s: "05", r: "0a"), p2pkE: nil)
        }
        let token = CashuWallet.encodeToken(mint: "https://mint.example", proofs: proofs)
        let decoded = try #require(CashuWallet.decodeToken(token))
        #expect(decoded.mint == "https://mint.example")
        #expect(decoded.proofs == proofs)
        #expect(CashuTokenDecoder.decode(token, strict: true)?.amount == 10)
        #expect(CashuWallet.decodeToken("cashuBabc") == nil)
        #expect(CashuWallet.decodeToken("cashuA!!") == nil)
    }
}
