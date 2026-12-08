/**
 * The Ed25519 identity signing key, delivery signatures and safety numbers.
 * - The private half is wrapped under the DEK (bound to its public half), so a password change,
 *   recovery or KDF change never touches it.
 * - An owner signs each delivery over a length-prefixed encoding of a domain string, project id,
 *   recipient id, key id and sealed bytes; a made-up or moved delivery does not verify against the
 *   pinned key.
 * - A safety number is Signal's construction over both identity keys and both account ids, sorted
 *   so both members see the same 60 digits.
 */

import { ed25519 } from "@noble/curves/ed25519.js";
import { sha512 } from "@noble/hashes/sha2.js";
import { decryptAesGcm, encryptAesGcm } from "./aes";
import { sealKey, type SealedKey } from "./asym";
import {
  HYBRID_SIGNATURE_BYTES,
  isPqSealedKey,
  mlDsaSign,
  mlDsaVerify,
  sealKeyPq,
  type PqSealedKey,
} from "./pq";
import { base64ToBytes, bytesToHex, hexToBytes, utf8ToBytes } from "./utils";

export interface SigningKeypair {
  publicKey: string;
  secretKey: Uint8Array;
}

export interface WrappedSigningKey {
  v: 1;
  iv: string;
  ct: string;
}

export function generateSigningKeypair(): SigningKeypair {
  const { secretKey, publicKey } = ed25519.keygen();
  return { publicKey: bytesToHex(publicKey), secretKey };
}

export function signingPublicKey(secretKey: Uint8Array): string {
  return bytesToHex(ed25519.getPublicKey(secretKey));
}

const signingWrapAad = (publicKey: string) =>
  utf8ToBytes(JSON.stringify(["atlas-signing-key-wrap", 1, publicKey.toLowerCase()]));

export function wrapSigningKey(secretKey: Uint8Array, dek: Uint8Array): WrappedSigningKey {
  return { v: 1, ...encryptAesGcm(dek, secretKey, signingWrapAad(signingPublicKey(secretKey))) };
}

/**
 * Open a stored signing key published as `publicKey`; throws if the DEK does not open it for that
 * key or it is not that key's secret half.
 */
export function unwrapSigningKey(
  wrapped: { iv: string; ct: string },
  dek: Uint8Array,
  publicKey: string,
): Uint8Array {
  const secretKey = decryptAesGcm(dek, wrapped, signingWrapAad(publicKey));
  if (secretKey.byteLength !== 32) throw new Error("the signing key is not 32 bytes");
  if (signingPublicKey(secretKey) !== publicKey.toLowerCase()) {
    throw new Error("the stored signing key does not match the published one");
  }
  return secretKey;
}

export interface DeliveryFields {
  projectId: string;
  recipientId: string;
  keyId: string;
  sealed: SealedKey | PqSealedKey;
}

const DELIVERY_DOMAIN = "atlas-key-delivery-v1";
const DELIVERY_DOMAIN_V2 = "atlas-key-delivery-v2";

function lengthPrefixed(parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + 4 + p.length, 0);
  const out = new Uint8Array(total);
  const view = new DataView(out.buffer);
  let at = 0;
  for (const part of parts) {
    view.setUint32(at, part.length);
    out.set(part, at + 4);
    at += 4 + part.length;
  }
  return out;
}

/**
 * The signed bytes: each field length-prefixed (u32 big-endian) so no two deliveries encode alike;
 * ids lowercased; the sealed key as bytes, not JSON. Version 1 (Ed25519 alone) covers only an
 * X25519 seal; version 2 (hybrid) names the seal's form, so neither can pass for the other.
 */
export function deliveryMessage(fields: DeliveryFields, version: 1 | 2 = 1): Uint8Array {
  const head = [
    utf8ToBytes(fields.projectId.toLowerCase()),
    utf8ToBytes(fields.recipientId.toLowerCase()),
    utf8ToBytes(fields.keyId),
  ];
  const { sealed } = fields;
  const body = isPqSealedKey(sealed)
    ? [utf8ToBytes("xwing"), hexToBytes(sealed.encapsulated.toLowerCase())]
    : [utf8ToBytes("x25519"), hexToBytes(sealed.ephemeralPublicKey)];
  const box = [base64ToBytes(sealed.encryptedKey.iv), base64ToBytes(sealed.encryptedKey.ct)];
  if (version === 1) {
    if (isPqSealedKey(sealed)) throw new Error("a version 1 delivery is sealed with X25519");
    return lengthPrefixed([utf8ToBytes(DELIVERY_DOMAIN), ...head, body[1]!, ...box]);
  }
  return lengthPrefixed([utf8ToBytes(DELIVERY_DOMAIN_V2), ...head, ...body, ...box]);
}

export function signDelivery(secretKey: Uint8Array, fields: DeliveryFields): string {
  return bytesToHex(ed25519.sign(deliveryMessage(fields, 1), secretKey));
}

/**
 * A hybrid delivery signature (hex): Ed25519 then ML-DSA-65, both over the version 2 message.
 * `deterministic` (ML-DSA without fresh randomness) is for the vectors only.
 */
