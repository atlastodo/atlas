# 0007: Hybrid post-quantum key exchange and signatures

## Decision

Every public-key operation becomes hybrid: it stays secure while either its classical or its
post-quantum half holds.

- **Key exchange**: X-Wing (ML-KEM-768 + X25519, `draft-connolly-cfrg-xwing-kem`) replaces the
  ephemeral X25519 ECDH in project-key deliveries, the phrase-less recovery slot of the root key,
  and the server's recovery challenge.
- **Signatures**: a delivery is signed with Ed25519 _and_ ML-DSA-65 (FIPS 204). Both must verify.
- **Keys**: the account's X-Wing and ML-DSA-65 keys are derived from its todo app key (the DEK)
  with HKDF-SHA256 (`atlas-xwing-identity-v1`, `atlas-mldsa65-identity-v1`), and its recovery
  X-Wing key from the recovery phrase's seed (`atlas-recovery-kem-v1`). They are never derived
  from an X25519 or Ed25519 secret, which a quantum computer could recover from its public half.
  Only public halves are stored: `users.kem_public_key`, `users.pq_signing_public_key` and
  `users.recovery_kem_public_key`.
- **Trust**: the post-quantum keys are pinned like the classical ones, as a fingerprint
  (`pq:<userId>` in the trust state), and safety numbers cover them (version 2). Once a member's
  post-quantum keys are pinned, nothing is sealed or accepted classically for them again.
- **Compatibility**: a client seals with X-Wing only to accounts that published an X-Wing key, and
  signs with ML-DSA-65 only once it published its own key. Older clients keep reading what they
  can. A new client never writes a classical recovery slot: without the post-quantum recovery key
  it leaves the slot empty until the phrase is next used.

The formats and vectors are in [`docs/architecture.md`](../architecture.md#post-quantum-keys) and
`test-vectors/pq_vectors.json`.

## Why

Deliveries and sealed recovery slots are stored and can be recorded today. A quantum computer
able to break X25519 later would open them ("harvest now, decrypt later"): a delivery yields a
project key, a sealed slot the whole account. Symmetric encryption (AES-256-GCM, HKDF, Argon2id)
is not affected. Hybrids follow current practice (TLS, Signal's PQXDH, Apple's PQ3): ML-KEM and
ML-DSA are young, so the classical half stays as a floor.

Deriving the keys from the DEK means no new secret to wrap, store, back up or recover: every
device, API token and recovery that opens the DEK has them.

## Costs

- Bigger objects: an X-Wing public key is 1216 bytes, a ciphertext 1120, an ML-DSA-65 public key
  1952 and a signature 3309. A delivery grows from ~150 bytes to ~4.5 kB.
- Three implementations to keep in step (TypeScript, Rust, and third-party clients), held together
  by the vectors.
- An account that already has a classical sealed recovery slot keeps it until the phrase is next
  used; replacing the phrase clears that exposure.
- An older client cannot answer a post-quantum recovery challenge: an account whose newer client
  published a recovery X-Wing key recovers only with a newer client.
