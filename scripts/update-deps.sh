#!/usr/bin/env bash
# Refreshes every dependency Dependabot can't reach, so nothing sits on an old version: flake.lock
# and devenv.lock (nixpkgs, shared by the two), the Dart packages of anything that commits a
# pubspec.lock, and Cargo.lock. Run by `.github/workflows/deps-refresh.yml` weekly, or locally as
# `deps:update`. The apps pin core themselves (their own `deps:update`).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

step() { printf '\n==> %s\n' "$*"; }
have() { type -P "$1" >/dev/null; }
devenv() { if have devenv; then command devenv "$@"; else nix run nixpkgs#devenv -- "$@"; fi; }

# flake.lock first: devenv.yaml follows the flake's nixpkgs, so `devenv update` copies the new pin.
if [[ -f flake.lock ]]; then
  step "flake.lock"
  nix flake update
fi

if [[ -f devenv.lock ]]; then
  step "devenv.lock"
  devenv update
fi

# Each Dart app's pub dependencies (an app commits pubspec.lock; the libraries in dart/ don't).
while read -r lock; do
  dir="$(dirname "$lock")"
  step "Dart packages in $dir"
  if grep -qE '^\s+sdk: flutter' "$dir/pubspec.yaml"; then
    (cd "$dir" && flutter pub upgrade)
  else
    (cd "$dir" && dart pub upgrade)
  fi
done < <(git ls-files '*pubspec.lock')

if [[ -f Cargo.lock ]]; then
  step "Cargo.lock"
  cargo update
fi

step "Changed"
git status --short
