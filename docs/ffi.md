# The engine interface (`crates/mnote-ffi`, `apple/Packages/MnoteEngine`)

One static library with two interfaces onto the same documents:

- **UniFFI** (`EngineCore`, `DocumentHandle`, `DocumentDelegate`) for commands and state.
- **C** (`include/mnote.h`, Swift module `CMnote`) for the hot path: pen, camera, tick, frames.

Swift uses `import MnoteEngine`, which re-exports both and adds `EngineDocument` and `Frame`.

## Build

```sh
third_party/apple-deps/build.sh      # once: the C libraries
tools/build-xcframework.sh           # build/MnoteFFI.xcframework, bindings, header
```

Run it after every change in `crates/`. It makes the two git-ignored things the package needs:
`artifacts/MnoteFFI.xcframework` and `Sources/MnoteBindings/mnote_ffi.swift`.

### Crash hook for testing recovery

`MNOTE_TEST_HOOKS=1 tools/build-xcframework.sh` builds a library with `EngineDocument.debugPanic()`
working: the document is poisoned like after a real engine crash. The method exists in every build,
so the app needs no `#if`, but without the variable it returns false and the Rust code is not there
(the script checks this). Use the variable for the app's Debug and test builds; run the script
again without it before a Release build.

## Threading

Each document has its own thread, which owns the engine. Pen samples, keys, text and commands
go into **one ordered queue**; engine tasks (render results, timers) are handled between them.

| Call | Behaviour |
|---|---|
| `mnote_*`, and `DocumentHandle` calls returning `u64` | post and return at once, any thread |
| `uiState()`, `id()`, `sourceFormatVersion()` | read a cached value |
| `async` calls | run after everything posted before; the engine thread only takes a snapshot, encoding runs on a worker |
| `close()` | waits for the engine thread, every caller |
| release of a `DocumentHandle` or `EngineDocument` | closes without waiting, safe on the main thread |
| delegate callbacks | **on the engine thread**: return quickly, do not call back synchronously. `EngineDocument.events` does this for you |

Documents are `u64` ids in C. An unknown or closed id is harmless. `close()` also releases the
delegate, which ends the `events` stream.

Engine threads are kept and reused (up to 8 idle): Pango's per-thread font map is never freed.

## Startup

Call `EngineDocument.prewarm()` once when the app starts. The first use of text rendering on a
thread costs 30-75 ms; `prewarm` pays it for the worker threads, and each document thread warms
itself once its first frame is out (or before its first command).

## Coordinates and time

- Input and camera are in **surface points**, origin top left, y down.
  `surface = document * zoom - offset`. Frames are entirely in **document coordinates**.
- `scale_factor` is pixels per point. Images are rendered at `zoom * scale_factor`.
- `time_s` is seconds of uptime without sleep (`NSEvent.timestamp`, `UITouch.timestamp`,
  `CACurrentMediaTime()`). Never stamp samples with the arrival time.

## Pen input

`mnote_pen_push(doc, samples, n)`, oldest first. Phases: down, move (while down), up, hover, cancel.
Any number of samples may be pushed at once. A move or hover whose position is not finite is
dropped; down, up and cancel are kept at a neighbouring position. Positions are limited to
±16384 surface points, camera offsets and content positions to ±1e7.

Pressure is final once pushed: the engine cannot change a point it has handled, so there is no
amend call. A host which wants a late `UITouch` estimate may hold the down sample back for it.

Tools: pen and eraser set the engine's pen mode; mouse and touch keep it and get the default pressure.
Moves and hovers are thinned by the engine's backlog policy for the current pen (the last sample of a
push always passes); down, up and cancel are never dropped. Tilt is carried but the engine does not
use it yet. Modifier bits: shift 1, ctrl 2 (send Command as ctrl), alt 4.

Pen buttons and other shortcuts: `handle.shortcut(key:)`. Keys: `handle.key(key:modifiers:)`.
Committed text: `handle.text(text:)`. Marked (IME) text is not supported yet.

## Camera

