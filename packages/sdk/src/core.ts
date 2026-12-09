/**
 * The SDK runs in Node and Bun, where the client core's WebAssembly can be read from
 * `@atlastodo/core-wasm` synchronously: it is loaded on import, unless the host already set a
 * backend (`setCoreBackend`).
 */
import { hasCoreBackend, setCoreBackend } from "@atlastodo/client-core";
import { coreWasmNode } from "@atlastodo/core-wasm/node";

export function ensureCore(): void {
  if (!hasCoreBackend()) setCoreBackend(coreWasmNode());
}

ensureCore();
