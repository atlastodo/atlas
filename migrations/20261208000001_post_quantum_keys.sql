-- The account's post-quantum public keys (docs/decisions/0007). The client derives the X-Wing key
-- deliveries are sealed to and the ML-DSA-65 key that co-signs them from the DEK, and the recovery
-- X-Wing key (which version 3 recovery challenges and phrase-less recovery slots are sealed to)
-- from the recovery phrase; only the public halves are stored.
--
-- `kem_public_key` and `pq_signing_public_key` are set once, together (`PUT /auth/pq-identity`),
-- like `signing_public_key`. NULL marks an account whose client has not published them yet;
-- co-members then keep sealing to its X25519 key. `recovery_kem_public_key` changes with the
-- phrase: a replacement sets the new one or clears it.
ALTER TABLE users
    ADD COLUMN kem_public_key TEXT,
    ADD COLUMN pq_signing_public_key TEXT,
    ADD COLUMN recovery_kem_public_key TEXT;
