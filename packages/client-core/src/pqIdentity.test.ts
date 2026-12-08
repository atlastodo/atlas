import { describe, expect, it, vi } from "bun:test";
import { ApiError } from "./api";
import { derivePqIdentity, Keyring, randomBytes } from "./crypto";
import { deliveryPqSigningKey, ensurePqIdentity, memberSealKey } from "./pqIdentity";
import { LocalStore } from "./store";
import { forgetIdentity, observePqIdentity, readKeyTrust } from "./trust";

const USER = "0190a6f0-0000-7000-8000-0000000000e2";

function store() {
  let n = 0;
  return new LocalStore("0190a6f0-0000-7000-8000-0000000000d1", {
    newId: () => `0190a6f0-0000-7000-8000-${(++n).toString(16).padStart(12, "0")}`,
  });
}

const keysOf = (appKey = randomBytes(32)) => {
  const id = derivePqIdentity(appKey);
  return { kemPublicKey: id.kemPublicKey, pqSigningKey: id.signingPublicKey };
};

describe("post-quantum identity pins", () => {
  it("pins on first sight, then keeps to the pin", () => {
    const s = store();
    const keys = keysOf();
    expect(observePqIdentity(s, readKeyTrust(s), USER, keys).status).toBe("trusted");
    expect(readKeyTrust(s).pqIdentities.get(USER)).toHaveLength(64);
    expect(observePqIdentity(s, readKeyTrust(s), USER, keys)).toMatchObject({
      status: "trusted",
      kemPublicKey: keys.kemPublicKey,
    });
    // Swapped or stripped: changed, and the pin stands.
    expect(observePqIdentity(s, readKeyTrust(s), USER, keysOf()).status).toBe("changed");
    expect(observePqIdentity(s, readKeyTrust(s), USER, {}).status).toBe("changed");
    expect(observePqIdentity(s, readKeyTrust(s), USER, keys).status).toBe("trusted");
  });

  it("is none for an account that never published keys, and forgetting re-pins", () => {
    const s = store();
    expect(observePqIdentity(s, readKeyTrust(s), USER, {}).status).toBe("none");
    observePqIdentity(s, readKeyTrust(s), USER, keysOf());
    forgetIdentity(s, USER);
    expect(readKeyTrust(s).pqIdentities.has(USER)).toBe(false);
    expect(observePqIdentity(s, readKeyTrust(s), USER, keysOf()).status).toBe("trusted");
  });

  it("seals to the pinned X-Wing key, classically to a classical account, never once stripped", () => {
    const s = store();
    expect(memberSealKey(s, readKeyTrust(s), USER, {})).toEqual({ kemPublicKey: null });
    const keys = keysOf();
    const published = {
      kem_public_key: keys.kemPublicKey,
      pq_signing_public_key: keys.pqSigningKey,
    };
    expect(memberSealKey(s, readKeyTrust(s), USER, published)).toEqual({
      kemPublicKey: keys.kemPublicKey,
    });
    expect(memberSealKey(s, readKeyTrust(s), USER, {})).toBe("changed");
  });
});

describe("ensurePqIdentity", () => {
  const api = (stored: {
    kem_public_key: string | null;
    pq_signing_public_key: string | null;
  }) => ({
    getPqIdentity: vi.fn(async () => stored),
    putPqIdentity: vi.fn(async (kem: string, sig: string) => {
      stored.kem_public_key = kem;
      stored.pq_signing_public_key = sig;
    }),
  });

  it("publishes the keys the DEK derives, then signs hybrid", async () => {
    const keyring = new Keyring({ dek: randomBytes(32) });
    const a = api({ kem_public_key: null, pq_signing_public_key: null });
    expect(deliveryPqSigningKey(keyring)).toBeNull();
    expect(await ensurePqIdentity(a, keyring)).toBe("created");
    expect(a.putPqIdentity).toHaveBeenCalledWith(
      keyring.getPqIdentity().kemPublicKey,
      keyring.getPqIdentity().signingPublicKey,
      undefined,
    );
    expect(deliveryPqSigningKey(keyring)).toBe(keyring.getPqIdentity().signingSecretKey);
    // Another device derives the same keys and finds them published.
    const other = new Keyring({ dek: keyring.getDek() });
    expect(await ensurePqIdentity(a, other)).toBe("published");
  });

  it("refuses to sign with keys the server swapped", async () => {
    const keyring = new Keyring({ dek: randomBytes(32) });
    const other = derivePqIdentity(randomBytes(32));
    const a = api({
      kem_public_key: other.kemPublicKey,
      pq_signing_public_key: other.signingPublicKey,
    });
    expect(await ensurePqIdentity(a, keyring)).toBe("mismatch");
    expect(deliveryPqSigningKey(keyring)).toBeNull();
  });

  it("waits for a credential when the server wants one", async () => {
    const keyring = new Keyring({ dek: randomBytes(32) });
    const a = {
      getPqIdentity: vi.fn(async () => ({ kem_public_key: null, pq_signing_public_key: null })),
      putPqIdentity: vi.fn(async () => {
        throw new ApiError(400, "needs proof", { code: "bad_request" });
      }),
    };
    expect(await ensurePqIdentity(a, keyring)).toBe("unpublished");
    expect(deliveryPqSigningKey(keyring)).toBeNull();
  });
});
