import { b64, coreCall, unb64 } from "../core";
import { bytesToUtf8, utf8ToBytes } from "./utils";

export interface EncryptedPayload {
  iv: string;
  ct: string;
}

/**
 * AES-256-GCM encryption with a fresh 12-byte IV. `aad` is authenticated but not encrypted:
 * decryption fails unless the same bytes are supplied.
 */
export function encryptAesGcm(
  key: Uint8Array,
  plaintext: Uint8Array | string,
  aad?: Uint8Array,
): EncryptedPayload {
  if (key.byteLength !== 32) {
    throw new Error(`AES-256 key must be 32 bytes, got ${key.byteLength}`);
  }
  const data = typeof plaintext === "string" ? utf8ToBytes(plaintext) : plaintext;
  return coreCall("encryptAesGcm", { key: b64(key), data: b64(data), aad: aad && b64(aad) });
}

export function decryptAesGcm(
  key: Uint8Array,
  payload: EncryptedPayload,
  aad?: Uint8Array,
): Uint8Array {
  if (key.byteLength !== 32) {
    throw new Error(`AES-256 key must be 32 bytes, got ${key.byteLength}`);
  }
  return unb64(
    coreCall("decryptAesGcm", {
      key: b64(key),
      payload: { iv: payload.iv, ct: payload.ct },
      aad: aad && b64(aad),
    }),
  );
}

export function encryptJson(key: Uint8Array, data: unknown): EncryptedPayload {
  return encryptAesGcm(key, JSON.stringify(data));
}

export function decryptJson<T = unknown>(key: Uint8Array, payload: EncryptedPayload): T {
  return JSON.parse(bytesToUtf8(decryptAesGcm(key, payload))) as T;
}
