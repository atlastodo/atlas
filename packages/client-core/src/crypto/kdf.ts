/**
 * Password to 32-byte master key, which HKDF expands into the auth hash and the MEK. Each account
 * names its version and parameters (`GET /auth/salt`).
 *
 * - 1: PBKDF2-HMAC-SHA256, 600 000 iterations, over the password as typed. Upgraded at sign-in.
 * - 2: Argon2id (RFC 9106, 0x13) over the NFC-normalized password, so differently composed
 *   accents derive the same key. Version 1 cannot normalize without locking such passwords out.
 */
import { b64, CoreError, coreCall, coreCallAsync, unb64 } from "../core";

export const DEFAULT_PBKDF2_ITERATIONS = 600_000;

export interface Pbkdf2Kdf {
  version: 1;
  iterations: number;
}

export interface Argon2idKdf {
  version: 2;
  memoryKib: number;
  iterations: number;
  parallelism: number;
}

export type PasswordKdf = Pbkdf2Kdf | Argon2idKdf;

export const LEGACY_KDF: Pbkdf2Kdf = Object.freeze({
  version: 1,
  iterations: DEFAULT_PBKDF2_ITERATIONS,
});

/**
 * Argon2id, 64 MiB, 3 passes, 1 lane (clients run lanes serially, so extra lanes only help an
 * attacker); about 1-2 s on a mid-range phone. Must change together with `Kdf::CURRENT` in
 * `atlas-server/src/auth/kdf.rs`.
 */
export const CURRENT_KDF: Argon2idKdf = Object.freeze({
  version: 2,
  memoryKib: 65_536,
  iterations: 3,
  parallelism: 1,
});

export class UnsupportedKdfError extends Error {
  constructor(detail: string) {
    super(`unsupported password KDF: ${detail}`);
    this.name = "UnsupportedKdfError";
  }
}

export interface KdfWire {
  kdf_version: number;
  kdf_params: Record<string, number>;
}

/** `null` for a server predating per-account KDFs. Throws {@link UnsupportedKdfError} on unknown or out-of-bounds values. */
export function kdfFromWire(version: unknown, params: unknown): PasswordKdf | null {
  let wire: KdfWire | null;
  try {
    wire = coreCall<KdfWire | null>("kdfFromWire", { kdf_version: version, kdf_params: params });
  } catch (e) {
    if (e instanceof CoreError) {
      throw new UnsupportedKdfError(e.message.replace(/^unsupported password KDF: /, ""));
    }
    throw e;
  }
  return wire && kdfOfWire(wire);
}

function kdfOfWire(w: KdfWire): PasswordKdf {
  const p = w.kdf_params;
  if (w.kdf_version === 1) {
    return p.iterations === LEGACY_KDF.iterations
      ? LEGACY_KDF
      : { version: 1, iterations: p.iterations! };
  }
  return {
    version: 2,
    memoryKib: p.memory_kib!,
    iterations: p.iterations!,
    parallelism: p.parallelism!,
  };
}

export function kdfToWire(kdf: PasswordKdf): KdfWire {
  return kdf.version === 1
    ? { kdf_version: 1, kdf_params: { iterations: kdf.iterations } }
    : {
        kdf_version: 2,
        kdf_params: {
          iterations: kdf.iterations,
          memory_kib: kdf.memoryKib,
          parallelism: kdf.parallelism,
        },
      };
}

export function sameKdf(a: PasswordKdf, b: PasswordKdf): boolean {
  const x = kdfToWire(a);
  const y = kdfToWire(b);
  return (
    x.kdf_version === y.kdf_version && JSON.stringify(x.kdf_params) === JSON.stringify(y.kdf_params)
  );
}

/** A server naming none predates per-account KDFs, so only a version-1 credential keeps the account usable. */
export function kdfForNewCredential(saltLookup: { kdf_version?: number | null }): PasswordKdf {
  return saltLookup.kdf_version === undefined || saltLookup.kdf_version === null
    ? LEGACY_KDF
    : CURRENT_KDF;
}

export interface DerivedKeys {
  authHash: string;
  mek: Uint8Array;
}

export function generateSalt(): string {
  return coreCall("generateSalt");
}

/**
 * The master key of a password (PBKDF2 for version 1, Argon2id over the NFC form for version 2),
 * then the auth hash and MEK: run by the client core, off the JS thread where the host can.
 */
export async function deriveAuthAndMekAsync(
  password: string,
  saltHex: string,
  kdf: PasswordKdf,
): Promise<DerivedKeys> {
  const k = await coreCallAsync<{ authHash: string; mek: string }>("deriveAuthAndMek", {
    password,
    salt: saltHex,
    kdf: kdfToWire(kdf),
  });
  return { authHash: k.authHash, mek: unb64(k.mek) };
}

/** {@link deriveAuthAndMekAsync} for version 1, on the calling thread. */
export function deriveAuthAndMek(
  password: string,
  saltHex: string,
  iterations: number = DEFAULT_PBKDF2_ITERATIONS,
): DerivedKeys {
  const k = coreCall<{ authHash: string; mek: string }>("deriveAuthAndMek", {
    password,
    salt: saltHex,
    kdf: { kdf_version: 1, kdf_params: { iterations } },
  });
  return { authHash: k.authHash, mek: unb64(k.mek) };
}

export type Argon2idParams = Omit<Argon2idKdf, "version">;

/** Argon2id (type 2, 0x13, no secret or associated data), run by the client core. */
export async function argon2id(
  password: Uint8Array,
  salt: Uint8Array,
  params: Argon2idParams,
  keyLength: number,
): Promise<Uint8Array> {
  return unb64(
    await coreCallAsync("argon2id", {
      password: b64(password),
      salt: b64(salt),
      memoryKib: params.memoryKib,
      iterations: params.iterations,
      parallelism: params.parallelism,
      length: keyLength,
    }),
  );
}
