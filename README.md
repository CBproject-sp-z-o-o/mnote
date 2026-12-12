# mnote

A native macOS handwriting and sketching app: a Swift / SwiftUI port of [Rnote](https://github.com/flxzt/rnote).

mnote reads and writes Rnote's `.rnote` files, so notebooks move freely between the two apps. It is **not affiliated with or endorsed by the Rnote project**. All credit for the original design, file format and algorithms goes to [The Rnote Authors](AUTHORS).

## Features

- Infinite, tiled canvas with pages, backgrounds (colour, lines, grid, dots, isometric) and focus mode
- Pens: brush (marker, solid, textured), shaper (smooth and rough shapes), typewriter text, eraser (trash and split), selector (polygon, rectangle, single, intersecting path), and tools (vertical space, camera, zoom, laser)
- Pressure, tilt and rotation aware input; stylus eraser end is supported
- **Tilt/rotation-aware calligraphy and pencil nibs**
- **Shape recognition**: hold still at the end of a stroke and it snaps to a line, ellipse, rectangle, etc.
- **Handwriting search**: on-device OCR indexes your strokes; search inside a document with Find, or across documents with Spotlight
- **Quick Look previews and Finder thumbnails** for `.rnote` files
- **Tablet tester** to check pressure, tilt, rotation, buttons and hover from your tablet
- **Shortcuts actions** to automate creating and exporting notes
- Import: images, PDF (as bitmaps), SVG, Xournal++ (`.xopp`)
- Export: PDF, SVG, PNG, JPEG, Xournal++, per document, per page, or per selection
- Workspaces, undo/redo, clipboard, printing, pen sounds, and the `mnote-cli` command line tool

## Requirements

- macOS 27 or later
- Apple silicon

## Install

1. Download `mnote-<version>.dmg` (or `.zip`) from the [Releases](https://github.com/borovas-dev/mnote/releases) page.
2. Drag `mnote.app` to `/Applications`.

**mnote is not notarized.** Releases are ad-hoc signed only, so macOS blocks the first launch. Either:

- Try to open the app once, then go to System Settings > Privacy & Security, scroll down and click **Open Anyway**; or
- Remove the quarantine flag in Terminal:

  ```sh
  xattr -dr com.apple.quarantine /Applications/mnote.app
  ```

If Quick Look previews or thumbnails do not appear, enable the extensions in System Settings > General > Login Items & Extensions (Quick Look / File Providers section).

## Tablets

- Wacom and other graphics tablets work through their macOS drivers. Pressure, tilt, rotation and the eraser end are used when the driver reports them.
- Tablet pad buttons are configured in the vendor driver as keystrokes. Map them to the shortcuts below.
- An iPad with Apple Pencil, used through Sidecar, works as a tablet with pressure, tilt and rotation.
- Use the tablet tester to check what your device reports.

## Rnote compatibility

mnote reads `.rnote` files written by Rnote 0.5 to 0.15 and writes the 0.15 format. Known deviations:

- PDF import is bitmap-only (pages are rasterised; no vector import).
- Rough and textured strokes use a different random sequence than Rnote, so they look similar in style but not pixel-identical.
- Nib effects (such as pen tilt) are baked into the stored pressure values.

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Brush, Shaper, Typewriter, Eraser, Selector, Tools | Cmd+1 ... Cmd+6 |
| Palette colour 1-9 | Option+Cmd+1 ... 9 |
| Snap to grid | Shift+Cmd+P |
| Add page / Remove page | Shift+Cmd+A / Shift+Cmd+R |
| Clear document | Cmd+L |
| Find | Cmd+F |
| Import | Shift+Cmd+I |
| Export document | Shift+Cmd+E |
| Print | Cmd+P |
| Zoom in / out | Cmd++ / Cmd+- |
| Actual size | Cmd+0 |
| Zoom to fit width | Cmd+9 |
| Return to origin | Shift+Cmd+0 |
| Show/hide inspector | Option+Cmd+I |
| Focus mode | Shift+Cmd+F |

## Command line

`mnote-cli` is included in the release as `mnote-cli-<version>-macos-arm64.tar.gz`.

```sh
mnote-cli --help
mnote-cli test notes.rnote
mnote-cli create new.rnote
mnote-cli import new.rnote --input-file notes.xopp
mnote-cli export doc notes.rnote --output-file notes.pdf
mnote-cli export doc-pages notes.rnote --output-dir out --export-format png
mnote-cli export selection all notes.rnote --output-format svg
mnote-cli thumbnail notes.rnote thumb.png --size 256
```

Subcommands: `test`, `create`, `import`, `export` (`doc`, `doc-pages`, `selection`), `thumbnail`. Use `--help` on any subcommand for options.

## Building from source

Requires Xcode 27.2 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
swift test              # library tests
xcodegen generate       # creates mnote.xcodeproj
open mnote.xcodeproj    # build and run the "mnote" scheme
```

To build release artifacts locally: `scripts/package.sh <version>` (outputs go to `dist/`).

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a map of the code.

## Contributing

Issues and pull requests are welcome. Please run `swift test` before submitting, keep changes focused, and note that contributions are accepted under GPL-3.0-or-later.

## License

GPL-3.0-or-later, see [LICENSE](LICENSE). Based on Rnote by The Rnote Authors; see [AUTHORS](AUTHORS) for credits and third-party attributions (pen sounds, Rough.js, ink-stroke-modeler).
