//! Reading files of the current version without the detour through JSON values.
//!
//! The file is decompressed in pieces and the strokes are parsed in batches as they come, so that
//! neither the whole JSON nor a copy of it is ever held in memory. With bitmap images it is many
//! times the size of the compressed file.

use crate::engine::EngineSnapshot;
use crate::store::{ChronoComponent, StrokeKey};
use crate::strokes::{Stroke, TextStroke};
use crate::{Camera, Document};
use flate2::read::MultiGzDecoder;
use rayon::iter::{IntoParallelRefIterator, ParallelIterator};
use serde::Deserialize;
use slotmap::{SecondaryMap, SlotMap};
use std::fmt::Write;
use std::io::Read;
use std::sync::Arc;

/// Strokes are parsed when this much of their JSON has been collected.
const BATCH_BYTES: usize = 32 << 20;

/// The file without its strokes.
#[derive(Deserialize)]
struct Wrapper {
    version: semver::Version,
    data: Data,
}

#[derive(Deserialize)]
struct Data {
    engine_snapshot: Snapshot,
}

/// [EngineSnapshot], with the strokes taken out.
#[derive(Deserialize)]
struct Snapshot {
    document: Option<Document>,
    camera: Option<Camera>,
    chrono_components: Arc<SecondaryMap<StrokeKey, Arc<ChronoComponent>>>,
    chrono_counter: u32,
}

/// A slot of a [SlotMap] as it is serialized.
#[derive(Deserialize)]
struct Slot {
    value: Option<Stroke>,
    version: u32,
}

/// The slots, parsed batch by batch.
#[derive(Default)]
struct Slots {
    parsed: Vec<(Option<Arc<Stroke>>, u32)>,
    batch: Vec<Vec<u8>>,
    batch_bytes: usize,
    /// Buffers of parsed batches, for the next one. Freeing and allocating them again would
    /// leave the freed ones with the allocator, on top of the document.
    spare: Vec<Vec<u8>>,
}

impl Slots {
    fn push(&mut self, json: Vec<u8>) -> Option<()> {
        self.batch_bytes += json.len();
        self.batch.push(json);
        if self.batch_bytes >= BATCH_BYTES {
            self.parse()?;
        }
        Some(())
    }

    fn parse(&mut self) -> Option<()> {
        self.batch_bytes = 0;
        let parsed = self
            .batch
            .par_iter()
            .map(|json| {
                let slot: Slot = serde_json::from_slice(json).ok()?;
                Some((slot.value.map(Arc::new), slot.version))
            })
            .collect::<Option<Vec<_>>>()?;
        self.parsed.extend(parsed);
        for mut buffer in self.batch.drain(..) {
            buffer.clear();
            self.spare.push(buffer);
        }
        Some(())
    }
}

/// Takes the elements of the `stroke_components` array out of the JSON as it comes in. Only
/// follows strings and nesting, whether the JSON is valid is the parser's business.
#[derive(Default)]
struct Splitter {
    in_string: bool,
    escaped: bool,
    depth: usize,
    /// The start of the last string, enough to compare it with the key.
    last: Vec<u8>,
    /// The last thing was `"stroke_components":`.
    array_follows: bool,
    /// The depth inside the array, while it is read.
    array: Option<usize>,
    found: bool,
    /// Everything but the elements.
    rest: Vec<u8>,
    element: Vec<u8>,
    slots: Slots,
}

const KEY: &[u8] = b"stroke_components";

impl Splitter {
    /// The elements are what is nested in the array.
    fn in_element(&self) -> bool {
        self.array.is_some_and(|array| self.depth > array)
    }

    fn keep(&mut self, bytes: &[u8]) {
        if self.in_element() {
            self.element.extend_from_slice(bytes);
        } else if self.array.is_none() {
            self.rest.extend_from_slice(bytes);
        }
    }

    fn feed(&mut self, mut chunk: &[u8]) -> Option<()> {
        while let Some(&b) = chunk.first() {
            if self.in_string {
                // Most of a large file is inside long strings.
                let plain = if self.escaped {
                    0
                } else {
                    chunk
                        .iter()
                        .position(|b| matches!(b, b'"' | b'\\'))
                        .unwrap_or(chunk.len())
                };
                if plain > 0 {
                    let room = (KEY.len() + 1).saturating_sub(self.last.len());
                    self.last.extend_from_slice(&chunk[..plain.min(room)]);
                    self.keep(&chunk[..plain]);
                    chunk = &chunk[plain..];
                    continue;
                }
                if self.escaped {
                    self.escaped = false;
                } else if b == b'\\' {
                    self.escaped = true;
                } else {
                    self.in_string = false;
                }
                self.keep(&[b]);
            } else {
                match b {
                    b'"' => {
                        self.in_string = true;
                        self.last.clear();
                        self.array_follows = false;
                        self.keep(&[b]);
                    }
                    b'{' | b'[' => {
                        self.depth += 1;
                        // The array's own bracket stays with the rest, to keep it valid.
                        self.keep(&[b]);
                        if b == b'[' && self.array_follows && !self.found {
                            self.array = Some(self.depth);
                            self.found = true;
                        }
                        self.array_follows = false;
                    }
                    b'}' | b']' => {
                        if self.array == Some(self.depth) {
                            self.array = None;
                        }
                        let in_element = self.in_element();
                        self.keep(&[b]);
                        self.depth = self.depth.checked_sub(1)?;
                        if in_element && !self.in_element() {
                            let next = self.slots.spare.pop().unwrap_or_default();
                            self.slots
                                .push(std::mem::replace(&mut self.element, next))?;
                        }
                    }
                    b':' => {
                        self.array_follows = self.last == KEY;
                        self.keep(&[b]);
                    }
                    _ => self.keep(&[b]),
                }
            }
            chunk = &chunk[1..];
        }
        Some(())
    }
}

