import Foundation
import Security

struct CashuControl: Codable {
    var v = 2
    let kind: String
    let id: String
    var nonce: Data?

    static func decode(_ data: Data) -> CashuControl? {
        guard data.count <= 1024, let message = try? JSONDecoder().decode(Self.self, from: data), message.v == 2,
              message.id.count == 32, message.id.allSatisfy({ "0123456789abcdef".contains($0) }),
              ["request", "challenge"].contains(message.kind), message.kind != "challenge" || message.nonce?.count == 32 else { return nil }
        return message
    }
}

struct CashuOutgoing: Codable {
    let peerKey: Data
    let token: String

    static func decode(_ data: Data) -> CashuOutgoing? {
        if let entry = try? JSONDecoder().decode(Self.self, from: data), entry.peerKey.count == 32 { return entry }
        // Preserve recipient-bound v1 outboxes; upgrade only their attestation envelope.
        struct Legacy: Decodable { let peerKey: Data; let payload: Data }
        struct Token: Decodable { let token: String }
        guard let old = try? JSONDecoder().decode(Legacy.self, from: data), old.peerKey.count == 32,
              let payment = try? JSONDecoder().decode(Token.self, from: old.payload) else { return nil }
        return CashuOutgoing(peerKey: old.peerKey, token: payment.token)
    }

    static func token(_ data: Data) -> String? {
        if let token = decode(data)?.token { return token }
        guard let token = String(data: data, encoding: .utf8), token.hasPrefix("cashuA") else { return nil }
        return token
    }
}

struct CashuChallenges {
    private struct Entry { let peer: Data; let nonce: Data; let deadline: TimeInterval }
    private var entries: [String: Entry] = [:]

    mutating func issue(id: String, peer: Data, now: TimeInterval, random: () throws -> Data = {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw CashuAttestationError.unsupported }
        return Data(bytes)
    }) throws -> Data {
        entries = entries.filter { $0.value.deadline >= now }
        if let entry = entries[id] {
            guard entry.peer == peer else { throw CashuAttestationError.wrongChallenge }
            return entry.nonce
        }
        guard entries.count < 64 else { throw CashuAttestationError.unsupported }
        let nonce = try random()
        guard nonce.count == 32 else { throw CashuAttestationError.malformed }
        entries[id] = Entry(peer: peer, nonce: nonce, deadline: now + CashuTrust.challengeLifetime)
        return nonce
    }

    mutating func consume(id: String, peer: Data, nonce: Data, now: TimeInterval) throws {
        guard let entry = entries[id], now <= entry.deadline, entry.peer == peer, entry.nonce == nonce else { throw CashuAttestationError.wrongChallenge }
        entries.removeValue(forKey: id)
    }
}
