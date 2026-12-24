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
| `uiState()`, `id()`, `sourceFormatVersion()`, `repairedNumbers()` | read a cached value |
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

`mnote_pen_discard` (`document.discardCurrentInput()`) removes what the pen has done since its last
down, for a palm or finger stroke when the Pencil arrives or a second finger lands. Nothing is added
to the undo history. It is queued with the samples: those pushed before it belong to the discarded
input, so push none of that touch afterwards, a later move would start a new stroke. A push of any size is one
piece: a discard from another thread lands before or after all of it, not inside. With no input in progress it does nothing.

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

## Large documents

Bitmap pages are saved as raw pixels in base64: an imported A4 page is about 11.5 MB of pixels, so
a note with a few dozen of them decompresses to gigabytes-worth of text quickly. No size is
refused. `open` fails with `.TooLarge(decompressedBytes, neededBytes)` when the estimated memory is
above `EngineCore.largeDocumentBytes()`: a quarter of physical memory, on iOS at most half of
`os_proc_available_memory()`. Ask the user ("This document needs about X GB. Open anyway?") and
call `open` again with `allowLarge: true`. Do this for drafts and autosaves too, and never delete
one because of this error. With `allowLarge` the app can still be killed for memory.

`neededBytes` is the decompressed size for files of version 0.15, which are read in pieces, and
three times that for older `.rnote` and `.xopp` files, which are held whole.

Measured peak footprint (Mac, text pages), loading only / open and scroll through / also save:

| document | decompressed | load | scroll | save |
|---|---|---|---|---|
| 100 bitmap A4 pages | 0.77 GB | 0.68 GB (was 1.53) | 0.75 GB | 0.81 GB (was 2.3) |
| 200 bitmap A4 pages | 1.54 GB | 1.32 GB (was 3.0) | 1.40 GB | 1.49 GB (was 4.5) |
| 200 vector A4 pages | 0.40 GB | 0.54 GB (was 0.89) | 0.68 GB | 0.70 GB (was 1.35) |

A 500 MB budget for 200 pages is not met with either kind of import: all pages are kept in memory.

## Untrusted files

`open` refuses, with `.Load`, a `.rnote` with an SVG image nested more than 1024 deep, and a
`.xopp` whose XML is nested more than 100 deep or has a document type declaration. Deeply nested
XML would overflow the parser's stack, which ends the process and cannot be caught. A compressed
bomb is not told apart from a large document: it gets `.TooLarge`, found without holding it in
memory. JSON nesting is limited to 128 by serde_json. Parsing runs on rayon workers, the engine on
its own thread (8 MiB stacks).

### Limits

| limit | can a real file hit it? | what happens |
|---|---|---|
| SVG nesting 512 at import | no, drawings are a few dozen deep | the import fails with a message. Above about 500 the drawing is accepted but the renderer refuses to draw it (as in rnote); it stays in the file |
| SVG nesting 1024 in documents | no, more than an import takes | `open` fails with `.Load` |
| `.xopp` XML depth 100 | no, the format is 4 deep | `open` fails with `.Load` |
| 10 000 pages | hardly, e.g. one stroke dragged very far away | `pageBounds` lists 10 000; page exports fail with a message instead of leaving pages out. Saving and selection export are not affected |
| 4096 hitboxes per shape | a shape longer than about 61 000 points | selecting and erasing it get coarser. Not saved, nothing lost |
| 3 000 000 dots per textured line | only a file with absurd sizes | it is drawn and exported sparser. The stroke is saved unchanged |

### Damaged values

Saving writes 0 for a number which is not finite, never `null`, so what is saved opens again.
Files which already hold `null` in place of a number of a stroke or the camera (rnote writes
those, and cannot open them) are read with 0, or 0.5 for a pressure. `repairedNumbers()` is then above 0: tell the user to check
the document. A zoom, offset or size the camera cannot work with is replaced.

A stroke whose geometry cannot be drawn is kept and saved, but is not shown, selected, erased,
recoloured or moved, and its page can be removed without losing it. Only clearing the document
removes it.

## Errors

A panic in a document is caught; the document is **poisoned**: it reports once, ignores commands and
fails calls with `.Poisoned`. Other documents are not affected. Reopen from the last saved bytes.
Failures of posted commands arrive as `error` events.

## Not covered yet

Marked text, 0.14 export, recognition, pressure curves, templates, search. They are M2/M3.
