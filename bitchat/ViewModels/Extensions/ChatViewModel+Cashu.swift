//
// ChatViewModel+Cashu.swift
// bitchat
//
// Glue between the chat UI, the mesh transport and the Cashu wallet:
// `/pay <sats>` sends device-attested ecash over the Noise session, incoming
// payments are verified offline and parked until the mint is reachable.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation

@MainActor
private enum CashuPaymentState {
    /// IDs of unacknowledged outgoing payments (mirrors the wallet outbox).
    static var outstanding: Set<String> = []
    /// Double-spent tokens already reported to the user this session.
    static var reported: Set<String> = []
    static var settling = false
    struct Request { let peerKey: Data; let amount: UInt64?; let token: String?; let deadline: TimeInterval }
    static var requests: [String: Request] = [:]
    static var challenges = CashuChallenges()
}

extension ChatViewModel {
    private var cashuWalletExists: Bool {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("cashu")
        return FileManager.default.fileExists(atPath: directory.path)
    }

    /// Resumes unacknowledged payments and settles pending ecash. Does nothing
    /// (and contacts nobody) until the wallet has been used once.
    @MainActor
    func cashuStart() {
        meshService.addPeerAuthenticatedObserver { [weak self] peerID, _ in
            Task { @MainActor in self?.cashuResend(to: peerID) }
        }
        #if DEBUG
        cashuRunDebugScript()
        #endif
        guard cashuWalletExists else { return }
        Task { @MainActor in
            CashuPaymentState.outstanding = Set(await CashuWallet.shared.undelivered().keys)
        }
        cashuSettle()
    }

    // MARK: - Sending

