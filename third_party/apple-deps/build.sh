#!/bin/bash
# Builds rnote-engine's C dependencies as static libraries for Apple targets.
# usage: build.sh [--clean] [rust-triple ...]        (see README.md)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(git -C "$here" rev-parse --path-format=absolute --git-common-dir)")
root=${MNOTE_DEPS_DIR:-$repo/build/apple-deps}
jobs=${JOBS:-4}
min_os=26.0

clean=0
if [[ ${1:-} == --clean ]]; then clean=1; shift; fi
triples=("$@")
((${#triples[@]})) || triples=(aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim)

for tool in meson ninja pkg-config python3 curl shasum; do
    command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done
pkgconf=$(command -v pkg-config)
unset SDKROOT PKG_CONFIG_PATH CPATH LIBRARY_PATH CFLAGS CXXFLAGS CPPFLAGS LDFLAGS \
    MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET

# lines of: name url sha256 file patch
lock=$(python3 -I - "$here/deps.lock.toml" <<'PY'
import sys, tomllib
for name, d in tomllib.load(open(sys.argv[1], 'rb')).items():
    print(name, d['url'], d['sha256'], d.get('file', d['url'].rsplit('/', 1)[1]), d.get('patch', '-'))
PY
)

if ((clean)); then
    for t in "${triples[@]}"; do rm -rf "${root:?}/${t:?}"; done
    rm -rf "${root:?}/src"
fi
mkdir -p "$root/downloads" "$root/src"

# Download, verify, then extract each archive into its own new directory and patch it.
while read -r name url sha file patch; do
    archive=$root/downloads/$file
    [[ -f $archive ]] || curl -fsSL --retry 3 -o "$archive" "$url"
    echo "$sha  $archive" | shasum -a 256 -c - >/dev/null || { echo "bad checksum: $archive" >&2; exit 1; }
    if [[ ! -f $root/src/$name.ok ]]; then
        rm -rf "${root:?}/src/${name:?}"
        mkdir "$root/src/$name"
        tar -xf "$archive" -C "$root/src/$name" --strip-components=1
        [[ $patch == - ]] || patch -d "$root/src/$name" -p1 -s <"$here/patches/$patch"
        touch "$root/src/$name.ok"
    fi
done <<<"$lock"
# glib builds proxy-libintl as a subproject
rm -rf "${root:?}/src/glib/subprojects/proxy-libintl-0.5"
cp -R "$root/src/proxy-libintl" "$root/src/glib/subprojects/proxy-libintl-0.5"

meson_pkg() { # name [meson options...]
    local name=$1 b=${work:?}/$1
    shift
    rm -rf "${b:?}"
    meson setup "$b" "$root/src/$name" --cross-file "$cross" --prefix "$prefix" --libdir lib \
        --buildtype release --default-library static --wrap-mode nodownload "$@"
    meson compile -C "$b" -j "$jobs"
    meson install -C "$b" --no-rebuild --quiet
}

auto_pkg() { # name [configure options...]
    local name=$1 b=${work:?}/$1
    shift
    rm -rf "${b:?}"
    mkdir -p "$b"
    (
        cd "$b"
        export CC="/usr/bin/clang -target $clang_target -isysroot $sdk" CFLAGS="-O2"
        export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
        export CPPFLAGS="-I$prefix/include" LDFLAGS="-L$prefix/lib"
        "$root/src/$name/configure" --prefix="$prefix" --libdir="$prefix/lib" \
            --disable-shared --enable-static ${host_args[@]+"${host_args[@]}"} "$@"
        make -j "$jobs"
        make install
    )
}

# .pc files for libraries that the SDK already ships
sdk_pc() {
    local z x
    z=$(sed -n 's/^#define ZLIB_VERSION "\([0-9.]*\).*/\1/p' "$sdk/usr/include/zlib.h")
    x=$(sed -n 's/^#define LIBXML_DOTTED_VERSION "\(.*\)"/\1/p' "$sdk/usr/include/libxml2/libxml/xmlversion.h")
    printf 'Name: zlib\nDescription: zlib from the SDK\nVersion: %s\nLibs: -lz\n' "$z" \
        >"$prefix/lib/pkgconfig/zlib.pc"
    printf 'Name: libxml-2.0\nDescription: libxml2 from the SDK\nVersion: %s\nLibs: -lxml2\nCflags: -I%s/usr/include/libxml2\n' \
        "$x" "$sdk" >"$prefix/lib/pkgconfig/libxml-2.0.pc"
}

build_triple() {
    local triple=$1 sdk_name subsystem wrapper=true
    case $triple in
        aarch64-apple-darwin)
            sdk_name=macosx clang_target=arm64-apple-macos$min_os subsystem=macos wrapper=false
            host_args=() ;;
        aarch64-apple-ios)
            sdk_name=iphoneos clang_target=arm64-apple-ios$min_os subsystem=ios
            host_args=(--host=aarch64-apple-ios --build=aarch64-apple-darwin) ;;
        aarch64-apple-ios-sim)
            sdk_name=iphonesimulator clang_target=arm64-apple-ios$min_os-simulator subsystem=ios-simulator
            host_args=(--host=aarch64-apple-ios --build=aarch64-apple-darwin) ;;
        *) echo "unknown target: $triple" >&2; exit 1 ;;
    esac
    sdk=$(xcrun --sdk $sdk_name --show-sdk-path)
    prefix=${root:?}/${triple:?}/prefix
    work=${root:?}/${triple:?}/build
    cross=$work/cross.ini
    rm -f "${root:?}/${triple:?}/READY"
    rm -rf "${prefix:?}"
    mkdir -p "$prefix/lib/pkgconfig" "$work"
    sed -e "s|@CLANG_TARGET@|$clang_target|g" -e "s|@SDK@|$sdk|g" -e "s|@PREFIX@|$prefix|g" \
        -e "s|@PKG_CONFIG@|$pkgconf|g" -e "s|@SUBSYSTEM@|$subsystem|g" -e "s|@EXE_WRAPPER@|$wrapper|g" \
        "$here/cross/meson-cross.ini.in" >"$cross"
    sdk_pc

    auto_pkg libffi --disable-docs --disable-multi-os-directory
    auto_pkg pcre2 --disable-jit
    meson_pkg glib -Dtests=false -Dnls=disabled -Dintrospection=disabled -Dman-pages=disabled \
        -Ddocumentation=false -Dsysprof=disabled -Ddtrace=disabled -Dsystemtap=disabled \
        -Dlibelf=disabled -Dxattr=false -Dbsymbolic_functions=false
    auto_pkg libpng --disable-tests --disable-tools
    meson_pkg pixman -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled -Dopenmp=disabled
    meson_pkg cairo -Dtests=disabled -Dfontconfig=disabled -Dfreetype=disabled -Dpng=enabled \
        -Dzlib=enabled -Dglib=enabled -Dquartz=enabled -Dxlib=disabled -Dxcb=disabled \
        -Dlzo=disabled -Dspectre=disabled -Dsymbol-lookup=disabled
    meson_pkg fribidi -Ddocs=false -Dtests=false -Dbin=false
    meson_pkg harfbuzz -Dcoretext=enabled -Dglib=enabled -Dgobject=disabled -Dfreetype=disabled \
        -Dcairo=disabled -Dicu=disabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled \
        -Dbenchmark=disabled -Dintrospection=disabled -Dpng=disabled -Dzlib=disabled \
        -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dsubset=disabled
    # harfbuzz is C++ but its .pc does not say so
    if grep -q '^Libs\.private:' "$prefix/lib/pkgconfig/harfbuzz.pc"; then
        sed -i '' '/^Libs\.private:/s/$/ -lc++/' "$prefix/lib/pkgconfig/harfbuzz.pc"
    else
        echo 'Libs.private: -lc++' >>"$prefix/lib/pkgconfig/harfbuzz.pc"
    fi
    meson_pkg pango -Dfontconfig=disabled -Dfreetype=disabled -Dintrospection=disabled \
        -Dbuild-testsuite=false -Dbuild-examples=false -Dlibthai=disabled -Dxft=disabled -Dcairo=enabled

    # static only, and nothing from Homebrew
    if [[ -n $(find "$prefix" -name '*.dylib') ]]; then echo "dylib in $prefix" >&2; exit 1; fi
    if grep -rn -e /opt/homebrew -e /usr/local "$prefix/lib/pkgconfig"; then
        echo "foreign path in $prefix" >&2
        exit 1
    fi
    echo "$triple built $(date -u +%FT%TZ)" >"$root/$triple/READY"
    echo "== READY $root/$triple"
}

for t in "${triples[@]}"; do
    # build tools installed by earlier packages (glib-mkenums, ...) come from the prefix
    PATH="$root/$t/prefix/bin:$PATH" build_triple "$t"
done
