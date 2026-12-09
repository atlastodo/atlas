# @atlastodo/core-wasm

The Atlas client core — `crates/atlas-bridge` over `atlas-client` — compiled to WebAssembly: the
end-to-end encryption, key handling and protocol rules `@atlastodo/client-core` calls into. The
mobile apps load the same core as a native library instead.

```ts
import { setCoreBackend } from "@atlastodo/client-core";
import { loadCoreWasm } from "@atlastodo/core-wasm";

// Before the first crypto call. Vite or a plain ES-module page:
setCoreBackend(
  await loadCoreWasm(new URL("@atlastodo/core-wasm/atlas_bridge_bg.wasm", import.meta.url)),
);
```

With Metro, pass the asset's URL (add `wasm` to `resolver.assetExts`). In Node, Bun or Electron's
main process, `coreWasmNode()` from `@atlastodo/core-wasm/node` loads it
synchronously.

`bun run build` (in the devenv shell, or `devenv shell core:wasm`) builds `pkg/`.
