// Node, Bun and Electron's main process: the module read from this package's files, synchronously.
import { readFileSync } from "node:fs";
import { coreWasmSync } from "./index.js";

let backend = null;

export function coreWasmNode() {
  backend ??= coreWasmSync(readFileSync(new URL("../pkg/atlas_bridge_bg.wasm", import.meta.url)));
  return backend;
}
