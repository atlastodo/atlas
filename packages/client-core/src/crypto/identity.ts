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

import { b64, coreCall, unb64 } from "../core";
import type { SealedKey } from "./asym";
import type { PqSealedKey } from "./pq";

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
  const k = coreCall<{ publicKey: string; secretKey: string }>("generateSigningKeypair");
  return { publicKey: k.publicKey, secretKey: unb64(k.secretKey) };
}

export function signingPublicKey(secretKey: Uint8Array): string {
  return coreCall("signingPublicKey", { secretKey: b64(secretKey) });
}

export function wrapSigningKey(secretKey: Uint8Array, dek: Uint8Array): WrappedSigningKey {
  return coreCall("wrapSigningKey", { secretKey: b64(secretKey), dek: b64(dek) });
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
  return unb64(
    coreCall("unwrapSigningKey", {
      wrapped: { iv: wrapped.iv, ct: wrapped.ct },
      dek: b64(dek),
      publicKey,
    }),
  );
}

export interface DeliveryFields {
  projectId: string;
  recipientId: string;
  keyId: string;
  sealed: SealedKey | PqSealedKey;
}

/**
 * The signed bytes: each field length-prefixed (u32 big-endian) so no two deliveries encode alike;
 * ids lowercased; the sealed key as bytes, not JSON. Version 1 (Ed25519 alone) covers only an
 * X25519 seal; version 2 (hybrid) names the seal's form, so neither can pass for the other.
 */
const deliveryArgs = (f: DeliveryFields) => ({
  projectId: f.projectId,
  recipientId: f.recipientId,
  keyId: f.keyId,
  sealed: f.sealed,
});

export function deliveryMessage(fields: DeliveryFields, version: 1 | 2 = 1): Uint8Array {
  return unb64(coreCall("deliveryMessage", { ...deliveryArgs(fields), version }));
}

export function signDelivery(secretKey: Uint8Array, fields: DeliveryFields): string {
  return coreCall("signDelivery", { ...deliveryArgs(fields), secretKey: b64(secretKey) });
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
  return coreCall("signDeliveryHybrid", {
    ...deliveryArgs(fields),
    secretKey: b64(secretKey),
    pqSeed: b64(pqSecretKey),
    deterministic,
  });
}

/** Version 1 only: an Ed25519 signature over an X25519 delivery. */
export function verifyDelivery(
  publicKey: string,
  signature: string,
  fields: DeliveryFields,
): boolean {
  try {
    return coreCall("verifyDelivery", { ...deliveryArgs(fields), publicKey, signature });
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
  try {
    return coreCall("verifyDeliveryFrom", {
      ...deliveryArgs(fields),
      signingKey: signer.signingKey,
      pqSigningKey: signer.pqSigningKey ?? null,
      signature,
    });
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
  return coreCall("sealDelivery", {
    pek: b64(pek),
    projectId: opts.projectId,
    recipientId: opts.recipientId,
    keyId: opts.keyId,
    recipientPublicKey: opts.recipientPublicKey,
    recipientKemPublicKey: opts.recipientKemPublicKey ?? null,
    signingKey: b64(opts.signingKey),
    pqSeed: opts.pqSigningKey ? b64(opts.pqSigningKey) : null,
  });
}

export interface IdentityKeys {
  userId: string;
  publicKey: string;
  signingKey: string;
  /** `pqFingerprint` of the account's post-quantum keys, when it has them (version 2). */
  pqFingerprint?: string | null;
}

/**
 * The safety number of two accounts: 60 digits, the same from either side; changes with either
 * account's X25519, Ed25519 or (version 2) post-quantum keys.
 */
export function safetyNumber(a: IdentityKeys, b: IdentityKeys): string {
  return coreCall("safetyNumber", { a, b });
}

export function safetyNumberGroups(number: string): string[] {
  return number.match(/\d{5}/g) ?? [];
}
