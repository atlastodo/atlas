#!/usr/bin/env bash
# Builds the client core (crates/atlas-bridge) for the apps and packs each build as a release
# asset in OUT_DIR (default dist-core/):
#   atlas-core-X.Y.Z-android.tar.gz       jniLibs/<abi>/libatlas_bridge.so: arm64-v8a, armeabi-v7a
#                                          and x86_64, API 24 and up
#   atlas-core-X.Y.Z-linux-x86_64.tar.gz  libatlas_bridge.so, the host build (on an x86_64 Linux host)
#   atlas-core-X.Y.Z-web.tar.gz           atlas_bridge.js (wasm-bindgen `--target web` glue) and
#                                          atlas_bridge_bg.wasm (shrunk by wasm-opt)
# Each also holds the LICENSE. The library exports the C ABI (atlas_bridge_call /
# atlas_bridge_free) that dart/atlas_core opens through dart:ffi, and the web build the `call` it
# reaches through JS interop. The archives are reproducible for a given build (sorted entries,
# fixed owner and mtime, no gzip timestamp).
#
# Needs the wasm32 target, wasm-bindgen-cli at the crate's version, binaryen, and for Android the
# NDK (ANDROID_NDK_HOME), cargo-ndk and the Android Rust targets: the devenv shell (Android with
# `{ android.enable = true; }` in devenv.local.nix), or CI's.
# Usage: scripts/build-core-binaries.sh [OUT_DIR] [android] [linux] [web]   (all by default)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/dist-core}"
shift || true
targets=("$@")
[ ${#targets[@]} -eq 0 ] && targets=(android linux web)
mkdir -p "$out"
out="$(cd "$out" && pwd)"
version="$(sed -nE 's/^version = "(.*)"$/\1/p' "$root/Cargo.toml" | head -1)"
epoch="${SOURCE_DATE_EPOCH:-$(git -C "$root" log -1 --format=%ct 2>/dev/null || echo 0)}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cd "$root"

pack() { # pack NAME DIR
  cp "$root/LICENSE" "$2/LICENSE"
  tar -C "$2" --sort=name --mtime="@$epoch" --owner=0 --group=0 --numeric-owner --format=gnu -cf - . |
    gzip -9n >"$out/$1"
  echo "$out/$1"
}

for t in "${targets[@]}"; do
  case "$t" in
    android)
      : "${ANDROID_NDK_HOME:=${ANDROID_NDK_ROOT:-${ANDROID_NDK_LATEST_HOME:-}}}"
      [[ -n "$ANDROID_NDK_HOME" ]] || { echo "build-core-binaries: no Android NDK (ANDROID_NDK_HOME)" >&2; exit 1; }
      export ANDROID_NDK_HOME
      dir="$stage/android"
      cargo ndk -t arm64-v8a -t armeabi-v7a -t x86_64 -P 24 -o "$dir/jniLibs" build -p atlas-bridge --release --locked
      for abi in arm64-v8a armeabi-v7a x86_64; do
        [[ -f "$dir/jniLibs/$abi/libatlas_bridge.so" ]] || { echo "build-core-binaries: no $abi build" >&2; exit 1; }
      done
      pack "atlas-core-$version-android.tar.gz" "$dir"
      ;;
    linux)
      [[ "$(uname -s)-$(uname -m)" == Linux-x86_64 ]] || { echo "build-core-binaries: linux needs an x86_64 Linux host" >&2; exit 1; }
      dir="$stage/linux"
      mkdir -p "$dir"
      cargo build -p atlas-bridge --release --locked
      cp target/release/libatlas_bridge.so "$dir/"
      pack "atlas-core-$version-linux-x86_64.tar.gz" "$dir"
      ;;
    web)
      dir="$stage/web"
      mkdir -p "$dir"
      cargo build -p atlas-bridge --release --locked --target wasm32-unknown-unknown
      wasm-bindgen --target web --no-typescript --out-dir "$dir" target/wasm32-unknown-unknown/release/atlas_bridge.wasm
      wasm-opt -Oz --enable-bulk-memory --enable-nontrapping-float-to-int \
        "$dir/atlas_bridge_bg.wasm" -o "$dir/atlas_bridge_bg.wasm"
      pack "atlas-core-$version-web.tar.gz" "$dir"
      ;;
    *) echo "unknown target $t (android, linux, web)" >&2; exit 2 ;;
  esac
done
