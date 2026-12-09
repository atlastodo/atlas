#!/usr/bin/env bash
# Builds crates/atlas-bridge to WebAssembly into pkg/ (gitignored): atlas_bridge.js, the
# wasm-bindgen glue (`--target web`: an ES module whose default export loads the module and whose
# `initSync` takes its bytes), and atlas_bridge_bg.wasm, shrunk by wasm-opt. Needs the wasm32
# target, wasm-bindgen-cli at the crate's version and binaryen (all in the devenv shell).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root"
cargo build -p atlas-bridge --release --target wasm32-unknown-unknown
mkdir -p "$here/pkg"
wasm-bindgen --target web --out-dir "$here/pkg" target/wasm32-unknown-unknown/release/atlas_bridge.wasm
wasm-opt -Oz --enable-bulk-memory --enable-nontrapping-float-to-int \
  "$here/pkg/atlas_bridge_bg.wasm" -o "$here/pkg/atlas_bridge_bg.wasm"
# The glue's fallback location uses `import.meta.url`, which some bundlers (Metro) cannot parse:
# callers name the module themselves (src/index.js), so the fallback is dropped.
glue="$here/pkg/atlas_bridge.js"
sed -E -i "s|module_or_path = new URL\(['\"]atlas_bridge_bg\.wasm['\"], import\.meta\.url\);|throw new Error('loadCoreWasm needs the location of atlas_bridge_bg.wasm');|" "$glue"
if grep -q 'import\.meta' "$glue"; then
  echo "build.sh: the wasm-bindgen glue still reads import.meta" >&2
  exit 1
fi
cp "$root/LICENSE" "$here/LICENSE"
