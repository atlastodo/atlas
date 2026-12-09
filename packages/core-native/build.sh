#!/usr/bin/env bash
# Builds crates/atlas-bridge as native libraries (gitignored):
#   android/jniLibs/<abi>/libatlas_bridge.so   arm64-v8a, armeabi-v7a and x86_64, API 24 and up
#   linux/x64/libatlas_bridge.so               the host build, on an x86_64 Linux host (CI's)
# The library exports the C ABI (atlas_bridge_call / atlas_bridge_free), which the Flutter app
# opens through dart:ffi, and the JNI entry of dev.atlas.core.AtlasCore.call (the React Native one).
# Needs the Android NDK, cargo-ndk and the Android Rust targets: the devenv shell with
# `{ android.enable = true; }` in devenv.local.nix, or CI's.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
: "${ANDROID_NDK_HOME:=${ANDROID_NDK_ROOT:-${ANDROID_NDK_LATEST_HOME:-}}}"
[[ -n "$ANDROID_NDK_HOME" ]] || { echo "core-native: no Android NDK (ANDROID_NDK_HOME)" >&2; exit 1; }
export ANDROID_NDK_HOME
rm -rf "$here/android/jniLibs"
cd "$root"
cargo ndk -t arm64-v8a -t armeabi-v7a -t x86_64 -P 24 \
  -o "$here/android/jniLibs" build -p atlas-bridge --release
for abi in arm64-v8a armeabi-v7a x86_64; do
  [[ -f "$here/android/jniLibs/$abi/libatlas_bridge.so" ]] || { echo "core-native: no $abi build" >&2; exit 1; }
done
if [[ "$(uname -s)-$(uname -m)" == Linux-x86_64 ]]; then
  rm -rf "$here/linux"
  cargo build -p atlas-bridge --release
  mkdir -p "$here/linux/x64"
  cp "$root/target/release/libatlas_bridge.so" "$here/linux/x64/"
else
  echo "core-native: not an x86_64 Linux host, no linux/x64 build" >&2
fi
cp "$root/LICENSE" "$here/LICENSE"
