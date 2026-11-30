# Cashu payment attestation v2

This policy is implemented identically by the Android and Apple receivers. It
establishes evidence of an approved app and device state. It does not prove
irreversible coin deletion or eliminate double spending after a runtime
compromise. Received ecash remains pending until the mint settles it.

## Wire protocol and compatibility

V2 uses mesh Noise payload `0x30` and capability bit **21**. Bit 20 was the
prototype and is no longer advertised. There is no fallback to v1. Both peers
must upgrade; unrelated chat remains compatible.

1. Sender sends `{ "v":2, "kind":"request", "id":"<32 lowercase hex>" }`.
2. Receiver generates 32 random bytes and returns
   `{ "v":2, "kind":"challenge", "id":"...", "nonce":"<base64>" }`.
3. Sender obtains attestation, reserves the exact coins for this recipient,
   and sends a payment with `v:2`, `kind:"payment"`, `id`, `nonce`, `token`,
   `att`, `sig`, and (for Apple) `sigAuthData`.
4. Receiver verifies the attestation and signature, consumes the peer-bound
   challenge, checks/persists the Apple counter where applicable, and accepts
   the token only after its Cashu DLEQ proofs verify. It then sends DELIVERED.

Challenges expire after 120 seconds on a monotonic clock. At most 64 are kept.
Unknown, expired, wrong-peer and already-consumed challenges are rejected.
Payment requests never authorize an unsolicited debit: only the sender's
locally pending `/pay` request or recipient-bound outbox can answer a challenge.

All binary JSON fields use standard base64. Identity keys and nonces are 32
bytes. Concatenation below is byte concatenation; labels, IDs and tokens use
UTF-8. Hash inputs have fixed-width identity/ID/nonce components:

```
C = SHA256("bitchat-cashu-attest-v2" || id || nonce || senderKey || receiverKey)
D = SHA256("bitchat-cashu-pay-v2" || C || SHA256(token))
E = SHA256("bitchat-cashu-enroll-v2" || senderKey)
```

Android attests a fresh P-256 payment key to C and signs D using
SHA256withECDSA. The temporary key is discarded after signing/failure.
Apple enrolls its App Attest key against E and produces a fresh assertion for
clientDataHash D. Its assertion signature verifies over
SHA256(authenticatorData || D), using ECDSA with SHA-256 as specified by App
Attest. The receiver's unpredictable nonce is therefore signed on both paths.

## Android acceptance policy

- Full native X.509 path validation to the bundled Google attestation roots;
  network fetching is disabled during verification. Certificate validity is
  enforced. Expired legacy factory chains are conservatively rejected.
- Only the hardware-issued attestation extension nearest the root is trusted;
  it must certify the payment key itself. Appended child certificates and
  certificates outside the Android root set are rejected.
- Both attestationSecurityLevel and keymasterSecurityLevel must be exactly
  TrustedEnvironment (1) or StrongBox (2). StrongBox is not mandatory.
  The payment key must have hardware-enforced origin Generated (0); imported
  keys could have an external copy and are rejected.
- Locked bootloader; Verified (0), or SelfSigned (1) with an explicitly allowed
  official GrapheneOS boot key. Other custom ROMs are rejected.
- Android 13 or newer. OS, vendor and boot patch levels must all be present,
  no older than the first day of the month six months ago, and no more than
  31 days in the future (UTC).
- Package `com.bitchat.droid`, build number at least 43, and the configured
  production GitHub release signer from `gradle.properties`. The prototype's
  different signer was removed. A separately signed Play build must have its
  independently verified app-signing certificate added to BOTH clients before
  it can send payments. Debug/upload keys are not substitutes for release keys.

GrapheneOS keys are bundled from its official attestation compatibility guide.
Only currently supported entries through Pixel 6a and newer are included;
expired firmware support must not be bypassed with a custom boot key.

## Apple acceptance policy and differences

- Full native X.509 path validation to the separate Apple App Attestation root;
  no Android certificate can satisfy this branch.
