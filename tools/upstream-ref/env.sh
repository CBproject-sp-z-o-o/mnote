# Source from bash:  . tools/upstream-ref/env.sh <rust-triple>
# Thin wrapper over third_party/apple-deps/env.sh (package M0-A) plus the job limits.
_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNOTE_ROOT="${MNOTE_ROOT:-$(dirname "$(git -C "$_here" rev-parse --path-format=absolute --git-common-dir)")}"
_deps="$_here/../../third_party/apple-deps/env.sh"
# until m0/apple-deps is merged, take the script from its worktree
[ -f "$_deps" ] || _deps="$MNOTE_ROOT/.worktrees/apple-deps/third_party/apple-deps/env.sh"
. "$_deps" "$1" || return 1
export CARGO_BUILD_JOBS=3 CMAKE_BUILD_PARALLEL_LEVEL=3 CMAKE_POLICY_VERSION_MINIMUM=3.5
export MNOTE_ROOT PREFIX="${PKG_CONFIG_LIBDIR%/lib/pkgconfig}"
# system-deps rejects *_NO_PKG_CONFIG without a library to link instead; CoreText is always linked.
for _v in FREETYPE2 FONTCONFIG PANGOFT2; do
    eval "[ -z \"\${SYSTEM_DEPS_${_v}_NO_PKG_CONFIG:-}\" ] || export SYSTEM_DEPS_${_v}_LIB_FRAMEWORK=CoreText"
done
unset _v _here _deps
