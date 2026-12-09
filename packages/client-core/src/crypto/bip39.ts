/**
 * The recovery phrase: 24 BIP-39 English words, and the keys it derives for an account's salt
 * (the recovery slot's wrap key, the X25519 key recovery challenges are sealed to, and the X-Wing
 * key of version 3 challenges and sealed slots). Run by the client core.
 */
import { coreCall, unb64 } from "../core";
import type { UserKeypair } from "./asym";

export function generateRecoveryPhrase(): string {
  return coreCall("generateRecoveryPhrase");
}

/** Whether `phrase` is a valid mnemonic, ignoring case and spacing. */
export function validateRecoveryPhrase(phrase: string): boolean {
  return coreCall("validateRecoveryPhrase", { phrase });
}

export function deriveRecoveryKey(phrase: string, saltHex: string): Uint8Array {
  return deriveRecoveryKeys(phrase, saltHex).wrapKey;
}

export function deriveRecoveryAuthKeypair(phrase: string, saltHex: string): UserKeypair {
  return deriveRecoveryKeys(phrase, saltHex).auth;
}

/** Throws for an invalid phrase. */
export function deriveRecoveryKeys(
  phrase: string,
  saltHex: string,
): { wrapKey: Uint8Array; auth: UserKeypair; kem: { seed: Uint8Array; publicKey: string } } {
  if (!validateRecoveryPhrase(phrase)) throw new Error("Invalid BIP-39 recovery phrase");
  const k = coreCall<{
    wrapKey: string;
    authSecretKey: string;
    authPublicKey: string;
    kemSeed: string;
    kemPublicKey: string;
  }>("deriveRecoveryKeys", { phrase, salt: saltHex });
  return {
    wrapKey: unb64(k.wrapKey),
    auth: { secretKey: unb64(k.authSecretKey), publicKey: k.authPublicKey },
    kem: { seed: unb64(k.kemSeed), publicKey: k.kemPublicKey },
  };
}
