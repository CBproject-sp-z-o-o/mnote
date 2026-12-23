# MnoteCanvas

The Metal canvas over the engine of `MnoteEngine`: `CanvasView(controller: CanvasController(source: document))`.

The app has to:

- call `controller.frameReady()` for every `frameReady` engine event, or nothing is redrawn while idle;
- not set `NSIsTouchNative` on macOS: without it, Sidecar finger touches arrive as scroll and magnify events;
- set `CADisableMinimumFrameDurationOnPhone` in the iOS Info.plist to reach 120 Hz.

Limits:

- A pushed sample cannot be amended, so late Pencil pressure corrections are only counted.
- The overlay (selection, tool previews) is rasterized on the CPU. A select-all of 10 000 strokes costs
  about 70 ms per rasterization, so it is redrawn only when the view rests.
- While the engine draws a long highlighter stroke, it merges its images with multiply and the stroke
  darkens until pen up.

Demo: `cd Demo && xcodegen`, launch arguments in `Sources/DemoApp.swift`. Tests: `swift test` (the pixel
tests need `tools/imgdiff` built into `build/imgdiff-target`, see `PixelTests.swift`).
