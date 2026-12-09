/**
 * Every client-core test runs against the client core as WebAssembly
 * (`packages/core-wasm`, built by `bun run build` there).
 */
import { coreWasmNode } from "@atlastodo/core-wasm/node";
import { setCoreBackend } from "./core";

setCoreBackend(coreWasmNode());
