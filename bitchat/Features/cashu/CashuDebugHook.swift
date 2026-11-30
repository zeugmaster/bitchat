//
// CashuDebugHook.swift
// bitchat
//
// DEBUG-only automation for on-device testing without touching the screen:
//   -cashuDebug "mint=https://…;fund=2100;wallet;selftest;pay=300"
// Steps run in order after launch; progress is printed with a CASHUDBG prefix.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreBluetooth
import Foundation
#if os(iOS)
import UIKit
#endif

func cashuDebugLog(_ message: String) {
    #if DEBUG
    print("CASHUDBG \(message)")
    #endif
}

#if DEBUG
extension ChatViewModel {
    @MainActor
    func cashuRunDebugScript() {
        guard let script = UserDefaults.standard.string(forKey: "cashuDebug"), !script.isEmpty else { return }
        Task { @MainActor in
            for step in script.split(separator: ";").map(String.init) {
                let parts = step.split(separator: "=", maxSplits: 1).map(String.init)
                let argument = parts.count > 1 ? parts[1] : ""
                cashuDebugLog("step \(step)")
                do {
                    switch parts[0] {
                    case "mint":
                        UserDefaults.standard.set(argument, forKey: "cashu.debugMintURL")
                    case "fund":
                        _ = try await CashuWallet.shared.fundingInvoice(amount: UInt64(argument) ?? 0)
                        var minted: UInt64 = 0
                        for _ in 0..<30 where minted == 0 {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                            minted = (try? await CashuWallet.shared.claimFunding()) ?? 0
                        }
                        cashuDebugLog("minted \(minted)")
                    case "wallet":
                        try? await CashuWallet.shared.refreshMintKeys()
                        cashuDebugLog("settled \((try? await CashuWallet.shared.settle()) ?? 0)")
                        cashuDebugLog("summary \(try await CashuWallet.shared.summary())")
                    case "selftest":
                        #if os(iOS)
                        let key = meshService.noiseStaticPublicKeyData()
                        let att = try await CashuDeviceAttestor.prepare(noiseKey: key, keychain: keychain)
                        let id = String(repeating: "0", count: 32)
                        let nonce = Data(repeating: 0, count: 32)
                        let digest = try CashuAttestationVerifier.paymentDigest(id: id, token: "cashuAtest", nonce: nonce, senderNoiseKey: key, receiverNoiseKey: key)
                        let signed = try await CashuDeviceAttestor.sign(digest: digest, noiseKey: key, keychain: keychain)
                        let payload = CashuPaymentPayload(id: id, token: "cashuAtest", att: att, sig: signed.sig, sigAuthData: signed.authData, nonce: nonce)
                        try CashuAttestationVerifier.verify(payload, senderNoiseKey: key, receiverNoiseKey: key)
                        cashuDebugLog("selftest ok key=\(key.base64EncodedString()) payload=\(try JSONEncoder().encode(payload).base64EncodedString())")
                        #endif
                    case "pay":
                        var target: PeerID?
                        for _ in 0..<90 where target == nil {
                            target = meshService.currentPeerSnapshots().first {
                                $0.isConnected && meshService.peerCapabilities($0.peerID).contains(.cashuOfflinePay)
                            }?.peerID
                            if let peer = target, meshService.noiseSessionPublicKeyData(for: peer) == nil {
                                meshService.triggerHandshake(with: peer)
                                target = nil
                            }
                            if target == nil { try await Task.sleep(nanoseconds: 1_000_000_000) }
                        }
                        guard let target else { cashuDebugLog("no capable peer"); continue }
                        cashuDebugLog("paying \(argument) to \(target.id)")
                        cashuPay(amount: UInt64(argument) ?? 0, to: target)
                    case "peers":
                        #if os(iOS)
                        cashuDebugLog("appState=\(UIApplication.shared.applicationState.rawValue) btAuth=\(CBManager.authorization.rawValue) activation=\(networkActivationAllowed)")
                        #endif
                        for _ in 0..<(Int(argument) ?? 1) {
                            let peers = meshService.currentPeerSnapshots().map {
                                "\($0.peerID.id.prefix(8)) \($0.nickname) conn=\($0.isConnected) caps=\(meshService.peerCapabilities($0.peerID).rawValue) session=\(meshService.noiseSessionPublicKeyData(for: $0.peerID) != nil)"
                            }
                            cashuDebugLog("peers \(peers)")
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                        }
                    case "sleep":
                        try await Task.sleep(nanoseconds: (UInt64(argument) ?? 1) * 1_000_000_000)
                    default:
                        cashuDebugLog("unknown step")
                    }
                } catch {
                    cashuDebugLog("step \(step) failed: \(error)")
                }
            }
            cashuDebugLog("script done")
        }
    }
}
#endif
