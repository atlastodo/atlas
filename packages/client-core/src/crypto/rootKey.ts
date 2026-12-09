/**
 * The account root key: a random 32-byte key above one key per app.
 *
 * - Unlock slots wrap the root. Each slot is the root under that slot's own wrapping key — the
 *   password-derived MEK (`"password"`), the phrase-derived recovery key (`"recovery"`), later a
 *   passkey's PRF output (`"passkey:<credential id>"`) — with {@link wrapRootKey}, whose associated
 *   data binds the account and the slot, so a wrap moved to another slot or account does not open.
 * - When the phrase is not at hand (an existing account migrating at sign-in) the recovery slot is
 *   instead sealed to the account's phrase-derived recovery public key ({@link sealRootKey}).
 * - The root wraps each app's key ({@link wrapAppKey}, bound to the account and the app), and an
 *   app key wraps that app's X25519 identity ({@link wrapAppPrivateKey}). The account's original DEK
 *   is the `todo` app key, so nothing encrypted before the root key existed changes.
 *
 * Nothing belonging to another app, nor the root itself, is ever wrapped under the todo key (the
 * old DEK): API tokens carry a copy of it.
 */

import { b64, coreCall, unb64 } from "../core";
import type { PqSealRandomness } from "./pq";
import { randomBytes } from "./utils";

export const TODO_APP = "todo";

/** Atlas Journal: its key and identity are a row under the root (`enableApp`). */
export const JOURNAL_APP = "journal";

/** A key wrapped under another (root slot, app key, app identity). */
export interface RootKeyWrap {
  v: 1;
  iv: string;
  ct: string;
}

/** A root key sealed to the recovery public key: `epk` is the ephemeral X25519 public key (hex). */
export interface SealedRootKeyWrap extends RootKeyWrap {
  epk: string;
}

/** A root key sealed with X-Wing to the recovery X-Wing key: `enc` is the encapsulation (hex). */
export interface PqSealedRootKeyWrap extends RootKeyWrap {
  kem: "xwing";
  enc: string;
}

/**
 * Which unlock slot a root wrap belongs to. Passkey slots name their credential, so each
 * passkey's wrap opens only as its own.
 */
export type RootKeySlot = "password" | "recovery" | `passkey:${string}`;

const KEY_BYTES = 32;

function checkKey(key: Uint8Array, what: string): Uint8Array {
  if (key.byteLength !== KEY_BYTES) throw new Error(`${what} must be ${KEY_BYTES} bytes`);
  return key;
}

const wrapOf = (w: RootKeyWrap) => ({ v: w.v, iv: w.iv, ct: w.ct });

export function generateRootKey(): Uint8Array {
  return randomBytes(KEY_BYTES);
}

/**
 * A fresh account id (v4 UUID) for a signup: the root wraps bind the id, so the client picks it
 * before the server has the account. Not `crypto.randomUUID()`, which Hermes lacks.
 */
export function generateAccountId(): string {
  return coreCall("generateAccountId");
}

/** Wrap the root under one unlock slot's 32-byte wrapping key (MEK, recovery key, passkey PRF). */
export function wrapRootKey(
  root: Uint8Array,
  wrappingKey: Uint8Array,
  userId: string,
  slot: RootKeySlot,
): RootKeyWrap {
  checkKey(root, "a root key");
  return coreCall("wrapRootKey", { root: b64(root), wrappingKey: b64(wrappingKey), userId, slot });
}

/** Open a {@link wrapRootKey} wrap; throws for the wrong key, account or slot. */
export function unwrapRootKey(
  wrap: RootKeyWrap,
  wrappingKey: Uint8Array,
  userId: string,
  slot: RootKeySlot,
): Uint8Array {
  if (wrap.v !== 1) throw new Error("unknown root key wrap version");
  return unb64(
    coreCall("unwrapRootKey", { wrap: wrapOf(wrap), wrappingKey: b64(wrappingKey), userId, slot }),
  );
}

/**
 * Seal the root to the account's recovery public key (hex), for a recovery slot written without
 * the phrase. Anyone can seal, so whoever opens one checks the root against the todo key.
 */
