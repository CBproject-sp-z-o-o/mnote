#!/usr/bin/env bash
# Builds a Release mnote.app, ad-hoc signs it (inside-out), and produces
# dist/mnote-<ver>.zip, dist/mnote-<ver>.dmg, the CLI tarball and SHA256SUMS.txt.
# Usage: scripts/package.sh <version>
set -euo pipefail

VERSION="${1:?usage: scripts/package.sh <version>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BUILD="$ROOT/build/release"
DIST="$ROOT/dist"
APP="$BUILD/Build/Products/Release/mnote.app"

rm -rf "$DIST"
mkdir -p "$DIST"

echo "==> Generating Xcode project"
xcodegen generate

echo "==> Building mnote.app (Release)"
xcodebuild -project mnote.xcodeproj -scheme mnote -configuration Release \
  -derivedDataPath "$BUILD" CODE_SIGNING_ALLOWED=NO \
  MARKETING_VERSION="$VERSION" build

[ -d "$APP" ] || { echo "error: $APP not found" >&2; exit 1; }

echo "==> Ad-hoc signing (inside-out)"
# Nested code first: extensions (with their own entitlements when present),
# then frameworks/XPC services, then the app itself.
if [ -d "$APP/Contents/PlugIns" ]; then
  while IFS= read -r -d '' appex; do
    name="$(basename "$appex" .appex)"
    ent="$(find "$ROOT" \( -path "$ROOT/build" -o -path "$ROOT/.build" -o -path "$ROOT/dist" \) -prune -o \
            -name "$name.entitlements" -print -quit)"
    args=(--force --sign - --timestamp=none)
    if [ -n "$ent" ]; then args+=(--entitlements "$ent"); fi
    echo "   signing $name${ent:+ (entitlements: ${ent#"$ROOT"/})}"
    codesign "${args[@]}" "$appex"
  done < <(find "$APP/Contents/PlugIns" -maxdepth 1 -name '*.appex' -print0)
fi
for sub in Frameworks XPCServices; do
  if [ -d "$APP/Contents/$sub" ]; then
    while IFS= read -r -d '' item; do
      codesign --force --sign - --timestamp=none "$item"
    done < <(find "$APP/Contents/$sub" -maxdepth 1 \( -name '*.framework' -o -name '*.xpc' -o -name '*.dylib' \) -print0)
  fi
done
app_ent="$(find "$ROOT/App" -maxdepth 2 -name '*.entitlements' -print -quit)"
app_args=(--force --sign - --timestamp=none)
if [ -n "$app_ent" ]; then app_args+=(--entitlements "$app_ent"); fi
codesign "${app_args[@]}" "$APP"

echo "==> Verifying signature"
codesign --verify --strict --verbose=2 "$APP"
if [ -d "$APP/Contents/PlugIns" ]; then
  find "$APP/Contents/PlugIns" -maxdepth 1 -name '*.appex' -print0 |
    xargs -0 -n1 codesign --verify --strict --verbose=2
fi

echo "==> Packaging"
ditto -c -k --keepParent "$APP" "$DIST/mnote-$VERSION.zip"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/dmg"
ditto "$APP" "$STAGE/dmg/mnote.app"
ln -s /Applications "$STAGE/dmg/Applications"
hdiutil create -volname mnote -srcfolder "$STAGE/dmg" -ov -format UDZO "$DIST/mnote-$VERSION.dmg"

echo "==> Building mnote-cli (release)"
swift build -c release --product mnote-cli
BIN="$(swift build -c release --show-bin-path)/mnote-cli"
mkdir -p "$STAGE/cli"
cp "$BIN" "$STAGE/cli/mnote-cli"
codesign --force --sign - --timestamp=none "$STAGE/cli/mnote-cli"
tar -czf "$DIST/mnote-cli-$VERSION-macos-arm64.tar.gz" -C "$STAGE/cli" mnote-cli

echo "==> Checksums"
(cd "$DIST" && shasum -a 256 "mnote-$VERSION.zip" "mnote-$VERSION.dmg" \
  "mnote-cli-$VERSION-macos-arm64.tar.gz" > SHA256SUMS.txt)
cat "$DIST/SHA256SUMS.txt"
echo "Done: $DIST"
