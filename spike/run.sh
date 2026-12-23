#!/bin/bash
# usage: spike/run.sh <mac|ipad> <file.rnote> <out_dir>
# Env: MNOTE_ENGINE  engine checkout (default build/upstream-ref/main)
#      SIM_NAME      simulator (default "iPad Pro 13-inch (M5)")
set -euo pipefail
[ $# -eq 3 ] || { sed -n 2,4p "$0" >&2; exit 2; }
platform="$1"
input="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
mkdir -p "$3"
out="$(cd "$3" && pwd)"
[ -f "$input" ] || { echo "no such file: $input" >&2; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"

case "$platform" in
  mac) triple=aarch64-apple-darwin; destination="platform=macOS,arch=arm64"; products=Release ;;
  ipad) triple=aarch64-apple-ios-sim; destination="generic/platform=iOS Simulator"; products=Release-iphonesimulator ;;
  *) echo "platform must be mac or ipad" >&2; exit 2 ;;
esac
. "$HERE/../tools/upstream-ref/env.sh" "$triple"

engine="${MNOTE_ENGINE:-$MNOTE_ROOT/build/upstream-ref/main}"
shim="$HERE/render-shim"
if [ "$(readlink "$HERE/engine-src" || true)" != "$engine" ]; then
  ln -sfn "$engine" "$HERE/engine-src"
  rm -f "$shim/Cargo.lock"
fi
# start from the engine's locked versions
[ -f "$shim/Cargo.lock" ] || cp "$engine/Cargo.lock" "$shim/Cargo.lock"

mkdir -p "$HERE/build"
log="$HERE/build/$platform-cargo.log"
(cd "$shim" && cargo rustc --release --target "$triple" -- --print native-static-libs) 2>&1 | tee "$log"
# frameworks and system libraries the static library needs
native="$(sed -n 's/^note: native-static-libs: //p' "$log" | tail -1)"
[ -n "$native" ] || { echo "rustc did not report native-static-libs" >&2; exit 1; }

(cd "$HERE/RenderHost" && xcodegen generate --quiet)
derived="$HERE/build/$platform"
# relink even if only the Rust library changed
rm -rf "$derived/Build/Products"
xcodebuild -project "$HERE/RenderHost/RenderHost.xcodeproj" -scheme RenderHost -configuration Release \
  -destination "$destination" -derivedDataPath "$derived" -quiet \
  "OTHER_LDFLAGS=-lmnote_render_shim $native" build
app="$derived/Build/Products/$products/RenderHost.app"

wait_for_done() { # dir pid_check
  for _ in $(seq 1 1800); do
    [ -f "$1/done" ] && return 0
    eval "$2" || { echo "app exited without a done marker" >&2; return 1; }
    sleep 0.5
  done
  echo "timed out" >&2
  return 1
}

if [ "$platform" = mac ]; then
  rm -f "$out/done"
  "$app/Contents/MacOS/RenderHost" -input "$input" -outDir "$out" -ApplePersistenceIgnoreState YES &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT
  wait_for_done "$out" "kill -0 $pid 2>/dev/null"
else
  sim="${SIM_NAME:-iPad Pro 13-inch (M5)}"
  id=io.github.mnote.spike.RenderHost
  xcrun simctl bootstatus "$sim" -b >/dev/null
  xcrun simctl install "$sim" "$app"
  data="$(xcrun simctl get_app_container "$sim" $id data)"
  mkdir -p "$data/Documents"
  rm -rf "$data/Documents/out"
  cp "$input" "$data/Documents/input.rnote"
  launched="$(xcrun simctl launch --terminate-running-process "$sim" $id -input input.rnote)"
  pid="${launched##* }"
  wait_for_done "$data/Documents/out" "kill -0 $pid 2>/dev/null"
  xcrun simctl io "$sim" screenshot "$out/screenshot.png" >/dev/null
  cp "$data/Documents/out/"* "$out/"
fi
code="$(cat "$out/done")"
ls -l "$out"
[ "$code" = 0 ] || { echo "render failed ($code):" >&2; cat "$out/error.txt" >&2; exit 1; }
