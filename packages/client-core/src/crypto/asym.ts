/**
 * X25519 keypairs and sealed keys (ephemeral X25519, HKDF-SHA256 'atlas-seal-v1', AES-256-GCM),
 * run by the client core.
 */
import { b64, coreCall, unb64 } from "../core";
import type { EncryptedPayload } from "./aes";

export interface UserKeypair {
  publicKey: string;
  secretKey: Uint8Array;
}

export interface SealedKey {
  ephemeralPublicKey: string;
  encryptedKey: EncryptedPayload;
}

export function generateUserKeypair(): UserKeypair {
  const k = coreCall<{ publicKey: string; secretKey: string }>("generateX25519Keypair");
  return { publicKey: k.publicKey, secretKey: unb64(k.secretKey) };
}

export function getPublicKey(secretKey: Uint8Array): string {
  return coreCall("x25519PublicKey", { secretKey: b64(secretKey) });
}

export function sealKey(targetKey: Uint8Array, recipientPublicKeyHex: string): SealedKey {
  return coreCall("sealKey", { target: b64(targetKey), recipientPublicKey: recipientPublicKeyHex });
}

export function unsealKey(sealed: SealedKey, recipientSecretKey: Uint8Array): Uint8Array {
  return unb64(
    coreCall("unsealKey", {
      sealed: { ephemeralPublicKey: sealed.ephemeralPublicKey, encryptedKey: sealed.encryptedKey },
      secretKey: b64(recipientSecretKey),
    }),
  );
}
