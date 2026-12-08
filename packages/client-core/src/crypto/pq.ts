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
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { ml_dsa65 } from "@noble/post-quantum/ml-dsa.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { hkdf } from "@noble/hashes/hkdf.js";
import { gcm } from "@noble/ciphers/aes.js";
import { decryptAesGcm, type EncryptedPayload } from "./aes";
import { bytesToBase64, bytesToHex, hexToBytes, randomBytes, utf8ToBytes } from "./utils";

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
  /** The ML-DSA-65 secret key (expanded, 4032 bytes). */
  signingSecretKey: Uint8Array;
  signingPublicKey: string;
}

const KEM_INFO = "atlas-xwing-identity-v1";
const SIG_INFO = "atlas-mldsa65-identity-v1";
const RECOVERY_KEM_INFO = "atlas-recovery-kem-v1";
const SEAL_INFO = "atlas-seal-v2";
const FINGERPRINT_DOMAIN = utf8ToBytes("atlas-pq-identity-v1");

const derive = (ikm: Uint8Array, info: string, salt?: Uint8Array) =>
  hkdf(sha256, ikm, salt, utf8ToBytes(info), 32);

/** The post-quantum identity of the account whose app key (for todo, the DEK) is `appKey`. */
export function derivePqIdentity(appKey: Uint8Array): PqIdentity {
  if (appKey.byteLength !== 32) throw new Error("an app key is 32 bytes");
  const kemSeed = derive(appKey, KEM_INFO);
  const sig = ml_dsa65.keygen(derive(appKey, SIG_INFO));
  return {
    kemSeed,
    kemPublicKey: xwingPublicKey(kemSeed),
    signingSecretKey: sig.secretKey,
    signingPublicKey: bytesToHex(sig.publicKey),
  };
}

/** The recovery X-Wing seed: from the phrase's BIP-39 seed and the account salt, like the rest. */
export function deriveRecoveryKemSeed(phraseSeed: Uint8Array, salt: Uint8Array): Uint8Array {
  return derive(phraseSeed, RECOVERY_KEM_INFO, salt);
}

export function xwingPublicKey(seed: Uint8Array): string {
  return bytesToHex(ml_kem768_x25519.keygen(seed).publicKey);
}

/**
 * A fingerprint of a post-quantum identity (hex SHA-256 over a domain, the X-Wing key and the
 * ML-DSA-65 key): what the trust state pins and safety numbers cover.
 */
export function pqFingerprint(kemPublicKey: string, signingPublicKey: string): string {
  const kem = hexToBytes(kemPublicKey.toLowerCase());
  const sig = hexToBytes(signingPublicKey.toLowerCase());
  if (kem.length !== XWING_PUBLIC_KEY_BYTES) throw new Error("not an X-Wing public key");
  if (sig.length !== MLDSA65_PUBLIC_KEY_BYTES) throw new Error("not an ML-DSA-65 public key");
  const input = new Uint8Array(FINGERPRINT_DOMAIN.length + kem.length + sig.length);
  input.set(FINGERPRINT_DOMAIN, 0);
  input.set(kem, FINGERPRINT_DOMAIN.length);
  input.set(sig, FINGERPRINT_DOMAIN.length + kem.length);
  return bytesToHex(sha256(input));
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
  const pk = hexToBytes(recipientPublicKey.toLowerCase());
  if (pk.length !== XWING_PUBLIC_KEY_BYTES) throw new Error("not an X-Wing public key");
  const { cipherText, sharedSecret } = ml_kem768_x25519.encapsulate(pk, rand?.encapsulation);
  const key = derive(sharedSecret, info);
  const iv = rand?.iv ?? randomBytes(12);
  const ct = gcm(key, iv, aad).encrypt(target);
  sharedSecret.fill(0);
  key.fill(0);
  return {
    encapsulated: bytesToHex(cipherText),
    encryptedKey: { iv: bytesToBase64(iv), ct: bytesToBase64(ct) },
  };
}

export function xwingOpen(
  sealed: { encapsulated: string; encryptedKey: EncryptedPayload },
  seed: Uint8Array,
  info: string,
  aad?: Uint8Array,
): Uint8Array {
  const ct = hexToBytes(sealed.encapsulated.toLowerCase());
  if (ct.length !== XWING_CIPHERTEXT_BYTES) throw new Error("not an X-Wing ciphertext");
  const sharedSecret = ml_kem768_x25519.decapsulate(ct, seed);
  const key = derive(sharedSecret, info);
  try {
    return decryptAesGcm(key, sealed.encryptedKey, aad);
  } finally {
    sharedSecret.fill(0);
    key.fill(0);
  }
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
  return {
    kem: "xwing",
    ...xwingSeal(targetKey, recipientKemPublicKey, SEAL_INFO, undefined, rand),
  };
}

export function unsealKeyPq(sealed: PqSealedKey, kemSeed: Uint8Array): Uint8Array {
  return xwingOpen(sealed, kemSeed, SEAL_INFO);
}

/** ML-DSA-65 over `message` (empty context). `deterministic` is for the vectors only. */
export function mlDsaSign(
  secretKey: Uint8Array,
  message: Uint8Array,
  deterministic = false,
): Uint8Array {
  return ml_dsa65.sign(message, secretKey, deterministic ? { extraEntropy: false } : {});
}

export function mlDsaVerify(
  publicKey: string,
  signature: Uint8Array,
  message: Uint8Array,
): boolean {
  try {
    const pk = hexToBytes(publicKey.toLowerCase());
    if (pk.length !== MLDSA65_PUBLIC_KEY_BYTES || signature.length !== MLDSA65_SIGNATURE_BYTES) {
      return false;
    }
    return ml_dsa65.verify(signature, message, pk);
  } catch {
    return false;
  }
}
