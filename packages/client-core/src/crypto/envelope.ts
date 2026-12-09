import { b64, coreCall, unb64 } from "../core";
import type { EncryptedPayload } from "./aes";
import { keyScopeLabel, type KeyScope } from "./field";
import { randomBytes } from "./utils";

export function generateDek(): Uint8Array {
  return randomBytes(32);
}

export function generatePek(): Uint8Array {
  return randomBytes(32);
}

/**
 * Wraps a symmetric key (DEK, PEK or private key) with a wrapping key (MEK or recovery key) using
 * AES-256-GCM.
 */
export function wrapKey(targetKey: Uint8Array, wrappingKey: Uint8Array): EncryptedPayload {
  return coreCall("wrapKey", { target: b64(targetKey), wrappingKey: b64(wrappingKey) });
}

export function unwrapKey(wrapped: EncryptedPayload, wrappingKey: Uint8Array): Uint8Array {
  return unb64(
    coreCall("unwrapKey", {
      wrapped: { iv: wrapped.iv, ct: wrapped.ct },
      wrappingKey: b64(wrappingKey),
    }),
  );
}

export interface WrappedProjectKey {
  v: 2;
  iv: string;
  ct: string;
}

/**
 * Wrap `pek` under the DEK with `projectId` as associated data, so the server cannot hand one
 * project's copy back as another's.
 */
export function wrapProjectKey(
  pek: Uint8Array,
  dek: Uint8Array,
  projectId: string,
): WrappedProjectKey {
  return coreCall("wrapProjectKey", { pek: b64(pek), dek: b64(dek), projectId });
}

/**
 * Open a copy stored by {@link wrapProjectKey} for `projectId`, or an older unbound one
 * (`wrapKey(pek, dek)`, no `v`).
 */
export function unwrapProjectKey(
  wrapped: EncryptedPayload & { v?: unknown },
  dek: Uint8Array,
  projectId: string,
): Uint8Array {
  return unb64(
    coreCall("unwrapProjectKey", {
      wrapped: { v: wrapped.v, iv: wrapped.iv, ct: wrapped.ct },
      dek: b64(dek),
      projectId,
    }),
  );
}

/**
 * An attachment's file key wrapped for that attachment under a key of its scope (`wrapped_key`).
 * `kid` names the wrapping key (`dek` or a project key fingerprint), so no key search is needed.
 */
export interface WrappedAttachmentKey {
  v: 2;
  kid: string;
  iv: string;
  ct: string;
}

export type AttachmentKeyPayload = WrappedAttachmentKey | EncryptedPayload;

/**
 * The associated data of a wrapped attachment key: attachment id, scope and wrapping key id. A
 * copied `wrapped_key` does not open on another attachment.
 */
export function wrapAttachmentKey(
  aek: Uint8Array,
  key: Uint8Array,
  kid: string,
  scope: KeyScope,
  attachmentId: string,
): WrappedAttachmentKey {
  return coreCall("wrapAttachmentKey", {
    aek: b64(aek),
    key: b64(key),
    kid,
    scope: keyScopeLabel(scope),
    attachmentId,
  });
}

/**
 * Open a key from {@link wrapAttachmentKey}; throws unless it belongs to `attachmentId` and was
 * wrapped by `key` of `scope`.
 */
export function unwrapAttachmentKey(
  wrapped: WrappedAttachmentKey,
  key: Uint8Array,
  scope: KeyScope,
  attachmentId: string,
): Uint8Array {
  return unb64(
    coreCall("unwrapAttachmentKey", {
      wrapped,
      key: b64(key),
      scope: keyScopeLabel(scope),
      attachmentId,
    }),
  );
}

/**
 * Whether `v` is a bound wrapped attachment key. Older clients wrote unbound `{ iv, ct }`: still
 * read, never written.
 */
export function isWrappedAttachmentKey(v: unknown): v is WrappedAttachmentKey {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  return (
    o.v === 2 && typeof o.kid === "string" && typeof o.iv === "string" && typeof o.ct === "string"
  );
}

/**
 * Whether a field value is still in encrypted wire form (`{ __enc: 3, kid, iv, ct }`, or the older
 * `__enc: 2` and `__enc: 1`). A field no key here opens is stored as this object, so its presence
 * means "unreadable here", not "empty".
 */
export function isEncryptedEnvelope(
  v: unknown,
): v is
  { __enc: 1; iv: string; ct: string } | { __enc: 2 | 3; kid: string; iv: string; ct: string } {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  if (typeof o.iv !== "string" || typeof o.ct !== "string") return false;
  return o.__enc === 1 || ((o.__enc === 2 || o.__enc === 3) && typeof o.kid === "string");
}
