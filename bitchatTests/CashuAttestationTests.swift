import Foundation
import Testing
@testable import bitchat

struct CashuAttestationTests {
    private struct Fixture: Decodable {
        struct Case: Decodable { let name: String; let valid: Bool; let payload: CashuPaymentPayload }
        let now: Double
        let root: Data
        let rootHash: String
        let androidSigner: String
        let iosAppID: String
        let grapheneKey: String
        let sender: Data
        let receiver: Data
        let challengeHash: String
        let paymentHash: String
        let cases: [Case]
        var date: Date { Date(timeIntervalSince1970: now / 1000) }
        var policy: CashuAttestationVerifier.Policy {
            var p = CashuAttestationVerifier.Policy()
            p.androidRoots = [rootHash]; p.appleRoots = [rootHash]
            p.iosAppIDs = [iosAppID]; p.androidSignerDigests = [androidSigner]
            p.grapheneKeys = [grapheneKey]; p.appleRootOverride = root
            return p
        }
    }
    private final class BundleAnchor: NSObject {}
    private func fixture() throws -> Fixture {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleAnchor.self)
        #endif
        let url = try #require(bundle.url(forResource: "cashu-attestation-v2", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    @Test func sharedAndroidAndAppleVectors() throws {
        let f = try fixture()
        for test in f.cases {
            do {
                let counter = try CashuAttestationVerifier.verify(test.payload, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver,
                    revocations: CashuRevocations(fetchedAt: f.date, serials: []), now: f.date, policy: f.policy)
                #expect(test.valid, "unexpected acceptance: \(test.name)")
                if test.payload.att.platform == "ios" { #expect(counter?.counter == 1) }
            } catch { #expect(!test.valid, "\(test.name): \(error)") }
        }
    }

    @Test func goldenHashesAndRecipientBinding() throws {
        let f = try fixture(), p = f.cases[0].payload
        #expect(try CashuAttestationVerifier.challenge(id: p.id, nonce: p.nonce, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver).hexEncodedString() == f.challengeHash)
        #expect(try CashuAttestationVerifier.paymentDigest(id: p.id, token: p.token, nonce: p.nonce, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver).hexEncodedString() == f.paymentHash)
        var changed = p; changed.token = "cashuAchanged"
        #expect(throws: (any Error).self) {
            try CashuAttestationVerifier.verify(changed, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver,
                revocations: .init(fetchedAt: f.date, serials: []), now: f.date, policy: f.policy)
        }
        changed = p; changed.v = 1
        #expect(throws: (any Error).self) {
            try CashuAttestationVerifier.verify(changed, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver,
                revocations: .init(fetchedAt: f.date, serials: []), now: f.date, policy: f.policy)
        }
        #expect(throws: (any Error).self) {
            try CashuAttestationVerifier.verify(p, senderNoiseKey: f.receiver, receiverNoiseKey: f.sender,
                revocations: .init(fetchedAt: f.date, serials: []), now: f.date, policy: f.policy)
        }
    }

    @Test func missingStaleFutureAndRevokedSecurityDataFailClosed() throws {
        let f = try fixture(), p = f.cases[0].payload
        for snapshot: CashuRevocations? in [nil, .init(fetchedAt: f.date.addingTimeInterval(-CashuTrust.maxOffline - 1), serials: []), .init(fetchedAt: f.date.addingTimeInterval(301), serials: [])] {
            #expect(throws: (any Error).self) {
                try CashuAttestationVerifier.verify(p, senderNoiseKey: f.sender, receiverNoiseKey: f.receiver, revocations: snapshot, now: f.date, policy: f.policy)
            }
        }
        #expect(throws: (any Error).self) { try CashuRevocations(fetchedAt: f.date, serials: ["123"]).check(serialNumbers: ["123"], now: f.date) }
        #expect(throws: (any Error).self) { try CashuRevocations.parse(Data("{}".utf8), fetchedAt: f.date) }
    }

    @Test func challengeIsBoundedBoundToPeerAndSingleUse() throws {
        let peer = Data(repeating: 1, count: 32), other = Data(repeating: 2, count: 32)
        var store = CashuChallenges()
        let nonce = try store.issue(id: "payment", peer: peer, now: 0) { Data(repeating: 7, count: 32) }
        #expect(throws: (any Error).self) { try store.consume(id: "payment", peer: other, nonce: nonce, now: 1) }
        try store.consume(id: "payment", peer: peer, nonce: nonce, now: 1)
        #expect(throws: (any Error).self) { try store.consume(id: "payment", peer: peer, nonce: nonce, now: 2) }
        _ = try store.issue(id: "expired", peer: peer, now: 0) { nonce }
        #expect(throws: (any Error).self) { try store.consume(id: "expired", peer: peer, nonce: nonce, now: 121) }
        for i in 0..<63 { _ = try store.issue(id: "id\(i)", peer: peer, now: 0) { nonce } }
        #expect(throws: (any Error).self) { try store.issue(id: "overflow", peer: peer, now: 0) { nonce } }
    }

    @Test func controlWireAndLegacyOutboxPreserveRecipientAndToken() throws {
        let f = try fixture(), p = f.cases[0].payload
        let wire = Data("{\"v\":2,\"kind\":\"request\",\"id\":\"\(p.id)\"}".utf8)
        #expect(CashuControl.decode(wire)?.id == p.id)
        #expect(CashuControl.decode(Data(String(decoding: wire, as: UTF8.self).replacingOccurrences(of: "\"v\":2", with: "\"v\":1").utf8)) == nil)
        let legacy = try JSONSerialization.data(withJSONObject: ["peerKey": f.receiver.base64EncodedString(), "payload": JSONEncoder().encode(p).base64EncodedString()])
        let recovered = try #require(CashuOutgoing.decode(legacy))
        #expect(recovered.peerKey == f.receiver && recovered.token == p.token)
        #expect(CashuOutgoing.token(Data(p.token.utf8)) == p.token)
        #expect(CashuOutgoing.decode(Data(p.token.utf8)) == nil)
    }

    @Test @MainActor func appleCounterMustStrictlyIncreaseAcrossCalls() throws {
        let key = "synthetic-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: "cashu.security.v2.counter.\(key)") }
        try CashuRevocations.advanceCounter(key: key, counter: 1)
        #expect(throws: (any Error).self) { try CashuRevocations.advanceCounter(key: key, counter: 1) }
        #expect(throws: (any Error).self) { try CashuRevocations.advanceCounter(key: key, counter: 0) }
        try CashuRevocations.advanceCounter(key: key, counter: 3)
        #expect(throws: (any Error).self) { try CashuRevocations.advanceCounter(key: key, counter: 2) }
    }
}
