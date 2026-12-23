#!/bin/bash
# Builds upstream rnote-cli (reference commit and v0.14.2) against the static macOS prefix.
# Never touches src/rnote: clones it into build/upstream-ref/<name>.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/env.sh" aarch64-apple-darwin

OUT="$MNOTE_ROOT/build/upstream-ref"

# No LTO: this is a comparison tool, build time matters more than speed.
export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_PROFILE_RELEASE_DEBUG=false

build() { # name ref
  local dir="$OUT/$1"
  if [ ! -d "$dir/.git" ]; then
    git clone -q --no-checkout "$MNOTE_ROOT/src/rnote" "$dir"
  fi
  if ! git -C "$dir" rev-parse -q --verify "$2^{commit}" >/dev/null; then
    git -C "$dir" fetch https://github.com/flxzt/rnote "refs/tags/$2:refs/tags/$2"
  fi
  git -C "$dir" checkout -q --detach "$2"
  (cd "$dir" && cargo build --release --locked -p rnote-cli)
  cp "$dir/target/release/rnote-cli" "$dir/rnote-cli"
  "$dir/rnote-cli" --version
}

mkdir -p "$OUT"
build main 0eb3da68
build v0.14.2 v0.14.2