export function signDeliveryHybrid(
  secretKey: Uint8Array,
  pqSecretKey: Uint8Array,
  fields: DeliveryFields,
  deterministic = false,
): string {
  const message = deliveryMessage(fields, 2);
  const out = new Uint8Array(HYBRID_SIGNATURE_BYTES);
  out.set(ed25519.sign(message, secretKey), 0);
  out.set(mlDsaSign(pqSecretKey, message, deterministic), 64);
  return bytesToHex(out);
}

/** Version 1 only: an Ed25519 signature over an X25519 delivery. */
export function verifyDelivery(
  publicKey: string,
  signature: string,
  fields: DeliveryFields,
): boolean {
  try {
    if (isPqSealedKey(fields.sealed) || signature.length !== 128) return false;
    return ed25519.verify(hexToBytes(signature), deliveryMessage(fields, 1), hexToBytes(publicKey));
  } catch {
    return false;
  }
}

/**
 * Verify a delivery against the signer's pinned keys. Once a post-quantum signing key is pinned
 * only a hybrid signature counts, so a server cannot strip the ML-DSA half; a hybrid signature
 * counts only when both halves verify.
 */
export function verifyDeliveryFrom(
  signer: { signingKey: string; pqSigningKey?: string | null },
  signature: string,
  fields: DeliveryFields,
): boolean {
  if (!signer.pqSigningKey) return verifyDelivery(signer.signingKey, signature, fields);
  try {
    const bytes = hexToBytes(signature);
    if (bytes.length !== HYBRID_SIGNATURE_BYTES) return false;
    const message = deliveryMessage(fields, 2);
    return (
      ed25519.verify(bytes.subarray(0, 64), message, hexToBytes(signer.signingKey)) &&
      mlDsaVerify(signer.pqSigningKey, bytes.subarray(64), message)
    );
  } catch {
    return false;
  }
}

/**
 * Seal and sign a project key for a member. With the member's X-Wing key it is sealed with X-Wing,
 * else with X25519; with the sender's ML-DSA-65 key it is signed hybrid, else with Ed25519 alone
 * (which covers only an X25519 seal).
 */
export function sealDelivery(
  pek: Uint8Array,
  opts: {
    projectId: string;
    recipientId: string;
    recipientPublicKey: string;
    /** The member's X-Wing key; when set, the delivery is sealed with it. */
    recipientKemPublicKey?: string | null;
    keyId: string;
    signingKey: Uint8Array;
    /** The sender's ML-DSA-65 secret key; when set, the signature is hybrid. */
    pqSigningKey?: Uint8Array | null;
  },
): { sealed: SealedKey | PqSealedKey; signature: string } {
  const sealed = opts.recipientKemPublicKey
    ? sealKeyPq(pek, opts.recipientKemPublicKey)
    : sealKey(pek, opts.recipientPublicKey);
  const fields = {
    projectId: opts.projectId,
    recipientId: opts.recipientId,
    keyId: opts.keyId,
    sealed,
  };
  const signature = opts.pqSigningKey
    ? signDeliveryHybrid(opts.signingKey, opts.pqSigningKey, fields)
    : signDelivery(opts.signingKey, fields);
  return { sealed, signature };
}

export interface IdentityKeys {
  userId: string;
  publicKey: string;
  signingKey: string;
  /** `pqFingerprint` of the account's post-quantum keys, when it has them (version 2). */
  pqFingerprint?: string | null;
}

const SAFETY_NUMBER_VERSION = new Uint8Array([0, 1]);
const SAFETY_NUMBER_VERSION_PQ = new Uint8Array([0, 2]);
const SAFETY_NUMBER_ITERATIONS = 5200;

function fingerprintDigits(side: IdentityKeys): string {
  // Version 2 adds the post-quantum fingerprint, so a swapped X-Wing or ML-DSA key shows too.
  const pq = side.pqFingerprint ? hexToBytes(side.pqFingerprint) : null;
  const version = pq ? SAFETY_NUMBER_VERSION_PQ : SAFETY_NUMBER_VERSION;
  const keys = new Uint8Array(pq ? 96 : 64);
  keys.set(hexToBytes(side.publicKey), 0);
  keys.set(hexToBytes(side.signingKey), 32);
  if (pq) keys.set(pq, 64);
  const id = utf8ToBytes(side.userId.toLowerCase());
  const first = new Uint8Array(version.length + keys.length + id.length);
  first.set(version, 0);
  first.set(keys, version.length);
  first.set(id, version.length + keys.length);
  let hash = sha512(first);
  const round = new Uint8Array(hash.length + keys.length);
  for (let i = 0; i < SAFETY_NUMBER_ITERATIONS; i++) {
    round.set(hash, 0);
    round.set(keys, hash.length);
    hash = sha512(round);
  }
  let digits = "";
  for (let chunk = 0; chunk < 6; chunk++) {
    let n = 0;
    for (let b = 0; b < 5; b++) n = n * 256 + hash[chunk * 5 + b]!;
    digits += String(n % 100000).padStart(5, "0");
  }
  return digits;
}

/**
 * The safety number of two accounts: 60 digits, the same from either side; changes with either
 * account's X25519, Ed25519 or (version 2) post-quantum keys.
 */
export function safetyNumber(a: IdentityKeys, b: IdentityKeys): string {
  const sides = [fingerprintDigits(a), fingerprintDigits(b)].sort();
  return sides.join("");
}

export function safetyNumberGroups(number: string): string[] {
  return number.match(/\d{5}/g) ?? [];
}
