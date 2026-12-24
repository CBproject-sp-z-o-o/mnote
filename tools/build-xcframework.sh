#!/bin/bash
# Builds libmnote_ffi.a for macOS, iOS and the iOS simulator (arm64), the Swift bindings, the C
# header and build/MnoteFFI.xcframework, which apple/Packages/MnoteEngine links.
#
# usage: tools/build-xcframework.sh [rust-triple...]   (default: all three)
# Env: MNOTE_DEPS_DIR (see third_party/apple-deps), JOBS (default 4)
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export MNOTE_DEPS_DIR=${MNOTE_DEPS_DIR:-$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/build/apple-deps}
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$root/target}
# Line tables are enough to symbolicate crashes, full debug info is several GB per target. They stay
# in the libraries: the app's dSYM is made from them when it is linked.
export CARGO_PROFILE_RELEASE_DEBUG=line-tables-only
export CARGO_PROFILE_DEV_DEBUG=0
jobs=${JOBS:-4}
triples=("$@")
[ ${#triples[@]} -gt 0 ] || triples=(aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim)

command -v cbindgen >/dev/null || { echo "cbindgen is missing: cargo install cbindgen" >&2; exit 1; }

for triple in "${triples[@]}"; do
    echo "== $triple"
    (
        . third_party/apple-deps/env.sh "$triple"
        cargo build --release -j "$jobs" -p mnote-ffi --lib --target "$triple"
    )
done

out=$root/build
gen=$out/ffi-gen
rm -rf "$gen" "$out/MnoteFFI.xcframework"
mkdir -p "$gen/include"

# C header of the hot path, checked in
cbindgen --config crates/mnote-ffi/cbindgen.toml --output crates/mnote-ffi/include/mnote.h crates/mnote-ffi

# Swift bindings, generated from the metadata inside one of the libraries
(
    . third_party/apple-deps/env.sh aarch64-apple-darwin
    cargo run -q -j "$jobs" -p mnote-ffi --features bindgen --bin uniffi-bindgen -- generate \
        --library "$CARGO_TARGET_DIR/${triples[0]}/release/libmnote_ffi.a" \
        --language swift --no-format --out-dir "$gen/swift"
)
cp "$gen/swift/mnote_ffi.swift" apple/Packages/MnoteEngine/Sources/MnoteBindings/
# cbindgen declares `enum X` and `typedef uintN_t X`, which Swift sees as two types of one name.
# One typedef'd enum of that size instead.
perl -0pi -e 's~^enum (\w+)\n#if[^\n]*\n  : (\w+)\n#endif[^\n]*\n \{\n(.*?)^\};\n#ifndef __cplusplus\n.*?^#endif // __cplusplus\n~typedef enum $1 : $2 {\n$3} $1;\n~gms' crates/mnote-ffi/include/mnote.h
! grep -q '^typedef uint[0-9]*_t Mnote' crates/mnote-ffi/include/mnote.h || { echo "mnote.h: enum rewrite failed" >&2; exit 1; }
cp "$gen/swift/mnote_ffiFFI.h" crates/mnote-ffi/include/mnote.h "$gen/include/"
cat >"$gen/include/module.modulemap" <<'MAP'
module mnote_ffiFFI {
    header "mnote_ffiFFI.h"
    export *
}
module CMnote {
    header "mnote.h"
    export *
}
MAP

args=()
for triple in "${triples[@]}"; do
    mkdir -p "$gen/$triple"
    cp "$CARGO_TARGET_DIR/$triple/release/libmnote_ffi.a" "$gen/$triple/"
    # without line tables crash reports of the app could not be symbolicated
    xcrun dwarfdump --debug-line "$gen/$triple/libmnote_ffi.a" 2>/dev/null | grep '"session.rs"' >/dev/null ||
        { echo "$triple: no line tables for mnote-ffi" >&2; exit 1; }
    args+=(-library "$gen/$triple/libmnote_ffi.a" -headers "$gen/include")
done
xcodebuild -create-xcframework "${args[@]}" -output "$out/MnoteFFI.xcframework"
rm -rf "${gen:?}"/aarch64-*

mkdir -p apple/Packages/MnoteEngine/artifacts
ln -sfn ../../../../build/MnoteFFI.xcframework apple/Packages/MnoteEngine/artifacts/MnoteFFI.xcframework
