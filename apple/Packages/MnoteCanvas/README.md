# MnoteCanvas

The Metal canvas over the engine of `MnoteEngine`: `CanvasView(controller: CanvasController(source: document))`.

The app has to:

- call `EngineDocument.prewarm()` once at start;
- call `controller.frameReady()` for every `frameReady` engine event, or nothing is redrawn while idle;
- not set `NSIsTouchNative` on macOS: without it, Sidecar finger touches arrive as scroll and magnify events;
- set `CADisableMinimumFrameDurationOnPhone` in the iOS Info.plist to reach 120 Hz.

Limits:

- A pushed sample cannot be amended, so late Pencil pressure corrections are only counted.
- The overlay (selection, tool previews) is drawn on the GPU (`OverlayRenderer`); items of one colour do
  not darken where they overlap, unlike drawing them one by one. Each new engine frame is hashed to reuse
  geometry: with 10 000 selected strokes about 1 ms (p95 4 ms while zooming changes items), and about
  9 ms of GPU time.

Demo: `cd Demo && xcodegen`, launch arguments in `Sources/DemoApp.swift`. Tests: `swift test` (the pixel
tests need `tools/imgdiff` built into `build/imgdiff-target`, see `PixelTests.swift`).
