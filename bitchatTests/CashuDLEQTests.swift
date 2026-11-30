//
// CashuDLEQTests.swift
// bitchatTests
//
// NUT-12 test vector for offline mint-signature verification.
// This is free and unencumbered software released into the public domain.
//

import Testing
@testable import bitchat

struct CashuDLEQTests {
    private let mintKey = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private let secret = "daf4dd00a2b68a0858a80450f52c8a7d2ccf87d375e43e216e0c571f089f63e9"
    private let c = "024369d2d22a80ecf78f3937da9d5f30c1b9f74f0c32684d583cca0fa6a61cdcfc"
    private let e = "b31e58ac6527f34975ffab13e70a48b6d2b0d35abc4b03f0151f09ee1a9763d4"
    private let s = "8fbae004c59e754d71df67e392b6ae4e29293113ddc2ec86592a0431d16306d8"
    private let r = "a6d13fcd7a18442e6076f5e1e7c887ad5de40a019824bdfa9fe740d302e8d861"

    @Test func validProofVerifies() {
        #expect(CashuDLEQ.verify(secret: secret, cHex: c, eHex: e, sHex: s, rHex: r, mintKeyHex: mintKey))
    }

    @Test func tamperedSecretOrKeyFails() {
        #expect(!CashuDLEQ.verify(secret: secret + "0", cHex: c, eHex: e, sHex: s, rHex: r, mintKeyHex: mintKey))
        #expect(!CashuDLEQ.verify(secret: secret, cHex: c, eHex: e, sHex: s, rHex: r, mintKeyHex: c))
        #expect(!CashuDLEQ.verify(secret: secret, cHex: "zz", eHex: e, sHex: s, rHex: r, mintKeyHex: mintKey))
    }
}
