#!/usr/bin/env bash
#
# Packs the publishable core packages into npm tarballs: atlastodo-core-wasm-X.Y.Z.tgz,
# atlastodo-core-native-X.Y.Z.tgz, atlastodo-client-core-X.Y.Z.tgz and atlastodo-sdk-X.Y.Z.tgz in
# OUT_DIR (default: dist-packages/). core-wasm's build compiles crates/atlas-bridge to WebAssembly
# (the wasm32 target, wasm-bindgen and wasm-opt), core-native's for the Android ABIs (the NDK,
# cargo-ndk and the Android targets), as in the devenv shell.
# The release attaches them to the GitHub Release (and publishes them to npm when NPM_TOKEN is set);
# locally it is the `packages:pack` devenv script.
#
# `bun pm pack`, never `npm pack`: Bun rewrites the `workspace:*` dependencies between the packages
# to the exact (lockstep) version, which npm would leave in place and so ship an uninstallable
# package. Each package is built first (`bun run build`, scripts/build-core-package.mjs), in
# dependency order, since a package's declarations are built against its siblings' built ones.
#
# Usage: scripts/pack-core-packages.sh [OUT_DIR]     (run `bun install` first)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist-packages}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

VERSION="$(node -p 'require(process.argv[1]).version' "$ROOT/package.json")"
for pkg in core-wasm core-native client-core sdk; do
  dir="$ROOT/packages/$pkg"
  [[ "$(node -p 'require(process.argv[1]).version' "$dir/package.json")" == "$VERSION" ]] || {
    echo "error: packages/$pkg is not at $VERSION; run version:bump" >&2
    exit 1
  }
  (cd "$dir" && bun run build && bun pm pack --destination "$OUT" --quiet >/dev/null)
  tgz="$OUT/atlastodo-$pkg-$VERSION.tgz"
  [[ -f "$tgz" ]] || { echo "error: bun pm pack wrote no $tgz" >&2; exit 1; }
  # The packed manifest must not leak the workspace protocol, and must carry what it exports.
  manifest="$(tar -xzOf "$tgz" package/package.json)"
  if grep -q '"workspace:' <<<"$manifest"; then
    echo "error: $tgz still has workspace: dependencies" >&2
    exit 1
  fi
  listing="$(tar -tzf "$tgz")"
  if [[ "$pkg" == core-wasm ]]; then
    want=(package/src/index.js package/src/node.js package/pkg/atlas_bridge.js package/pkg/atlas_bridge_bg.wasm package/LICENSE)
  elif [[ "$pkg" == core-native ]]; then
    want=(package/LICENSE)
    for abi in arm64-v8a armeabi-v7a x86_64; do want+=("package/android/jniLibs/$abi/libatlas_bridge.so"); done
    want+=(package/linux/x64/libatlas_bridge.so)
  else
    want=(package/dist/index.js package/dist/index.d.ts package/LICENSE)
  fi
  for f in "${want[@]}"; do
    grep -qx "$f" <<<"$listing" || { echo "error: $tgz lacks $f" >&2; exit 1; }
  done
  echo "$tgz"
done
