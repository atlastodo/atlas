/**
 * Personal API tokens: `atlas_pat_` + base64url(16-byte token id ‖ 32-byte secret).
 * - The id is a UUID (v4 layout), the token's server-side id and the session's device id.
 * - HKDF over the secret (salted with the id) gives the auth value the server checks
 *   (`atlas-pat-auth-v1`, sent as hex and stored only hashed) and the key that wraps a copy of
 *   the DEK and X25519 private key (`atlas-pat-wrap-v1`). The server never sees the secret, so the
 *   wraps open only for whoever holds the token.
 * - Each wrap's associated data binds the account, the token id and which key it is, so a wrap
 *   moved to another token, account or slot does not open.
 */

import { b64, CoreError, coreCall, unb64 } from "../core";

export const API_TOKEN_PREFIX = "atlas_pat_";

export interface ApiTokenParts {
  /** The token id, as a lowercase UUID. */
  id: string;
  secret: Uint8Array;
}

/** A key wrapped for an API token, as `POST /auth/api-tokens` stores it. */
export interface ApiTokenWrap {
  v: 1;
  iv: string;
  ct: string;
}

export class InvalidApiTokenError extends Error {
  constructor() {
    super("not an Atlas API token");
    this.name = "InvalidApiTokenError";
  }
}

/** A fresh token: a random v4-layout id and a random secret. */
type TokenJson = { token: string; id: string; secret: string };

const partsOf = (t: TokenJson): ApiTokenParts => ({ id: t.id, secret: unb64(t.secret) });
const tokenArgs = (p: ApiTokenParts) => ({ id: p.id, secret: b64(p.secret) });

export function generateApiToken(): ApiTokenParts {
  return partsOf(coreCall<TokenJson>("generateApiToken"));
}

/** The token string a user copies into an integration. */
export function formatApiToken(parts: ApiTokenParts): string {
  return coreCall<TokenJson>("formatApiToken", tokenArgs(parts)).token;
}

/** Read a token string (surrounding whitespace allowed); throws {@link InvalidApiTokenError}. */
export function parseApiToken(token: string): ApiTokenParts {
  try {
    return partsOf(coreCall<TokenJson>("parseApiToken", { token: token.trim() }));
  } catch (e) {
    if (e instanceof CoreError) throw new InvalidApiTokenError();
    throw e;
  }
}

/** The values a token's secret derives: the auth value (hex) and the wrapping key. */
export function deriveApiTokenKeys(parts: ApiTokenParts): { auth: string; wrapKey: Uint8Array } {
  const k = coreCall<{ auth: string; wrapKey: string }>("deriveApiTokenKeys", tokenArgs(parts));
  return { auth: k.auth, wrapKey: unb64(k.wrapKey) };
}

/** Wrap the account's DEK and X25519 private key for the token `parts`. */
export function wrapKeysForApiToken(
  parts: ApiTokenParts,
  userId: string,
  keys: { dek: Uint8Array; privateKey: Uint8Array },
): { wrapped_dek: ApiTokenWrap; wrapped_private_key: ApiTokenWrap } {
  return coreCall("wrapKeysForApiToken", {
    ...tokenArgs(parts),
    userId,
    dek: b64(keys.dek),
    privateKey: b64(keys.privateKey),
  });
}

/**
 * Open the todo wraps a token session returned; throws when they are not this token's, or when the
 * token carries no todo key (a token for other apps only).
 */
export function unwrapApiTokenKeys(
  parts: ApiTokenParts,
  userId: string,
  wrapped: { wrapped_dek?: ApiTokenWrap; wrapped_private_key?: ApiTokenWrap },
): { dek: Uint8Array; privateKey: Uint8Array } {
  if (!wrapped.wrapped_dek || !wrapped.wrapped_private_key) {
    throw new Error("this API token carries no todo key");
  }
  const k = coreCall<{ dek: string; privateKey: string }>("unwrapApiTokenKeys", {
    ...tokenArgs(parts),
    userId,
    wrapped_dek: wrapped.wrapped_dek,
    wrapped_private_key: wrapped.wrapped_private_key,
  });
  return { dek: unb64(k.dek), privateKey: unb64(k.privateKey) };
}

function checkTokenApp(app: string): string {
  if (app === "todo") throw new Error("todo's key travels as wrapped_dek (wrapKeysForApiToken)");
  if (!/^[a-z][a-z0-9_]*$/.test(app)) throw new Error(`not an app id: ${app}`);
  return app;
}

/**
 * Wrap a non-todo app's key and X25519 identity for the token `parts`, as one `app_keys` entry
 * of `POST /auth/api-tokens`. The associated data names the app, so one app's wrap does not open
 * as another's.
 */
export function wrapAppKeysForApiToken(
  parts: ApiTokenParts,
  userId: string,
  app: string,
  keys: { appKey: Uint8Array; privateKey: Uint8Array },
): { wrapped_key: ApiTokenWrap; wrapped_private_key: ApiTokenWrap } {
  checkTokenApp(app);
  return coreCall("wrapAppKeysForApiToken", {
    ...tokenArgs(parts),
    userId,
    app,
    appKey: b64(keys.appKey),
    privateKey: b64(keys.privateKey),
  });
}

/** Open one `app_keys` entry a token session returned; throws when it is not this token's or app's. */
export function unwrapApiTokenAppKeys(
  parts: ApiTokenParts,
  userId: string,
  app: string,
  wrapped: { wrapped_key: ApiTokenWrap; wrapped_private_key: ApiTokenWrap },
): { appKey: Uint8Array; privateKey: Uint8Array } {
  checkTokenApp(app);
  const k = coreCall<{ appKey: string; privateKey: string }>("unwrapApiTokenAppKeys", {
    ...tokenArgs(parts),
    userId,
    app,
    wraps: wrapped,
  });
  return { appKey: unb64(k.appKey), privateKey: unb64(k.privateKey) };
}
