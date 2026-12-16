#!/usr/bin/env bash
# Tests the Dart packages (dart/atlas_core, atlas_client, atlas_sdk) against this checkout's client core:
# builds atlas-bridge for the host and points atlas_core at it (ATLAS_BRIDGE_LIB).
# Usage: dart/test.sh [package…]   (all by default; extra `dart test` arguments after --)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cargo build -p atlas-bridge --release --manifest-path "$root/Cargo.toml"
case "$(uname -s)" in
  Darwin) lib="libatlas_bridge.dylib" ;;
  MINGW* | MSYS* | CYGWIN*) lib="atlas_bridge.dll" ;;
  *) lib="libatlas_bridge.so" ;;
esac
export ATLAS_BRIDGE_LIB="$root/target/release/$lib"
packages=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do packages+=("$1"); shift; done
[ "${1:-}" = "--" ] && shift
[ ${#packages[@]} -eq 0 ] && packages=(atlas_core atlas_client atlas_sdk)
for p in "${packages[@]}"; do
  echo ">> dart/$p"
  (cd "$root/dart/$p" && dart pub get >/dev/null && dart format --output=none --set-exit-if-changed . && dart analyze --fatal-infos && dart test "$@")
done
