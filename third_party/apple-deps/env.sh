# Source this, do not run it:  source third_party/apple-deps/env.sh <rust-triple>
# Then `cargo build --target <rust-triple>` finds the static libraries. bash and zsh.
_mnote_triple=${1:-}
_mnote_here=$(cd "$(dirname "${BASH_SOURCE:-$0}")" && pwd)
_mnote_root=${MNOTE_DEPS_DIR:-$(dirname "$(git -C "$_mnote_here" rev-parse --path-format=absolute --git-common-dir)")/build/apple-deps}
case $_mnote_triple in
    aarch64-apple-darwin)  _mnote_sdk=macosx ;;
    aarch64-apple-ios)     _mnote_sdk=iphoneos ;;
    aarch64-apple-ios-sim) _mnote_sdk=iphonesimulator ;;
    *) echo "usage: source env.sh aarch64-apple-{darwin,ios,ios-sim}" >&2; return 1 ;;
esac
if [ ! -f "$_mnote_root/$_mnote_triple/READY" ]; then
    echo "env.sh: no READY in $_mnote_root/$_mnote_triple, run build.sh first" >&2
    return 1
fi
export PKG_CONFIG_LIBDIR="$_mnote_root/$_mnote_triple/prefix/lib/pkgconfig"
unset PKG_CONFIG_PATH
export PKG_CONFIG_ALLOW_CROSS=1 PKG_CONFIG_ALL_STATIC=1 SYSTEM_DEPS_LINK=static
SDKROOT=$(xcrun --sdk $_mnote_sdk --show-sdk-path)
export SDKROOT
# librsvg's system-deps metadata asks for these, but none of its Rust code calls them: CoreText
# replaces them. system-deps skips pkg-config, and insists on being given something to link, so
# name a framework that is linked anyway.
export SYSTEM_DEPS_FREETYPE2_NO_PKG_CONFIG=1 SYSTEM_DEPS_FREETYPE2_LIB_FRAMEWORK=CoreText
if [ $_mnote_sdk = macosx ]; then
    export MACOSX_DEPLOYMENT_TARGET=26.0
    unset SYSTEM_DEPS_FONTCONFIG_NO_PKG_CONFIG SYSTEM_DEPS_FONTCONFIG_LIB_FRAMEWORK
    unset SYSTEM_DEPS_PANGOFT2_NO_PKG_CONFIG SYSTEM_DEPS_PANGOFT2_LIB_FRAMEWORK
else
    export IPHONEOS_DEPLOYMENT_TARGET=26.0
    export SYSTEM_DEPS_FONTCONFIG_NO_PKG_CONFIG=1 SYSTEM_DEPS_FONTCONFIG_LIB_FRAMEWORK=CoreText
    export SYSTEM_DEPS_PANGOFT2_NO_PKG_CONFIG=1 SYSTEM_DEPS_PANGOFT2_LIB_FRAMEWORK=CoreText
fi
unset _mnote_triple _mnote_here _mnote_root _mnote_sdk
