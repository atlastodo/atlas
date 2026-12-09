/**
 * The client core: the end-to-end encryption and key handling run by `crates/atlas-bridge` (over
 * `atlas-client`), which every Atlas client shares. Each host loads it once and hands it over with
 * {@link setCoreBackend} before the first crypto call:
 *
 * - browsers, Electron, Bun and Node: `@atlastodo/core-wasm` (`await loadCoreWasm(url)`, or
 *   `coreWasmNode()` where files can be read synchronously);
 * - React Native: the app's native module, which links the same crate (JNI on Android).
 *
 * A call is a method name and a JSON object of arguments, answered with `{"ok": …}` or
 * `{"err": {code, message}}`. Bytes travel as standard base64, keys and signatures as hex.
 */
import { base64ToBytes, bytesToBase64 } from "./crypto/utils";

export interface CoreBackend {
  /** Runs `method` with `args` (JSON) and answers in JSON. */
  call(method: string, args: string): string;
  /** The same off the JS thread, where the host has one (the password KDFs, large blobs). */
  callAsync?(method: string, args: string): Promise<string>;
}

/** A call the core refused: `code` is stable (`crypto`, `bad_args`, `unknown_method`, …). */
export class CoreError extends Error {
  constructor(
    readonly code: string,
    message: string,
  ) {
    super(message);
    this.name = "CoreError";
  }
}

let backend: CoreBackend | null = null;

export function setCoreBackend(next: CoreBackend | null): void {
  backend = next;
}

export function hasCoreBackend(): boolean {
  return backend !== null;
}

function need(): CoreBackend {
  if (!backend) {
    throw new Error(
      "the Atlas client core is not loaded: call setCoreBackend() first (@atlastodo/core-wasm, or the app's native module)",
    );
  }
  return backend;
}

function answer<T>(json: string): T {
  const out = JSON.parse(json) as { ok?: T; err?: { code?: string; message?: string } };
  if (out.err) throw new CoreError(out.err.code ?? "error", out.err.message ?? "");
  return out.ok as T;
}

/** Runs `method` in the core. Throws {@link CoreError} when it refuses. */
export function coreCall<T = unknown>(method: string, args: Record<string, unknown> = {}): T {
  return answer<T>(need().call(method, JSON.stringify(args)));
}

/** {@link coreCall} off the JS thread where the backend can. */
export async function coreCallAsync<T = unknown>(
  method: string,
  args: Record<string, unknown> = {},
): Promise<T> {
  const b = need();
  const json = JSON.stringify(args);
  return answer<T>(b.callAsync ? await b.callAsync(method, json) : b.call(method, json));
}

/** Bytes as the core takes them. */
export const b64 = bytesToBase64;

/** The core's base64 as bytes. */
export function unb64(v: unknown): Uint8Array {
  return base64ToBytes(v as string);
}
