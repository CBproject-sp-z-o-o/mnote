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
- Interruptions (window or scene going away, sheet, view removed, hover leaving) send Up at the last
  position and keep what is there (`endInput`). Cancel is not sent: the engine would drop the selection, a
  shape between clicks and text editing.
- A finger stroke which moved less than 50 points and is younger than half a second is discarded when a
  second finger or a system gesture takes over; when the Pencil arrives, age does not count (palm). Longer
  ones are kept.
- macOS presents without display sync and with two drawables, also in full screen. Input to presented
  (M2, 60 Hz, p95) was 1.3 refreshes in full screen with that, 2.9 to 4 with the sync and three
  drawables, and the Metal HUD said "Composited", so no tearing. The system reports such frames as
  presented a few ms after a refresh: if the glass only shows them at the next one, the bound is 2.
  With three drawables and no sync the HUD said "Direct", which can tear. Not judged with a camera, nor
  on an external or 120 Hz display.
- While a selection is dragged, moves are coalesced until the engine applied the last one: it needs about
  4 ms for each with 10 000 strokes, longer than the time between two samples of a 240 Hz pen.

Demo: `cd Demo && xcodegen`, launch arguments in `Sources/DemoApp.swift`. Tests: `swift test` (the pixel
tests need `tools/imgdiff` built into `build/imgdiff-target`, see `PixelTests.swift`).

Gesture tests (real multi-finger touches on a simulator, result read from the saved document):
`xcodebuild -project Demo/MnoteCanvasDemo.xcodeproj -scheme CanvasDemoGestures -destination 'id=<iPad>' test`.
They drive the private event synthesis behind XCUITest, see `Demo/UITests/Touches.h`.
