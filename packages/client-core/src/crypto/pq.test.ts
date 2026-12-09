import { readFileSync } from "node:fs";
import { describe, expect, it } from "bun:test";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { ml_dsa65 } from "@noble/post-quantum/ml-dsa.js";
import { ed25519 } from "@noble/curves/ed25519.js";
import {
  bytesToHex,
  deliveryMessage,
  derivePqIdentity,
  deriveRecoveryKeys,
  generateSigningKeypair,
  generateUserKeypair,
  hexToBytes,
  mlDsaSign,
  mlDsaVerify,
  pqFingerprint,
  randomBytes,
  safetyNumber,
  sealDelivery,
  sealKeyPq,
  sealRootKeyPq,
  signDelivery,
  signDeliveryHybrid,
  unsealKey,
  unsealKeyPq,
  unsealRootKeyPq,
  verifyDelivery,
  verifyDeliveryFrom,
  xwingPublicKey,
  type PqSealedKey,
  type SealedKey,
} from "./index";

const v = JSON.parse(
  readFileSync(new URL("../../../../test-vectors/pq_vectors.json", import.meta.url), "utf8"),
);
const seq = (n: number, start: number) =>
  Uint8Array.from({ length: n }, (_, i) => (start + i) & 0xff);

describe("pq_vectors.json", () => {
  it("derives the account's X-Wing and ML-DSA-65 keys from the app key", () => {
    const id = derivePqIdentity(hexToBytes(v.identity.app_key));
    expect(bytesToHex(id.kemSeed)).toBe(v.identity.kem_seed);
    expect(id.kemPublicKey).toBe(v.identity.kem_public_key);
    expect(id.signingPublicKey).toBe(v.identity.pq_signing_public_key);
    expect(pqFingerprint(id.kemPublicKey, id.signingPublicKey)).toBe(v.identity.fingerprint);
  });

  it("derives the recovery X-Wing key from the phrase", () => {
    const keys = deriveRecoveryKeys(v.recovery.phrase, v.recovery.salt);
    expect(bytesToHex(keys.kem.seed)).toBe(v.recovery.kem_seed);
    expect(keys.kem.publicKey).toBe(v.recovery.kem_public_key);
  });

  it("encapsulates X-Wing deterministically and decapsulates", () => {
    const pk = ml_kem768_x25519.keygen(hexToBytes(v.xwing.seed)).publicKey;
    expect(bytesToHex(pk)).toBe(v.xwing.public_key);
    const enc = ml_kem768_x25519.encapsulate(pk, hexToBytes(v.xwing.encapsulation_randomness));
    expect(bytesToHex(enc.cipherText)).toBe(v.xwing.ciphertext);
    expect(bytesToHex(enc.sharedSecret)).toBe(v.xwing.shared_secret);
    expect(
      bytesToHex(
        ml_kem768_x25519.decapsulate(hexToBytes(v.xwing.ciphertext), hexToBytes(v.xwing.seed)),
      ),
    ).toBe(v.xwing.shared_secret);
  });

  it("signs ML-DSA-65 deterministically and verifies", () => {
    const k = ml_dsa65.keygen(hexToBytes(v.mldsa65.seed));
    expect(bytesToHex(k.publicKey)).toBe(v.mldsa65.public_key);
    const msg = hexToBytes(v.mldsa65.message);
    // The core signs from the seed; noble's keygen above checks the key independently.
    expect(bytesToHex(mlDsaSign(hexToBytes(v.mldsa65.seed), msg, true))).toBe(v.mldsa65.signature);
    expect(mlDsaVerify(v.mldsa65.public_key, hexToBytes(v.mldsa65.signature), msg)).toBe(true);
    const bad = hexToBytes(v.mldsa65.signature);
    bad[10]! ^= 1;
    expect(mlDsaVerify(v.mldsa65.public_key, bad, msg)).toBe(false);
  });

  it("seals a key and a root deterministically, and opens them", () => {
    const sealed = sealKeyPq(hexToBytes(v.seal.key), v.xwing.public_key, {
      encapsulation: hexToBytes(v.seal.encapsulation_randomness),
      iv: hexToBytes(v.seal.iv),
    });
    expect(sealed).toEqual(v.seal.sealed);
    expect(bytesToHex(unsealKeyPq(v.seal.sealed, hexToBytes(v.seal.recipient_seed)))).toBe(
      v.seal.key,
    );

    const wrap = sealRootKeyPq(
      hexToBytes(v.root_seal.root_key),
      v.recovery.kem_public_key,
      v.root_seal.user_id,
      {
        encapsulation: hexToBytes(v.root_seal.encapsulation_randomness),
        iv: hexToBytes(v.root_seal.iv),
      },
    );
    expect(wrap).toEqual(v.root_seal.wrap);
    expect(
      bytesToHex(
        unsealRootKeyPq(v.root_seal.wrap, hexToBytes(v.recovery.kem_seed), v.root_seal.user_id),
      ),
    ).toBe(v.root_seal.root_key);
  });

  it("covers the hybrid delivery bytes and signs them", () => {
    const fields = { ...v.delivery.fields, sealed: v.seal.sealed as PqSealedKey };
    expect(bytesToHex(deliveryMessage(fields, 2))).toBe(v.delivery.message);
    const id = derivePqIdentity(hexToBytes(v.identity.app_key));
    expect(
      signDeliveryHybrid(
        hexToBytes(v.delivery.signing_secret_key),
        id.signingSecretKey,
        fields,
        true,
      ),
    ).toBe(v.delivery.signature);
    const signer = {
      signingKey: v.delivery.signing_public_key,
      pqSigningKey: v.identity.pq_signing_public_key,
    };
    expect(verifyDeliveryFrom(signer, v.delivery.signature, fields)).toBe(true);
  });

  it("gives the version 2 safety number", () => {
    expect(safetyNumber(v.safety_number.a, v.safety_number.b)).toBe(v.safety_number.number);
    expect(safetyNumber(v.safety_number.b, v.safety_number.a)).toBe(v.safety_number.number);
    // Without the post-quantum fingerprint it is another (version 1) number.
    expect(safetyNumber({ ...v.safety_number.a, pqFingerprint: null }, v.safety_number.b)).not.toBe(
      v.safety_number.number,
    );
  });
});

