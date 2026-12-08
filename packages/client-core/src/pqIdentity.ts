/**
 * Publishing the account's post-quantum keys and choosing how a delivery is sealed and signed
 * (docs/decisions/0007). The keys come from the DEK, so every device derives the same ones; the
 * server keeps only the public halves, set once (409 `pq_identity_already_set`).
 */
import { apiErrorCode, type ApiClient, type SigningKeyProof } from "./api";
import type { Keyring } from "./crypto";
import { observePqIdentity, type KeyTrust, type TrustWriter } from "./trust";

export type PqIdentityTransport = Pick<ApiClient, "getPqIdentity" | "putPqIdentity">;

export type EnsuredPqIdentity = "published" | "created" | "mismatch" | "unpublished";

/**
 * Make sure the server publishes this account's post-quantum keys, and mark them usable for
 * signing. `published` (from the auth response) saves a round trip. `mismatch`: the server holds
 * other keys than the DEK derives (it is lying, or a bug), so nothing is signed with them.
 * `unpublished`: the upload needs `proof` (or a fresh sign-in) and did not get one.
 */
export async function ensurePqIdentity(
  api: PqIdentityTransport,
  keyring: Keyring,
  published?: { kem_public_key?: string | null; pq_signing_public_key?: string | null },
  proof?: SigningKeyProof,
): Promise<EnsuredPqIdentity> {
  const mine = keyring.getPqIdentity();
  const matches = (p: { kem_public_key?: string | null; pq_signing_public_key?: string | null }) =>
    p.kem_public_key?.toLowerCase() === mine.kemPublicKey &&
    p.pq_signing_public_key?.toLowerCase() === mine.signingPublicKey;
  const settle = (p: { kem_public_key?: string | null; pq_signing_public_key?: string | null }) => {
    if (!p.kem_public_key && !p.pq_signing_public_key) return null;
    if (!matches(p)) return "mismatch" as const;
    keyring.setPqPublished(true);
    return "published" as const;
  };
  if (published) {
    const known = settle(published);
    if (known) return known;
  }
  const current = await api.getPqIdentity();
  const stored = settle(current);
  if (stored) return stored;
  try {
    await api.putPqIdentity(mine.kemPublicKey, mine.signingPublicKey, proof);
  } catch (err) {
    const code = apiErrorCode(err);
    if (code === "pq_identity_already_set") return settle(await api.getPqIdentity()) ?? "mismatch";
    if (code === "reauth_required" || code === "bad_request") return "unpublished";
    throw err;
  }
  keyring.setPqPublished(true);
  return "created";
}

/** The sender's ML-DSA-65 key for a hybrid signature, once its public half is published. */
export function deliveryPqSigningKey(keyring: Keyring): Uint8Array | null {
  return keyring.isPqPublished() ? keyring.getPqIdentity().signingSecretKey : null;
}

/**
 * How to seal to `userId`: their pinned X-Wing key, `null` (classical) for an account that never
 * published one, or `changed` when the published keys differ from the pin or vanished: then
 * nothing is delivered, as a classical seal is what a key-stripping server would want.
 */
export function memberSealKey(
  store: TrustWriter | null,
  trust: KeyTrust,
  userId: string,
  published: { kem_public_key?: string | null; pq_signing_public_key?: string | null },
): { kemPublicKey: string | null } | "changed" {
  const pq = observePqIdentity(store, trust, userId, {
    kemPublicKey: published.kem_public_key,
    pqSigningKey: published.pq_signing_public_key,
  });
  if (pq.status === "changed") return "changed";
  return { kemPublicKey: pq.kemPublicKey };
}