The host owns pan and zoom: transform the last frame on the GPU at once, then call
`mnote_camera_set` (latest wins). The engine clamps the offset (`offset_min/max` in the frame) and
grows infinite documents. Zoom is limited to 0.2...6 and is applied through the engine's safe zoom
path: images are re-rendered about 0.4 s after the last change. The first camera applies at once.

Each pushed batch is converted to document coordinates with the camera set last *before the push*,
i.e. the one the user was looking at.

The engine also moves the view itself (opening a file, zoom and pan tools, edge nudging,
return to origin). Then `camera_revision` grows: adopt `frame.camera` and set it back.
Only do so when `host_camera_seq` is at least your last `mnote_camera_set` result, or the
revision grew again since.

## Frames

On `frameReady`, call `doc.frame(after: lastSeq)`. It is complete (never a delta): page, images
(`id`, `group`, premultiplied RGBA8, quad, blend), placeholders for strokes still rendering, and the
overlay display list (fills, strokes, clips, rasters). Upload textures once per image `id`.
A `Frame` stays valid until released, even after the document closed. In Swift read its buffers
inside `withView`/`withImages`: ARC may release a frame right after its last use, while a pointer
taken from it is still being read. While `animating` is true,
call `mnote_tick(doc, targetTime)` once per display frame. Each call is one animation step, the
time is not used.

Images cover the viewport plus 40 % on each side.

Page calls return at most 10 000 pages, those with content.

### Overlay groups

The highlight of a selection has thousands of items which only move together while dragged. Turn on
`handle.setOverlayGroups(enabled: true)` and it arrives as one item of kind
`MnoteOverlayKind_Group`, whose `group` is an index into `view.groups`:

```swift
frame.withView { _ in
    for item in frame.overlayItems where item.kind == MnoteOverlayKind_Group.rawValue {
        let group = frame.groups[item.group]            // MnoteGroup: id, transform, content
        let drawing = cache[group.id] ?? build(group.content.pointee)
        draw(drawing, at: group.transform)              // where the item is in the list
    }
}
// MnoteGroupContent: overlayItems, pathElements, dashLengths, rasterImages.
```

- `content` uses the layout of the frame's own display list, in group coordinates, without nested
  groups. Its clips are balanced.
- `transform` (a, b, c, d, tx, ty) maps group to document coordinates. It applies to paths and
  raster transforms. Stroke widths and dashes are document lengths, do not scale them.
- An id is never reused and its content never changes. Every frame showing the group points to
  the same memory, converted once. The pointers are valid while a frame holding them is, so build
  what you draw when you first see an id; keep that as long as you like. Drop it when a frame no
  longer shows the id (a new selection gets a new id).
- Off (the default), the items are listed one by one, transformed, as before.

## State and configuration

`stateChanged` carries a `UiState` with `seq`. Command calls return numbers; a state with
`appliedCommand >= n` includes command `n`, so an optimistic UI ignores older states for that value.
`contentRevision` grows with every change that needs saving: compare it with
`SaveResult.contentRevision`.

Configs are the engine's serde JSON: pens (`PensConfig`), engine (`EngineConfig`) and document
(`DocumentConfig`). Read, change, write back. `EngineCore.defaultConfigJson()` gives
`{"document": ..., "engine": ...}`, which `newDocument` accepts, partially too.

## Untrusted files

`open` refuses, with `.Load`, a file which decompresses to more than 512 MiB, a `.rnote` with an
SVG image nested more than 512 deep, and a `.xopp` whose XML is nested more than 100 deep or has a
document type declaration. SVG and stroke content imports are checked the same way. Deeply nested XML would
overflow the parser's stack, which ends the process and cannot be caught. JSON nesting is limited
to 128 by serde_json. Parsing runs on rayon workers, the engine on its own thread (8 MiB stacks).

## Errors

A panic in a document is caught; the document is **poisoned**: it reports once, ignores commands and
fails calls with `.Poisoned`. Other documents are not affected. Reopen from the last saved bytes.
Failures of posted commands arrive as `error` events.

## Not covered yet

Marked text, 0.14 export, recognition, pressure curves, templates, search. They are M2/M3.
