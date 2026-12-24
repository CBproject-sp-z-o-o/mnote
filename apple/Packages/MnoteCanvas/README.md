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
  not darken where they overlap, unlike drawing them one by one. The selection highlight arrives as a
  group (`CanvasController` turns that on): built once for its id, then only transformed. A zoom gives
  it a new id. With 10 000 selected strokes it takes about 3 ms of GPU time (p95 6 ms).
- While a selection is dragged, moves are coalesced until the engine applied the last one: it needs about
  4 ms for each with 10 000 strokes, longer than the time between two samples of a 240 Hz pen.

Demo: `cd Demo && xcodegen`, launch arguments in `Sources/DemoApp.swift`. Tests: `swift test` (the pixel
tests need `tools/imgdiff` built into `build/imgdiff-target`, see `PixelTests.swift`).
