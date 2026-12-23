# apple-deps

Static C libraries that rnote-engine's Rust crates need, for macOS, iOS and the iOS
simulator (arm64, minimum OS 26.0).

## Use

```sh
third_party/apple-deps/build.sh                      # all three targets
third_party/apple-deps/build.sh aarch64-apple-darwin # one target
third_party/apple-deps/build.sh --clean              # drop sources and prefixes first

source third_party/apple-deps/env.sh aarch64-apple-ios-sim
cargo build --target aarch64-apple-ios-sim
```

Needs meson, ninja, pkgconf, python3 (3.11+) and Xcode. `JOBS` sets parallelism
(default 4). Output: `$MNOTE_DEPS_DIR` (default `<main checkout>/build/apple-deps`),
with `<triple>/prefix/{lib,include,lib/pkgconfig}`. `<triple>/READY` exists only while
that prefix is complete. Downloads are kept in `downloads/`.

`env.sh` must be sourced, once per target. It sets `PKG_CONFIG_LIBDIR` (so Homebrew is
never seen), `PKG_CONFIG_ALL_STATIC`, `SYSTEM_DEPS_LINK=static`, `SDKROOT`, the
deployment target, and the `SYSTEM_DEPS_*` overrides described below.

After changing `deps.lock.toml` or a patch, run `build.sh --clean`.

`test/test.sh [simulator]` compiles `test/smoke.c` against every prefix, runs it on macOS
and in a booted iOS simulator, and fails if an iOS binary refers to ApplicationServices
or private CoreGraphics symbols.

## Contents

Versions, URLs and checksums: `deps.lock.toml`. zlib, libxml2 and iconv come from the SDK
(build.sh writes the `zlib.pc` and `libxml-2.0.pc` that the SDK lacks); they link as the
system dylibs.

Text uses CoreText on all three targets: no FreeType, no fontconfig, system fonts only.

librsvg 2.63 lists `freetype2` (all targets) and `fontconfig`, `pangoft2` (iOS) in its
system-deps metadata, but its library code calls none of them (only its test utilities).
`env.sh` tells system-deps to skip those probes and, because system-deps then insists on something to link, names CoreText, which is linked anyway. If a later
librsvg starts calling them, the link fails with undefined `FT_*`/`Fc*` symbols.

## Patches

`patches/pango-coretext-on-ios.patch`: pango enabled its CoreText backend only for the
`macos` subsystem and linked ApplicationServices. On iOS it now links CoreText,
CoreGraphics and CoreFoundation, and looks for `cairo-quartz-font`. The demo programs
(`utils/`) are not built.
- All targets: `serif` is "Times New Roman" (it was "Times", which iOS does not have) and
  `sans-serif` is a known alias (Helvetica), so Latin, Greek, Cyrillic, Hebrew and Arabic
  text lays out the same on macOS and iOS.

`patches/cairo-quartz-font-on-ios.patch`:
- iOS builds only the Quartz **font** backend, not the Quartz surfaces (those use
  `CGDisplayCopyColorSpace` and look up the private `CGContextGetType`). `cairo-quartz.h`
  then declares just `cairo_quartz_font_face_create_for_cgfont`.
- iOS has no `dlsym` lookup of `CGContextGetAllowsFontSmoothing` or the ATS function.
- All targets: glyph `x_advance` is the font's advance, not
  `MAX(bounding box width, advance)`. The inflated value made PDF output shift text after
  joined Arabic glyphs and swallow the spaces around them.

## Known limits

- iOS has no Quartz surface (`cairo_quartz_surface_*`): draw into image surfaces.
- Generic families are Times New Roman, Helvetica and Menlo; fallback fonts for other
  scripts follow CoreText and the OS. These still differ between macOS and iOS because iOS
  lacks the Mac font: `serif` Chinese (Songti SC / PingFang SC), Korean (AppleMyungjo /
  Apple SD Gothic Neo) and Devanagari (ITF Devanagari / Kohinoor), `sans-serif` Hebrew
  (Lucida Grande / Arial Hebrew), `monospace` Thai (Ayuthaya / Thonburi).
- In PDF output, glyphs without outlines in the font (color emoji) are embedded as images.
- Apple silicon only; no x86_64 simulator.
- The `.pc` files and libraries contain absolute paths: rebuild after moving the checkout
  or changing Xcode.