- Credential public-key binding, exact DER nonce extension, correct App ID,
  zero enrollment counter, and the production `appattest` AAGUID.
- Signed release metadata is required on BOTH enrollment and assertion:
  TestFlight (2) or App Store (4), with numeric bundle build version at least 2.
  Development, ad-hoc/enterprise and missing metadata fail closed. OS versions
  that do not provide these signed extensions cannot send attested payments.
- Every assertion covers the recipient's fresh challenge. Assertion counters
  must be positive and strictly increase per key; the receiver persists them.
- Apple enrollment can be at most seven days old, measured from the signed
  credential certificate's notBefore. Apple credentials are short-lived, so
  their original chain is validated at a time within the credential validity
  interval; issuer/root certificates must also be valid now. This is explicitly
  a bounded reuse of enrollment, not fresh offline contact with Apple.
- `/wallet` renews enrollment before the seven-day limit. Renewal requires
  Apple connectivity; ordinary assertions work offline after enrollment.

Apple does not expose Android-style OS/vendor/boot patch measurements. This
is platform-native app/device assurance, not identical OS measurement.
The offline protocol does not call Apple's server-side fraud-assessment API.
No attestation detects every post-boot exploit or hardware compromise.

## Security data and offline window

`/wallet` refreshes Google's attestation revocation list over HTTPS from
`https://android.googleapis.com/attestation/status`. The complete validated
snapshot and its fetch time are stored locally. Any listed revoked/suspended
serial, missing snapshot, snapshot more than seven days old, or snapshot more
than five minutes in the future rejects Android attestations. Fetch failure
never clears a previous snapshot or extends its lifetime. Verification never
silently bypasses this requirement and never fetches during a payment.

Root, OS-key and release-key allowlists ship with app updates. Changes must be
made to both clients. Trust-list updates and certificate provisioning require
periodic connectivity; indefinite fully current assurance while offline is
not possible. Local UTC clocks are assumed trustworthy for these age checks.
Android's platform Remote Key Provisioning must also have usable attestation
certificates available. If provisioning requires connectivity while offline,
fresh key creation fails before new coins are reserved; no software fallback
is permitted. Hardware tests must exercise this condition in airplane mode.

## Debit, delivery and upgrade recovery

The recipient key and token are persisted in the outbox before proofs are
removed. All wallet balance/selection paths exclude outbox-reserved proofs.
Acknowledgment completes proof deletion before clearing that reservation,
including after a crash between the original write and deletion. Proofs are
never returned to the spendable balance because delivery timed out.

A reconnect requests a new challenge and signs the existing recipient-bound
token; it never takes a second set of coins. Previously accepted identical
ID/sender/token combinations are acknowledged without re-crediting, including
after restart or challenge expiry. A different token cannot reuse a receipt.
The pending token and receipt share a durable write. Settlement preserves the
receipt before removing the pending token. Balance changes are serialized
across database waits on both platforms.

Recipient-bound v1 outboxes can be upgraded to v2 with the same token and ID.
Bare legacy tokens without a recorded recipient remain reserved and are not
automatically reassigned or erased. An operator must recover these explicitly.

## Validation

Both suites consume byte-identical `cashu-attestation-v2.json` synthetic
certificate fixtures. They include stock Android/GrapheneOS and Apple
acceptance, forged child certificates (including an attested CA), software
and imported keys, old apps/patches, wrong signers, expiration, development Apple keys,
missing release metadata and invalid counters. Golden challenge/payment hashes
and peer-bound one-time challenge tests cover interoperability and replay.
Swift also exercises a real temporary wallet database across the outbox/debit
crash window. Tests never use production keys, funds or device data.

Physical validation still requires supported devices and approved release
signing. Simulator/debug self-tests cannot establish production attestation.
See the repository's test and mesh-lab documentation for hardware gates.

References:
- https://developer.android.com/privacy-and-security/security-key-attestation
- https://source.android.com/docs/security/features/keystore/attestation
- https://grapheneos.org/articles/attestation-compatibility-guide
- https://developer.apple.com/documentation/devicecheck/validating-apps-that-connect-to-your-server
