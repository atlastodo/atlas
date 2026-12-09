// The client core as WebAssembly. `loadCoreWasm(source)` instantiates the module from where the
// host serves it (a URL, a fetch Response, bytes or a compiled module): with Vite or a plain
// ES-module page, `new URL("@atlastodo/core-wasm/atlas_bridge_bg.wasm", import.meta.url)`; with
// Metro, the asset's URL. `coreWasmSync(bytes)` instantiates it from bytes already in hand. Either
// answers the backend client-core's `setCoreBackend` takes. Nothing here reads `import.meta`, so
// every bundler can take this file.
import init, { call, initSync } from "../pkg/atlas_bridge.js";

let ready = null;

const backend = Object.freeze({ call: (method, args) => call(method, args) });

export async function loadCoreWasm(source) {
  if (source === undefined || source === null) {
    throw new Error("loadCoreWasm needs the location (or bytes) of atlas_bridge_bg.wasm");
  }
  ready ??= init({ module_or_path: source }).then(() => backend);
  return ready;
}

export function coreWasmSync(bytes) {
  initSync({ module: bytes });
  ready = Promise.resolve(backend);
  return backend;
}