export function sealRootKey(
  root: Uint8Array,
  recoveryPublicKeyHex: string,
  userId: string,
): SealedRootKeyWrap {
  checkKey(root, "a root key");
  return coreCall("sealRootKey", {
    root: b64(root),
    recoveryPublicKey: recoveryPublicKeyHex,
    userId,
  });
}

/**
 * Seal the root with X-Wing to the account's recovery X-Wing key (hex): the post-quantum form of
 * {@link sealRootKey}, and the only one this client writes.
 */
export function sealRootKeyPq(
  root: Uint8Array,
  recoveryKemPublicKey: string,
  userId: string,
  rand?: PqSealRandomness,
): PqSealedRootKeyWrap {
  checkKey(root, "a root key");
  return coreCall("sealRootKeyPq", {
    root: b64(root),
    recoveryKemPublicKey,
    userId,
    randomness: rand && b64(rand.encapsulation),
    iv: rand && b64(rand.iv),
  });
}

/** Open a {@link sealRootKeyPq} seal with the recovery X-Wing seed. */
export function unsealRootKeyPq(
  sealed: PqSealedRootKeyWrap,
  recoveryKemSeed: Uint8Array,
  userId: string,
): Uint8Array {
  if (sealed.v !== 1) throw new Error("unknown root key wrap version");
  return unb64(
    coreCall("unsealRootKeyPq", {
      sealed: { ...wrapOf(sealed), kem: sealed.kem, enc: sealed.enc },
      recoveryKemSeed: b64(recoveryKemSeed),
      userId,
    }),
  );
}

/** Open a {@link sealRootKey} seal with the recovery secret key. */
export function unsealRootKey(
  sealed: SealedRootKeyWrap,
  recoverySecretKey: Uint8Array,
  userId: string,
): Uint8Array {
  return unb64(
    coreCall("unsealRootKey", {
      sealed: { ...wrapOf(sealed), epk: sealed.epk },
      recoverySecret: b64(recoverySecretKey),
      userId,
    }),
  );
}

/**
 * Open a recovery slot in either form with the phrase's keys. The server pads the phrase form with
 * a stand-in `epk`, so both are tried; throws when neither opens.
 */
export function openRecoverySlot(
  slot: RootKeyWrap & { epk?: string; kem?: string; enc?: string },
  recovery: { wrapKey: Uint8Array; secretKey: Uint8Array; kemSeed?: Uint8Array },
  userId: string,
): Uint8Array {
  return unb64(
    coreCall("openRecoverySlot", {
      slot,
      wrapKey: b64(recovery.wrapKey),
      secretKey: b64(recovery.secretKey),
      kemSeed: recovery.kemSeed && b64(recovery.kemSeed),
      userId,
    }),
  );
}

/** Wrap an app's key under the root. For `todo` the app key is the account's DEK. */
export function wrapAppKey(
  appKey: Uint8Array,
  root: Uint8Array,
  userId: string,
  app: string,
): RootKeyWrap {
  checkKey(root, "a root key");
  checkKey(appKey, "an app key");
  return coreCall("wrapAppKey", { appKey: b64(appKey), root: b64(root), userId, app });
}

export function unwrapAppKey(
  wrap: RootKeyWrap,
  root: Uint8Array,
  userId: string,
  app: string,
): Uint8Array {
  if (wrap.v !== 1) throw new Error("unknown app key wrap version");
  return unb64(coreCall("unwrapAppKey", { wrap: wrapOf(wrap), root: b64(root), userId, app }));
}

/** Wrap an app's X25519 identity private key under that app's key. */
export function wrapAppPrivateKey(
  privateKey: Uint8Array,
  appKey: Uint8Array,
  userId: string,
  app: string,
): RootKeyWrap {
  checkKey(appKey, "an app key");
  checkKey(privateKey, "a private key");
  return coreCall("wrapAppPrivateKey", {
    privateKey: b64(privateKey),
    appKey: b64(appKey),
    userId,
    app,
  });
}

export function unwrapAppPrivateKey(
  wrap: RootKeyWrap,
  appKey: Uint8Array,
  userId: string,
  app: string,
): Uint8Array {
  if (wrap.v !== 1) throw new Error("unknown private key wrap version");
  return unb64(
    coreCall("unwrapAppPrivateKey", { wrap: wrapOf(wrap), appKey: b64(appKey), userId, app }),
  );
}
