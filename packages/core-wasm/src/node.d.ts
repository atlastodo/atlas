import type { CoreWasmBackend } from "./index.js";

/** The module read from this package's files and instantiated, synchronously (once). */
export function coreWasmNode(): CoreWasmBackend;