    @MainActor
    func cashuPay(amount: UInt64, to peerID: PeerID) {
        let mesh = meshService
        guard mesh is MeshCashuPaying else { return }
        guard let peerKey = mesh.noiseSessionPublicKeyData(for: peerID.toShort()) else {
            mesh.triggerHandshake(with: peerID.toShort())
            addLocalPrivateSystemMessage("no secure session with this peer yet — try again in a moment", to: peerID)
            return
        }
        guard mesh.peerCapabilities(peerID).contains(.cashuOfflinePay) else {
            addLocalPrivateSystemMessage("this peer's app can't receive attested ecash", to: peerID)
            return
        }
        guard amount > 0, amount <= CashuWallet.maxOfflineAmount else {
            addLocalPrivateSystemMessage("invalid offline payment amount", to: peerID)
            return
        }
        cashuRequest(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), to: peerID, peerKey: peerKey, amount: amount, token: nil)
    }

    @MainActor
    private func cashuRequest(id: String, to peerID: PeerID, peerKey: Data, amount: UInt64?, token: String?) {
        guard let payer = meshService as? MeshCashuPaying else { return }
        let now = ProcessInfo.processInfo.systemUptime
        CashuPaymentState.requests = CashuPaymentState.requests.filter { $0.value.deadline >= now }
        guard CashuPaymentState.requests.count < 64 else { return }
        CashuPaymentState.requests[id] = .init(peerKey: peerKey, amount: amount, token: token, deadline: now + CashuTrust.challengeLifetime)
        if let data = try? JSONEncoder().encode(CashuControl(kind: "request", id: id)) { payer.sendCashuPayment(data, to: peerID) }
    }

    @MainActor
    private func cashuAnswerChallenge(_ message: CashuControl, from peerID: PeerID, peerKey: Data) {
        guard let request = CashuPaymentState.requests[message.id], request.peerKey == peerKey,
              request.deadline >= ProcessInfo.processInfo.systemUptime, let nonce = message.nonce,
              let payer = meshService as? MeshCashuPaying else { return }
        CashuPaymentState.requests.removeValue(forKey: message.id)
        let myKey = meshService.noiseStaticPublicKeyData()
        let recipient = unifiedPeer(for: peerID)?.nickname ?? "anon"
        Task { @MainActor in
            do {
                #if os(iOS)
                try await CashuDeviceAttestor.prepare(noiseKey: myKey, keychain: keychain)
                let token: String
                if let existing = request.token { token = existing }
                else { token = try await CashuWallet.shared.takeToken(amount: request.amount!, id: message.id, receiverKey: peerKey) }
                CashuPaymentState.outstanding.insert(message.id)
                let digest = try CashuAttestationVerifier.paymentDigest(id: message.id, token: token, nonce: nonce, senderNoiseKey: myKey, receiverNoiseKey: peerKey)
                let signed = try await CashuDeviceAttestor.sign(digest: digest, noiseKey: myKey, keychain: keychain)
                let payload = try JSONEncoder().encode(CashuPaymentPayload(id: message.id, token: token, att: signed.att, sig: signed.sig, sigAuthData: signed.authData, nonce: nonce))
                payer.sendCashuPayment(payload, to: peerID)
                if let amount = request.amount {
                    appendPrivateMessage(BitchatMessage(
                        id: message.id, sender: nickname, content: "🥜 sent \(amount) sat ecash", timestamp: Date(), isRelay: false,
                        originalSender: nil, isPrivate: true, recipientNickname: recipient, senderPeerID: myPeerID,
                        mentions: nil, deliveryStatus: .sent
                    ), to: peerID)
                }
                #else
                throw CashuAttestationError.unsupported
                #endif
            } catch { addLocalPrivateSystemMessage("payment failed: \(error.localizedDescription)", to: peerID) }
        }
    }

    @MainActor
    func cashuPaymentDelivered(_ paymentID: String) {
        CashuPaymentState.requests.removeValue(forKey: paymentID)
        guard CashuPaymentState.outstanding.remove(paymentID) != nil else { return }
        cashuDebugLog("delivered id=\(paymentID)")
        Task { await CashuWallet.shared.markDelivered(id: paymentID) }
    }

    /// Re-sends unacknowledged payments addressed to a peer that just (re)connected.
    @MainActor
    private func cashuResend(to peerID: PeerID) {
        guard cashuWalletExists, meshService is MeshCashuPaying,
              let peerKey = meshService.noiseSessionPublicKeyData(for: peerID.toShort()) else { return }
        Task { @MainActor in
            for (id, data) in await CashuWallet.shared.undelivered() {
                CashuPaymentState.outstanding.insert(id)
                guard let entry = CashuOutgoing.decode(data), entry.peerKey == peerKey else { continue }
                cashuRequest(id: id, to: peerID, peerKey: peerKey, amount: nil, token: entry.token)
            }
        }
    }

    // MARK: - Receiving

    @MainActor
    func handleCashuPaymentPayload(from peerID: PeerID, payload: Data) {
        guard !isPeerBlocked(peerID), payload.count <= 60_000,
              let senderKey = meshService.noiseSessionPublicKeyData(for: peerID.toShort()) else { return }
        let myKey = meshService.noiseStaticPublicKeyData()
        if let control = CashuControl.decode(payload) {
            if control.kind == "challenge" { cashuAnswerChallenge(control, from: peerID, peerKey: senderKey) }
            else if let payer = meshService as? MeshCashuPaying,
                    let nonce = try? CashuPaymentState.challenges.issue(id: control.id, peer: senderKey, now: ProcessInfo.processInfo.systemUptime),
                    let data = try? JSONEncoder().encode(CashuControl(kind: "challenge", id: control.id, nonce: nonce)) {
                payer.sendCashuPayment(data, to: peerID)
            }
            return
        }
        guard let payment = try? JSONDecoder().decode(CashuPaymentPayload.self, from: payload), payment.v == 2, payment.kind == "payment",
              payment.id.count == 32, payment.id.allSatisfy({ "0123456789abcdef".contains($0) }) else { return }
        let sender = unifiedPeer(for: peerID)?.nickname ?? "Unknown"
        Task { @MainActor in
            do {
                if try await CashuWallet.shared.hasReceived(id: payment.id, token: payment.token, senderKey: senderKey) {
                    sendMeshDeliveryAck(for: payment.id, to: peerID)
                    return
                }
                let counter = try CashuAttestationVerifier.verify(payment, senderNoiseKey: senderKey, receiverNoiseKey: myKey)
                try CashuPaymentState.challenges.consume(id: payment.id, peer: senderKey, nonce: payment.nonce, now: ProcessInfo.processInfo.systemUptime)
                if let counter { try CashuRevocations.advanceCounter(key: counter.key, counter: counter.counter) }
                let amount = try await CashuWallet.shared.acceptOffline(token: payment.token, id: payment.id, sender: sender, senderKey: senderKey)
                sendMeshDeliveryAck(for: payment.id, to: peerID)
                let fee = await CashuWallet.shared.settleFee(token: payment.token)
                cashuDebugLog("received id=\(payment.id) amount=\(amount) from=\(payment.att.platform)")
                handlePrivateMessage(BitchatMessage(
                    id: payment.id, sender: sender,
                    content: "🥜 \(amount) sat ecash · attested \(payment.att.platform) device · about \(amount - min(fee, amount)) sat after the mint fee, settles when online",
                    timestamp: Date(), isRelay: false, originalSender: nil, isPrivate: true,
                    recipientNickname: nickname, senderPeerID: peerID, mentions: nil
                ))
                cashuSettle()
            } catch {
                SecureLogger.warning("cashu payment rejected: \(error)", category: .security)
                cashuDebugLog("rejected id=\(payment.id): \(error)")
                addLocalPrivateSystemMessage("rejected ecash from \(sender): \(error.localizedDescription)", to: peerID)
            }
        }
    }

    /// Swaps pending ecash at the mint if it is reachable; silent when offline.
    @MainActor
    func cashuSettle() {
        guard cashuWalletExists, !CashuPaymentState.settling else { return }
        CashuPaymentState.settling = true
        Task { @MainActor in
            defer { CashuPaymentState.settling = false }
            let settled = (try? await CashuWallet.shared.settle()) ?? 0
            cashuDebugLog("settle result \(settled)")
            if settled > 0 { addCommandOutput("🥜 settled \(settled) sat into your wallet", to: currentCommandDestination()) }
            for bad in ((try? await CashuWallet.shared.summary())?.doubleSpent ?? []) where CashuPaymentState.reported.insert(bad.id).inserted {
                addCommandOutput("⚠️ \(bad.amount) sat ecash from \(bad.sender) was already spent — double-spend", to: currentCommandDestination())
            }
        }
    }

    // MARK: - /wallet

    @MainActor
    func cashuWallet(fund amount: UInt64?) {
        let destination = currentCommandDestination()
        let myKey = meshService.noiseStaticPublicKeyData()
        Task { @MainActor in
            do {
                if let amount {
                    let invoice = try await CashuWallet.shared.fundingInvoice(amount: amount)
                    addCommandOutput("pay this lightning invoice, then run /wallet:\n\(invoice)", to: destination)
                    return
                }
                // Everything that needs the network is best-effort so /wallet works offline.
                do { try await CashuRevocations.refresh() }
                catch { addCommandOutput("attestation security data could not refresh: \(error.localizedDescription)", to: destination) }
                try? await CashuWallet.shared.refreshMintKeys()
                let minted = (try? await CashuWallet.shared.claimFunding()) ?? 0
                let settled = (try? await CashuWallet.shared.settle()) ?? 0
                #if os(iOS)
                _ = try? await CashuDeviceAttestor.prepare(noiseKey: myKey, keychain: keychain)
                #endif
                let summary = try await CashuWallet.shared.summary()
                var lines = ["🥜 wallet: \(summary.balance) sat · \(URL(string: CashuWallet.mintURL)?.host ?? "")"]
                if minted > 0 { lines.append("topped up \(minted) sat") }
                if settled > 0 { lines.append("settled \(settled) sat") }
                if summary.pending > 0 { lines.append("\(summary.pending) sat received offline, waiting to settle") }
                if !CashuPaymentState.outstanding.isEmpty { lines.append("\(CashuPaymentState.outstanding.count) sent payment(s) not yet delivered") }
                lines.append(CashuDeviceAttestor.isReady(noiseKey: myKey, keychain: keychain)
                    ? "offline payments ready: /pay <sats> in a private chat (max \(CashuWallet.maxOfflineAmount))"
                    : "this device can't send attested payments yet (it can receive)")
                addCommandOutput(lines.joined(separator: "\n"), to: destination)
            } catch {
                addCommandOutput("wallet error: \(error.localizedDescription)", to: destination)
            }
        }
    }
}