/// Returns None for other versions and for anything unexpected.
pub(super) fn parse(compressed: &[u8]) -> Option<EngineSnapshot> {
    let versions = semver::VersionReq::parse(">=0.15.0").ok()?;
    let mut reader = MultiGzDecoder::new(compressed);
    let mut chunk = vec![0; 256 << 10];
    let mut splitter = Splitter::default();
    let mut first = true;
    loop {
        let n = reader.read(&mut chunk).ok()?;
        if n == 0 {
            break;
        }
        // Do not read all of an older file twice.
        if std::mem::take(&mut first)
            && let Some(version) = std::str::from_utf8(&chunk[..n.min(64)])
                .ok()
                .and_then(|start| start.strip_prefix(r#"{"version":""#))
                .and_then(|rest| semver::Version::parse(rest.split('"').next()?).ok())
            && !versions.matches(&version)
        {
            return None;
        }
        splitter.feed(&chunk[..n])?;
    }
    splitter.slots.parse()?;
    if !splitter.found {
        return None;
    }

    let wrapper: Wrapper = serde_json::from_slice(&splitter.rest).ok()?;
    if !versions.matches(&wrapper.version) {
        return None;
    }
    let snapshot = wrapper.data.engine_snapshot;
    let defaults = EngineSnapshot::default();

    Some(EngineSnapshot {
        document: snapshot.document.unwrap_or(defaults.document),
        camera: snapshot.camera.unwrap_or(defaults.camera),
        stroke_components: Arc::new(into_map(splitter.slots.parsed)?),
        chrono_components: snapshot.chrono_components,
        chrono_counter: snapshot.chrono_counter,
    })
}

/// A map with the keys that the strokes were saved with.
fn into_map(slots: Vec<(Option<Arc<Stroke>>, u32)>) -> Option<SlotMap<StrokeKey, Arc<Stroke>>> {
    // A map can only be filled with chosen keys by deserializing it. Do that with cheap
    // placeholders and put the strokes in afterwards.
    let placeholder = serde_json::to_string(&Stroke::TextStroke(TextStroke::default())).ok()?;
    let mut skeleton = String::from("[");
    for (i, (stroke, version)) in slots.iter().enumerate() {
        let value = stroke.as_ref().map_or("null", |_| &placeholder);
        let separator = if i == 0 { "" } else { "," };
        write!(
            skeleton,
            r#"{separator}{{"value":{value},"version":{version}}}"#
        )
        .ok()?;
    }
    skeleton.push(']');

    let strokes = slots
        .into_iter()
        .filter_map(|(stroke, _)| stroke)
        .collect::<Vec<_>>();
    let mut map: SlotMap<StrokeKey, Arc<Stroke>> = serde_json::from_str(&skeleton).ok()?;
    if map.len() != strokes.len() {
        return None;
    }
    for (value, stroke) in map.values_mut().zip(strokes) {
        *value = stroke;
    }
    Some(map)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_same_as_the_path_through_json_values() {
        let file = include_bytes!("../../../../../misc/file-tests/v0-15-0-test.rnote");
        let streamed = parse(file).expect("not read in pieces");
        let json = super::super::decompress_from_gzip(file).unwrap();
        let whole = super::super::load_from_json(&json).unwrap();
        let whole: EngineSnapshot = ijson::from_value(&whole.engine_snapshot).unwrap();
        assert!(!whole.stroke_components.is_empty());
        assert_eq!(
            serde_json::to_value(&streamed).unwrap(),
            serde_json::to_value(&whole).unwrap()
        );
    }

    #[test]
    fn splits_at_any_boundary() {
        let json = br#"{"a":"stroke_components","b":{"stroke_components":[{"value":{"t":"}]\"{"},"version":1},{"value":null,"version":2}],"c":[1]}}"#;
        for piece in [1, 3, 7, json.len()] {
            let mut splitter = Splitter::default();
            for chunk in json.chunks(piece) {
                splitter.feed(chunk).unwrap();
            }
            assert_eq!(splitter.slots.batch.len(), 2, "{piece}");
            assert_eq!(
                splitter.slots.batch[0],
                br#"{"value":{"t":"}]\"{"},"version":1}"#
            );
            assert_eq!(
                splitter.rest,
                br#"{"a":"stroke_components","b":{"stroke_components":[],"c":[1]}}"#
            );
        }
    }
}
