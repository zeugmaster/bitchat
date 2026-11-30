//
// CashuWallet.swift
// bitchat
//
// Single-mint Cashu wallet on top of CDK, shaped for offline payments:
//  - proofs are kept in complete 1…512 denomination sets so exact amounts can
//    be paid without contacting the mint;
//  - sending removes the proofs from the database (no change, no reclaim);
//  - offline-received tokens are verified locally (NUT-12 DLEQ) and held as
//    pending until they can be swapped at the mint.
// There is deliberately no seed backup/restore: restoring would re-issue
// proofs this device already gave away.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Cdk
import Foundation
import CryptoKit

actor CashuWallet {
    static let shared = CashuWallet()

    /// One complete denomination set; its sum is the largest exact offline payment.
    static let setAmounts: [UInt64] = (0...9).map { UInt64(1) << $0 }
    static let maxOfflineAmount: UInt64 = setAmounts.reduce(0, +)

    static var mintURL: String {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "cashu.debugMintURL"), !override.isEmpty { return override }
        #endif
        return "https://mint.macadamia.cash"
    }

    enum WalletError: LocalizedError {
        case amountTooLarge, noExactChange, malformedToken, wrongMint, missingDLEQ, unknownKeyset, badMintSignature, duplicate

        var errorDescription: String? {
            switch self {
            case .amountTooLarge: "offline payments are limited to \(CashuWallet.maxOfflineAmount) sat"
            case .noExactChange: "can't make that exact amount from the ecash on this device — top up or settle while online"
            case .malformedToken: "malformed ecash token"
            case .wrongMint: "ecash is from a different mint"
            case .missingDLEQ: "ecash carries no mint signature proof"
            case .unknownKeyset: "mint keys not cached yet — open the wallet once while online"
            case .badMintSignature: "ecash is not signed by the mint"
            case .duplicate: "this ecash was already received"
            }
        }
    }

    /// An offline-received token waiting to be swapped at the mint.
    struct Pending: Codable, Equatable {
        let id: String
        let token: String
        let sender: String
        let amount: UInt64
        var doubleSpent = false
        var receipt: Data? = nil
    }

    struct Summary: Equatable {
        var balance: UInt64 = 0
        var pending: UInt64 = 0
        var doubleSpent: [Pending] = []
    }

    private static let mnemonicKey = "cashu.mnemonic"
    private static let keychainService = "chat.bitchat.cashu"
    private static let kvPrimary = "bitchat"

    private let keychain: KeychainManagerProtocol
    private let directory: URL
    // Actors can reenter at database awaits; serialize the whole balance-changing operation.
    private var mutating = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    private var opened: (wallet: Wallet, db: WalletDatabase)?

    init(keychain: KeychainManagerProtocol = KeychainManager(), directory: URL? = nil) {
        self.keychain = keychain
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cashu", isDirectory: true)
    }

    private func beginMutation() async {
        if mutating { await withCheckedContinuation { mutationWaiters.append($0) } }
        else { mutating = true }
    }

    private func endMutation() {
        if mutationWaiters.isEmpty { mutating = false }
        else { mutationWaiters.removeFirst().resume() }
    }

    // MARK: - Pure helpers

    /// Denominations to request for `incoming` sats so the wallet ends up with as
    /// many complete sets as its new total allows. The mint splits any remainder.
    static func splitTarget(incoming: UInt64, have: [UInt64: Int]) -> [UInt64] {
        let total = have.reduce(incoming) { $0 + $1.key * UInt64($1.value) }
        let sets = Int(total / maxOfflineAmount)
        var remaining = incoming
        var target: [UInt64] = []
        for amount in setAmounts.reversed() {
            var missing = sets - (have[amount] ?? 0)
            while missing > 0, remaining >= amount {
                target.append(amount)
                remaining -= amount
                missing -= 1
            }
        }
        return target
    }

    /// Indices of proofs summing exactly to `amount`. Mint denominations are powers
    /// of two, so largest-first finds an exact subset whenever one exists.
    static func selectExact(amount: UInt64, from amounts: [UInt64]) -> [Int]? {
        var remaining = amount
        var picked: [Int] = []
        for index in amounts.indices.sorted(by: { amounts[$0] > amounts[$1] }) where amounts[index] <= remaining {
            picked.append(index)
            remaining -= amounts[index]
        }
        return remaining == 0 ? picked : nil
    }

    /// Mint swap fee for spending `proofCount` inputs of a keyset.
    static func fee(proofCount: Int, feePpk: UInt64) -> UInt64 {
        (UInt64(proofCount) * feePpk + 999) / 1000
    }

    static func encodeToken(mint: String, proofs: [Proof]) -> String {
        let json: [String: Any] = ["unit": "sat", "token": [["mint": mint, "proofs": proofs.map { proof -> [String: Any] in
            var entry: [String: Any] = ["amount": proof.amount.value, "id": proof.keysetId, "secret": proof.secret, "C": proof.c]
            if let dleq = proof.dleq { entry["dleq"] = ["e": dleq.e, "s": dleq.s, "r": dleq.r] }
            return entry
        }]]]
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return "cashuA" + data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Parses a single-mint V3 (`cashuA`) token as produced by `encodeToken`.
    static func decodeToken(_ token: String) -> (mint: String, proofs: [Proof])? {
        guard token.hasPrefix("cashuA") else { return nil }
        var b64 = token.dropFirst(6).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["unit"] as? String ?? "sat") == "sat",
              let entries = json["token"] as? [[String: Any]], entries.count == 1,
              let mint = entries[0]["mint"] as? String,
              let rawProofs = entries[0]["proofs"] as? [[String: Any]], !rawProofs.isEmpty else { return nil }
        var proofs: [Proof] = []
        for raw in rawProofs {
            guard let amount = raw["amount"] as? UInt64, amount > 0, amount <= maxOfflineAmount,
                  let id = raw["id"] as? String, let secret = raw["secret"] as? String, let c = raw["C"] as? String else { return nil }
            var dleq: ProofDleq?
            if let d = raw["dleq"] as? [String: String], let e = d["e"], let s = d["s"], let r = d["r"] {
                dleq = ProofDleq(e: e, s: s, r: r)
            }
            proofs.append(Proof(amount: Amount(value: amount), secret: secret, c: c, keysetId: id, witness: nil, dleq: dleq, p2pkE: nil))
        }
        return (mint, proofs)
    }

    // MARK: - Opening

    private func open() throws -> (wallet: Wallet, db: WalletDatabase) {
        if let opened { return opened }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never back the wallet up: a restored copy would re-issue spent proofs.
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        let mnemonic: String
        if let stored = keychain.load(key: Self.mnemonicKey, service: Self.keychainService), let text = String(data: stored, encoding: .utf8) {
            mnemonic = text
        } else {
            mnemonic = try generateMnemonic()
            keychain.save(key: Self.mnemonicKey, data: Data(mnemonic.utf8), service: Self.keychainService, accessible: nil)
        }
        let host = URL(string: Self.mintURL)?.host ?? "mint"
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-\(host).sqlite").path))
        let wallet = try Wallet(mintUrl: Self.mintURL, unit: .sat, mnemonic: mnemonic, store: customWalletStore(db: db), config: WalletConfig(targetProofCount: nil))
        opened = (wallet, db)
        return (wallet, db)
    }

    private func unspent(_ db: WalletDatabase) async throws -> [ProofInfo] {
        var reserved = Set<String>()
        for id in try await db.kvList(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox") {
            if let data = try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox", key: id),
               let token = CashuOutgoing.token(data), let proofs = Self.decodeToken(token)?.proofs {
                reserved.formUnion(proofs.map(\.secret))
            }
        }
        return try await db.getProofs(mintUrl: MintUrl(url: Self.mintURL), unit: .sat, state: [.unspent], spendingConditions: nil)
            .filter { !reserved.contains($0.proof.secret) }
    }

    private func inventory(_ db: WalletDatabase) async throws -> [UInt64: Int] {
        try await unspent(db).reduce(into: [:]) { $0[$1.proof.amount.value, default: 0] += 1 }
    }

    // MARK: - Balance & funding

    func summary() async throws -> Summary {
        let (_, db) = try open()
        let pending = try await pendingTokens()
        return Summary(
            balance: try await unspent(db).reduce(0) { $0 + $1.proof.amount.value },
            pending: pending.filter { !$0.doubleSpent }.reduce(0) { $0 + $1.amount },
            doubleSpent: pending.filter(\.doubleSpent)
        )
    }

    /// Caches the mint's keysets/keys so offline receive can verify signatures. Needs network.
    func refreshMintKeys() async throws {
        let (wallet, _) = try open()
        _ = try await wallet.keysets(policy: .refresh)
    }

    /// Returns a bolt11 invoice; paying it lets `claimFunding` mint the ecash.
    func fundingInvoice(amount: UInt64) async throws -> String {
        let (wallet, _) = try open()
        return try await wallet.mintQuote(paymentMethod: .bolt11, amount: Amount(value: amount), description: nil, extra: nil).request
    }

    /// Mints every paid funding invoice into complete denomination sets. Returns sats minted.
    func claimFunding() async throws -> UInt64 {
        await beginMutation()
        defer { endMutation() }
        let (wallet, db) = try open()
        var minted: UInt64 = 0
        for quote in try await db.getMintQuotes() where quote.mintUrl.url == Self.mintURL {
            let state = (try? await wallet.checkMintQuote(quoteId: quote.id).state) ?? quote.state
            if state == .paid, let amount = quote.amount?.value {
                let target = Self.splitTarget(incoming: amount, have: try await inventory(db)).map { Amount(value: $0) }
                let proofs = try await wallet.mint(quoteId: quote.id, amountSplitTarget: .values(amounts: target), spendingConditions: nil)
                minted += proofs.reduce(0) { $0 + $1.amount.value }
            }
            if state == .issued || state == .paid || quote.expiry < UInt64(Date().timeIntervalSince1970) {
                try? await db.removeMintQuote(quoteId: quote.id)
            }
        }
        return minted
    }

    // MARK: - Sending

    /// Removes proofs worth exactly `amount` from the wallet and returns them as a
    /// token. The token is parked in the outbox first so a crash between "deleted"
    /// and "delivered" cannot lose it. The recipient stays bound across retries;
    /// only `markDelivered` clears the reservation.
    /// The proofs never return to the balance.
    func takeToken(amount: UInt64, id: String, receiverKey: Data) async throws -> String {
        await beginMutation()
        defer { endMutation() }
        guard amount > 0, amount <= Self.maxOfflineAmount else { throw WalletError.amountTooLarge }
        let (_, db) = try open()
        let candidates = try await unspent(db).filter { $0.proof.dleq != nil }
        guard let picked = Self.selectExact(amount: amount, from: candidates.map { $0.proof.amount.value }) else {
            throw WalletError.noExactChange
        }
        let chosen = picked.map { candidates[$0] }
        let token = Self.encodeToken(mint: Self.mintURL, proofs: chosen.map(\.proof))
        try await setOutbox(id: id, data: try JSONEncoder().encode(CashuOutgoing(peerKey: receiverKey, token: token)))
        try await db.updateProofs(added: [], removedYs: chosen.map(\.y))
        return token
    }

    func setOutbox(id: String, data: Data) async throws {
        try await open().db.kvWrite(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox", key: id, value: data)
    }

    func markDelivered(id: String) async {
        await beginMutation()
        defer { endMutation() }
        do {
            let (_, db) = try open()
            guard let data = try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox", key: id),
                  let token = CashuOutgoing.token(data), let proofs = Self.decodeToken(token)?.proofs else { return }
            // Finish the debit before clearing the reservation, including after a crash.
            let ys = try proofs.map { PublicKey(hex: try proofY(proof: $0)) }
            try await db.updateProofs(added: [], removedYs: ys)
            try await db.kvRemove(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox", key: id)
        } catch { /* Keep the outbox reserved for the next retry. */ }
    }

    /// Payments removed from the balance whose delivery was never confirmed.
    func undelivered() async -> [String: Data] {
        guard let (_, db) = try? open(),
              let keys = try? await db.kvList(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox") else { return [:] }
        var result: [String: Data] = [:]
        for key in keys {
            result[key] = try? await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "outbox", key: key)
        }
        return result
    }

    // MARK: - Receiving

    func pendingTokens() async throws -> [Pending] {
        let (_, db) = try open()
        var result: [Pending] = []
        for key in try await db.kvList(primaryNamespace: Self.kvPrimary, secondaryNamespace: "pending") {
            if let data = try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "pending", key: key),
               let pending = try? JSONDecoder().decode(Pending.self, from: data) {
                result.append(pending)
            }
        }
        return result
    }

    private func store(_ pending: Pending, db: WalletDatabase) async throws {
        try await db.kvWrite(primaryNamespace: Self.kvPrimary, secondaryNamespace: "pending", key: pending.id, value: try JSONEncoder().encode(pending))
    }

    /// Verifies a token without the network (right mint, mint signature on every
    /// proof, not seen before) and parks it as pending. Returns its face value.
    @discardableResult
    func acceptOffline(token: String, id: String, sender: String, senderKey: Data) async throws -> UInt64 {
        await beginMutation()
        defer { endMutation() }
        let (_, db) = try open()
        guard let (mint, proofs) = Self.decodeToken(token) else { throw WalletError.malformedToken }
        guard mint == Self.mintURL else { throw WalletError.wrongMint }
        var keyCache: [String: [UInt64: String]] = [:]
        for proof in proofs {
            guard let dleq = proof.dleq else { throw WalletError.missingDLEQ }
            if keyCache[proof.keysetId] == nil {
                keyCache[proof.keysetId] = try? await db.getKeys(id: Id(hex: proof.keysetId))?.keys
            }
            guard let mintKey = keyCache[proof.keysetId]?[proof.amount.value] else { throw WalletError.unknownKeyset }
            guard CashuDLEQ.verify(secret: proof.secret, cHex: proof.c, eHex: dleq.e, sHex: dleq.s, rHex: dleq.r, mintKeyHex: mintKey) else {
                throw WalletError.badMintSignature
            }
        }
        let amount = proofs.reduce(0) { $0 + $1.amount.value }
        // A resent payment (lost ack) must not be parked twice, even after it settled.
        let receipt = Data(SHA256.hash(data: senderKey + Data(token.utf8)))
        if let seen = try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "seen", key: id) {
            guard seen == receipt else { throw WalletError.duplicate }
            return amount
        }
        guard Set(proofs.map(\.secret)).count == proofs.count, amount <= Self.maxOfflineAmount else { throw WalletError.malformedToken }
        let existing = try await pendingTokens()
        if let pending = existing.first(where: { $0.id == id }) {
            guard pending.receipt == receipt else { throw WalletError.duplicate }
            return amount
        }
        let seenSecrets = Set(existing.flatMap { Self.decodeToken($0.token)?.proofs.map(\.secret) ?? [] })
        let ys = try proofs.map { PublicKey(hex: try proofY(proof: $0)) }
        guard seenSecrets.isDisjoint(with: proofs.map(\.secret)), try await db.getProofsByYs(ys: ys).isEmpty else {
            throw WalletError.duplicate
        }
        try await store(Pending(id: id, token: token, sender: sender, amount: amount, receipt: receipt), db: db)
        try await db.kvWrite(primaryNamespace: Self.kvPrimary, secondaryNamespace: "seen", key: id, value: receipt)
        return amount
    }

    func hasReceived(id: String, token: String, senderKey: Data) async throws -> Bool {
        let (_, db) = try open()
        let receipt = Data(SHA256.hash(data: senderKey + Data(token.utf8)))
        if try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "seen", key: id) == receipt { return true }
        guard let data = try await db.kvRead(primaryNamespace: Self.kvPrimary, secondaryNamespace: "pending", key: id),
              let pending = try? JSONDecoder().decode(Pending.self, from: data) else { return false }
        return pending.receipt == receipt
    }

    /// Fee the mint will take when `token` is settled on its own.
    func settleFee(token: String) async -> UInt64 {
        guard let (wallet, db) = try? open(), let proofs = Self.decodeToken(token)?.proofs else { return 0 }
        return (try? await fee(for: proofs, wallet: wallet, db: db)) ?? 0
    }

    private func fee(for proofs: [Proof], wallet: Wallet, db: WalletDatabase) async throws -> UInt64 {
        var total: UInt64 = 0
        for (keyset, group) in Dictionary(grouping: proofs, by: \.keysetId) {
            // Cached keyset first: the wallet call can wait on the mint, which stalls offline receive.
            let cached = try? await db.getKeysetById(keysetId: Id(hex: keyset))?.inputFeePpk
            let ppk: UInt64
            if let cached { ppk = cached } else { ppk = try await wallet.getKeysetFeesById(keysetId: keyset) }
            total += UInt64(group.count) * ppk
        }
        return (total + 999) / 1000
    }

    /// Swaps all pending tokens at the mint in one batch (one fee for the lot).
    /// Tokens the mint reports as already spent are flagged, not retried.
    /// Returns the sats that landed in the balance. Needs network.
    @discardableResult
    func settle() async throws -> UInt64 {
        await beginMutation()
        defer { endMutation() }
        let (wallet, db) = try open()
        var live: [Pending] = []
        var proofs: [Proof] = []
        for var pending in try await pendingTokens() where !pending.doubleSpent {
            // Recover a crash after storing the token but before storing its durable receipt.
            if let receipt = pending.receipt {
                try await db.kvWrite(primaryNamespace: Self.kvPrimary, secondaryNamespace: "seen", key: pending.id, value: receipt)
            }
            guard let tokenProofs = Self.decodeToken(pending.token)?.proofs else { continue }
            if try await wallet.checkProofsSpent(proofs: tokenProofs).contains(true) {
                pending.doubleSpent = true
                try await store(pending, db: db)
            } else {
                live.append(pending)
                proofs += tokenProofs
            }
        }
        let gross = proofs.reduce(0) { $0 + $1.amount.value }
        let fee = try await fee(for: proofs, wallet: wallet, db: db)
        // Dust stays pending until a later batch makes it worth more than its fee.
        guard gross > fee else { return 0 }
        let target = Self.splitTarget(incoming: gross - fee, have: try await inventory(db)).map { Amount(value: $0) }
        let options = ReceiveOptions(amountSplitTarget: .values(amounts: target), p2pkSigningKeys: [], preimages: [], metadata: [:])
        let received = try await wallet.receiveProofs(proofs: proofs, options: options, memo: nil, token: nil)
        for pending in live {
            try? await db.kvRemove(primaryNamespace: Self.kvPrimary, secondaryNamespace: "pending", key: pending.id)
        }
        return received.value
    }

    // MARK: - Panic wipe

    /// Erases everything except the bare ecash (proofs, pending and undelivered
    /// tokens) and public mint keys: history, invoices and the seed go. The ecash
    /// stays because without seed restore there is no other copy of the money.
    func panicWipe() async {
        await beginMutation()
        defer { endMutation() }
        if let (_, db) = try? open() {
            for transaction in (try? await db.listTransactions(mintUrl: nil, direction: nil, unit: nil)) ?? [] {
                try? await db.removeTransaction(transactionId: transaction.id)
            }
            for quote in (try? await db.getMintQuotes()) ?? [] {
                try? await db.removeMintQuote(quoteId: quote.id)
            }
        }
        keychain.delete(key: Self.mnemonicKey, service: Self.keychainService)
        opened = nil
    }
}
