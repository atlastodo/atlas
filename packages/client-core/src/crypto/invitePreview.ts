/**
 * What an invitee sees of a project before accepting (name, icon, colour, kind), sealed under the
 * project key and bound to the project and key id. Run by the client core.
 */
import { b64, coreCall } from "../core";

export interface InvitePreview {
  name?: unknown;
  icon?: unknown;
  color?: unknown;
  kind?: unknown;
}

export interface SealedInvitePreview {
  v: 1;
  kid: string;
  iv: string;
  ct: string;
}

export function sealInvitePreview(
  pek: Uint8Array,
  kid: string,
  projectId: string,
  preview: InvitePreview,
): SealedInvitePreview {
  const { name, icon, color, kind } = preview;
  return coreCall("sealInvitePreview", {
    pek: b64(pek),
    kid,
    projectId,
    preview: { name, icon, color, kind },
  });
}

export function openInvitePreview(
  pek: Uint8Array,
  projectId: string,
  sealed: SealedInvitePreview,
): InvitePreview {
  const { name, icon, color, kind } = coreCall<InvitePreview>("openInvitePreview", {
    pek: b64(pek),
    projectId,
    sealed: { v: sealed.v, kid: sealed.kid, iv: sealed.iv, ct: sealed.ct },
  });
  return { name, icon, color, kind };
}

export function isSealedInvitePreview(v: unknown): v is SealedInvitePreview {
  if (typeof v !== "object" || v === null) return false;
  const o = v as Record<string, unknown>;
  return (
    o.v === 1 && typeof o.kid === "string" && typeof o.iv === "string" && typeof o.ct === "string"
  );
}
