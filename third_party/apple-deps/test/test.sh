#!/bin/bash
# Compiles smoke.c against each built prefix, runs it (macOS natively, iOS in a booted
# simulator) and checks the iOS binaries for forbidden frameworks and private symbols.
# usage: test.sh [simulator name or UDID, default "booted"]
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(git -C "$here" rev-parse --path-format=absolute --git-common-dir)")
root=${MNOTE_DEPS_DIR:-$repo/build/apple-deps}
out=$repo/build/apple-deps-gate
sim=${1:-booted}

for triple in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
    case $triple in
        aarch64-apple-darwin) sdk=macosx target=arm64-apple-macos26.0 ;;
        aarch64-apple-ios) sdk=iphoneos target=arm64-apple-ios26.0 ;;
        aarch64-apple-ios-sim) sdk=iphonesimulator target=arm64-apple-ios26.0-simulator ;;
    esac
    dir=$out/$triple
    mkdir -p "$dir"
    flags=$(PKG_CONFIG_LIBDIR="$root/$triple/prefix/lib/pkgconfig" \
        pkg-config --static --cflags --libs pangocairo cairo-pdf cairo-svg)
    echo "== $triple: link"
    # shellcheck disable=SC2086
    xcrun --sdk $sdk clang -target $target -Wall "$here/smoke.c" -o "$dir/smoke" $flags \
        -Wl,-no_warn_duplicate_libraries
    case $triple in
        aarch64-apple-darwin) "$dir/smoke" "$dir" ;;
        aarch64-apple-ios-sim) xcrun simctl spawn "$sim" "$dir/smoke" "$dir" ;;
    esac
    if [[ $triple != aarch64-apple-darwin ]]; then
        echo "== $triple: otool -L"
        otool -L "$dir/smoke"
        echo "== $triple: forbidden symbols and strings (expect none)"
        bad='ApplicationServices|CGContextGetType|CGContextGetAllowsFontSmoothing|FMGetATSFontRefFromFont|CGDisplay|CGSConnection|_CGS'
        if { nm -u "$dir/smoke"; otool -L "$dir/smoke"; strings -a "$dir/smoke"; } | grep -E "$bad"; then
            echo "FAIL: forbidden reference in $dir/smoke" >&2
            exit 1
        fi
        echo none
    fi
done
