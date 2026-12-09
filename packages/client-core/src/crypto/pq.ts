/**
 * Post-quantum halves of the account's public-key crypto (docs/decisions/0007):
 *
 * - X-Wing (ML-KEM-768 + X25519, draft-connolly-cfrg-xwing-kem) seals a key to an account: project
 *   key deliveries, the server's recovery challenge and the phrase-less recovery slot.
 * - ML-DSA-65 (FIPS 204) signs next to Ed25519; a hybrid signature is both, and both must verify.
 * - The account's X-Wing and ML-DSA-65 keys come from its app key (for todo, the DEK) by HKDF, and
 *   the recovery X-Wing key from the phrase's seed. Never from an X25519 or Ed25519 secret: a
 *   quantum computer could recover those from their public halves.
 *
 * Byte layouts are pinned by `test-vectors/pq_vectors.json`.
 */
import { b64, coreCall, unb64 } from "../core";
import type { EncryptedPayload } from "./aes";
import { bytesToHex, hexToBytes } from "./utils";

/** X-Wing sizes in bytes. The secret key is the 32-byte seed. */
export const XWING_PUBLIC_KEY_BYTES = 1216;
export const XWING_CIPHERTEXT_BYTES = 1120;
/** ML-DSA-65 sizes in bytes. */
export const MLDSA65_PUBLIC_KEY_BYTES = 1952;
export const MLDSA65_SIGNATURE_BYTES = 3309;
/** A hybrid signature: Ed25519 (64 bytes) then ML-DSA-65. */
export const HYBRID_SIGNATURE_BYTES = 64 + MLDSA65_SIGNATURE_BYTES;

/** The account's post-quantum identity, derived from an app key. */
export interface PqIdentity {
  /** The X-Wing secret key (its seed). */
  kemSeed: Uint8Array;
  kemPublicKey: string;
  /** The ML-DSA-65 secret key as its 32-byte seed (FIPS 204 ξ). */
  signingSecretKey: Uint8Array;
  signingPublicKey: string;
}

/** The post-quantum identity of the account whose app key (for todo, the DEK) is `appKey`. */
export function derivePqIdentity(appKey: Uint8Array): PqIdentity {
  if (appKey.byteLength !== 32) throw new Error("an app key is 32 bytes");
  const id = coreCall<{
    kemSeed: string;
    signingSeed: string;
    kemPublicKey: string;
    signingPublicKey: string;
  }>("derivePqIdentity", { appKey: b64(appKey) });
  return {
    kemSeed: unb64(id.kemSeed),
    kemPublicKey: id.kemPublicKey,
    signingSecretKey: unb64(id.signingSeed),
    signingPublicKey: id.signingPublicKey,
  };
}

/** The recovery X-Wing seed: from the phrase's BIP-39 seed and the account salt, like the rest. */
export function deriveRecoveryKemSeed(phraseSeed: Uint8Array, salt: Uint8Array): Uint8Array {
  return unb64(coreCall("deriveRecoveryKemSeed", { phraseSeed: b64(phraseSeed), salt: b64(salt) }));
}

export function xwingPublicKey(seed: Uint8Array): string {
  return coreCall("xwingPublicKey", { seed: b64(seed) });
}

/**
 * A fingerprint of a post-quantum identity (hex SHA-256 over a domain, the X-Wing key and the
 * ML-DSA-65 key): what the trust state pins and safety numbers cover.
 */
export function pqFingerprint(kemPublicKey: string, signingPublicKey: string): string {
  return coreCall("pqFingerprint", { kemPublicKey, signingPublicKey });
}

export function isXwingPublicKey(hex: unknown): hex is string {
  return (
    typeof hex === "string" && /^[0-9a-f]+$/.test(hex) && hex.length === XWING_PUBLIC_KEY_BYTES * 2
  );
}