describe("hybrid deliveries", () => {
  const owner = generateSigningKeypair();
  const ownerPq = derivePqIdentity(randomBytes(32));
  const member = generateUserKeypair();
  const memberPq = derivePqIdentity(randomBytes(32));
  const base = {
    projectId: crypto.randomUUID(),
    recipientId: crypto.randomUUID(),
    keyId: "ab".repeat(16),
  };
  const pek = randomBytes(32);

  it("seals with X-Wing to a member with an X-Wing key and signs hybrid", () => {
    const { sealed, signature } = sealDelivery(pek, {
      ...base,
      recipientPublicKey: member.publicKey,
      recipientKemPublicKey: memberPq.kemPublicKey,
      signingKey: owner.secretKey,
      pqSigningKey: ownerPq.signingSecretKey,
    });
    expect((sealed as PqSealedKey).kem).toBe("xwing");
    expect(unsealKeyPq(sealed as PqSealedKey, memberPq.kemSeed)).toEqual(pek);
    const fields = { ...base, sealed };
    const pinned = { signingKey: owner.publicKey, pqSigningKey: ownerPq.signingPublicKey };
    expect(verifyDeliveryFrom(pinned, signature, fields)).toBe(true);
    // Either half alone does not do.
    const ed = signature.slice(0, 128);
    expect(verifyDeliveryFrom(pinned, ed, fields)).toBe(false);
    expect(verifyDeliveryFrom(pinned, "00".repeat(64) + signature.slice(128), fields)).toBe(false);
    // Another recipient, project or key id does not verify.
    expect(
      verifyDeliveryFrom(pinned, signature, { ...fields, recipientId: crypto.randomUUID() }),
    ).toBe(false);
    // A classical verifier never accepts a post-quantum seal.
    expect(verifyDelivery(owner.publicKey, ed, fields)).toBe(false);
  });

  it("refuses a classical signature once the signer's post-quantum key is pinned", () => {
    const { sealed, signature } = sealDelivery(pek, {
      ...base,
      recipientPublicKey: member.publicKey,
      signingKey: owner.secretKey,
    });
    const fields = { ...base, sealed };
    expect(signature).toHaveLength(128);
    expect(unsealKey(sealed as SealedKey, member.secretKey)).toEqual(pek);
    expect(verifyDeliveryFrom({ signingKey: owner.publicKey }, signature, fields)).toBe(true);
    expect(
      verifyDeliveryFrom(
        { signingKey: owner.publicKey, pqSigningKey: ownerPq.signingPublicKey },
        signature,
        fields,
      ),
    ).toBe(false);
  });

  it("keeps version 1 deliveries verifying as before", () => {
    const sealed = sealDelivery(pek, {
      ...base,
      recipientPublicKey: member.publicKey,
      signingKey: owner.secretKey,
    }).sealed as SealedKey;
    const signature = signDelivery(owner.secretKey, { ...base, sealed });
    expect(verifyDelivery(owner.publicKey, signature, { ...base, sealed })).toBe(true);
    expect(
      ed25519.verify(
        hexToBytes(signature),
        deliveryMessage({ ...base, sealed }),
        hexToBytes(owner.publicKey),
      ),
    ).toBe(true);
  });

  it("never derives from the X25519 secret: two app keys give unrelated identities", () => {
    expect(derivePqIdentity(seq(32, 1)).kemPublicKey).not.toBe(
      derivePqIdentity(seq(32, 2)).kemPublicKey,
    );
    expect(xwingPublicKey(seq(32, 1))).toHaveLength(2432);
  });
});
