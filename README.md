# mnote

A native macOS, iPadOS and iOS note-taking and sketching app with a SwiftUI front end and a Rust engine.

**mnote is a modified version of [Rnote](https://github.com/flxzt/rnote)**, by Felix Zwettler and the Rnote authors.
Work on this version started on 2026-12-23. It is an independent project and is not endorsed by the Rnote authors.
The changes: the GTK 4 user interface was removed and is being replaced by SwiftUI and Metal, and the engine
crates (`rnote-engine`, `rnote-compose`) are adapted to render without GTK. The Git history shows every change.

`.rnote` remains the main file format.

**Status:** early development, not usable yet.

## Licence

GPL-3.0-or-later, the same as Rnote. See [LICENSE](LICENSE) and [AUTHORS](AUTHORS).
Bundled fonts and sounds have their own licences, listed next to them in `crates/rnote-engine/data`.
The upstream README is kept in [docs/upstream-README.md](docs/upstream-README.md).