export function isMlDsa65PublicKey(hex: unknown): hex is string {
  return (
    typeof hex === "string" &&
    /^[0-9a-f]+$/.test(hex) &&
    hex.length === MLDSA65_PUBLIC_KEY_BYTES * 2
  );
}

/** A key sealed with X-Wing: the encapsulation (hex) and the key under AES-256-GCM. */
export interface PqSealedKey {
  kem: "xwing";
  encapsulated: string;
  encryptedKey: EncryptedPayload;
}

export function isPqSealedKey(v: unknown): v is PqSealedKey {
  if (!v || typeof v !== "object") return false;
  const o = v as Record<string, unknown>;
  const ek = o.encryptedKey as Record<string, unknown> | undefined;
  return (
    o.kem === "xwing" &&
    typeof o.encapsulated === "string" &&
    o.encapsulated.length === XWING_CIPHERTEXT_BYTES * 2 &&
    !!ek &&
    typeof ek.iv === "string" &&
    typeof ek.ct === "string"
  );
}

/** Deterministic inputs, for the vectors only. */
export interface PqSealRandomness {
  /** 64 bytes: ML-KEM's message, then the X25519 ephemeral seed. */
  encapsulation: Uint8Array;
  iv: Uint8Array;
}

/** X-Wing encapsulation, then HKDF-SHA256 to an AES-256-GCM key. */
export function xwingSeal(
  target: Uint8Array,
  recipientPublicKey: string,
  info: string,
  aad?: Uint8Array,
  rand?: PqSealRandomness,
): { encapsulated: string; encryptedKey: EncryptedPayload } {
  return coreCall("xwingSeal", {
    target: b64(target),
    recipientPublicKey,
    info,
    aad: aad && b64(aad),
    randomness: rand && b64(rand.encapsulation),
    iv: rand && b64(rand.iv),
  });
}

export function xwingOpen(
  sealed: { encapsulated: string; encryptedKey: EncryptedPayload },
  seed: Uint8Array,
  info: string,
  aad?: Uint8Array,
): Uint8Array {
  return unb64(
    coreCall("xwingOpen", {
      sealed: { encapsulated: sealed.encapsulated, encryptedKey: sealed.encryptedKey },
      seed: b64(seed),
      info,
      aad: aad && b64(aad),
    }),
  );
}

/**
 * Seal a symmetric key (a project key, a challenge nonce) to an account's X-Wing public key: the
 * post-quantum `sealKey`.
 */
export function sealKeyPq(
  targetKey: Uint8Array,
  recipientKemPublicKey: string,
  rand?: PqSealRandomness,
): PqSealedKey {
  return coreCall("sealKeyPq", {
    target: b64(targetKey),
    recipientKemPublicKey,
    randomness: rand && b64(rand.encapsulation),
    iv: rand && b64(rand.iv),
  });
}

export function unsealKeyPq(sealed: PqSealedKey, kemSeed: Uint8Array): Uint8Array {
  return unb64(
    coreCall("unsealKeyPq", {
      sealed: {
        kem: sealed.kem,
        encapsulated: sealed.encapsulated,
        encryptedKey: sealed.encryptedKey,
      },
      kemSeed: b64(kemSeed),
    }),
  );
}

/** ML-DSA-65 over `message` (empty context). `deterministic` is for the vectors only. */
export function mlDsaSign(
  secretKey: Uint8Array,
  message: Uint8Array,
  deterministic = false,
): Uint8Array {
  return hexToBytes(
    coreCall("mlDsaSign", { seed: b64(secretKey), message: b64(message), deterministic }),
  );
}

export function mlDsaVerify(
  publicKey: string,
  signature: Uint8Array,
  message: Uint8Array,
): boolean {
  try {
    if (signature.length !== MLDSA65_SIGNATURE_BYTES) return false;
    return coreCall("mlDsaVerify", {
      publicKey,
      signature: bytesToHex(signature),
      message: b64(message),
    });
  } catch {
    return false;
  }
}
