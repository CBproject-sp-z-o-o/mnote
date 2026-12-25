//! Reading files of the current version in pieces.
//!
//! The file is decompressed bit by bit and the strokes are parsed in batches as they come, so
//! that neither the whole JSON nor a copy of it is ever held in memory. With bitmap images it is
//! many times the size of the compressed file.
//!
//! This has to accept and return exactly what [super::load_plain] does. So it only takes the
//! elements of `data.engine_snapshot.stroke_components` out, and parses them and what is left the
//! same way. Whenever in doubt it returns nothing, and the file is read the plain way.

use super::{AsThroughValue, RnoteFileMaj0Min15, RnotefileWrapper};
use crate::engine::EngineSnapshot;
use crate::store::StrokeKey;
use crate::strokes::{Stroke, TextStroke};
use flate2::read::MultiGzDecoder;
use ijson::IValue;
use rayon::iter::{IntoParallelRefIterator, ParallelIterator};
use serde::{Deserialize, Serialize};
use slotmap::SlotMap;
use std::fmt::Write;
use std::io::Read;
use std::sync::Arc;

/// Strokes are parsed when this much of their JSON has been collected.
const BATCH_BYTES: usize = 32 << 20;
/// Deeper nesting is left to the plain path. The parser limits it to 128 for a whole document,
/// which parsing the strokes on their own would not notice. Real files are a dozen deep.
const MAX_DEPTH: usize = 100;
/// The keys which lead to the strokes.
const PATH: [&[u8]; 3] = [b"data", b"engine_snapshot", b"stroke_components"];
/// No key on the way there is longer.
const MAX_KEY: usize = 64;

/// A slot of a [SlotMap] as it is serialized.
#[derive(Serialize, Deserialize)]
struct Slot {
    value: Option<Stroke>,
    version: u32,
}

/// The way the plain path reads a slot. Slow, mostly for the many small strings of the keys.
fn through_value(json: &[u8]) -> Option<Slot> {
    let value: IValue = serde_json::from_slice(json).ok()?;
    ijson::from_value(&value).ok()
}

/// Reads a slot straight into its type, if it is written exactly as saving writes it. Then there
/// is nothing in it which the two ways could see differently: no unknown or repeated keys, and no
/// other spellings of values. Saved files are like that, and this is several times as fast.
fn canonical(json: &[u8]) -> Option<Slot> {
    /// Takes only the bytes that are expected.
    struct Same<'a>(&'a [u8]);

    impl std::io::Write for Same<'_> {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self
                .0
                .strip_prefix(buf)
                .ok_or(std::io::ErrorKind::InvalidData)?;
            Ok(buf.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let slot: Slot = serde_json::from_slice(json).ok()?;
    let mut same = Same(json);
    slot.serialize(&mut serde_json::Serializer::with_formatter(
        &mut same,
        AsThroughValue::default(),
    ))
    .ok()?;
    same.0.is_empty().then_some(slot)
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
                let slot = canonical(json).or_else(|| through_value(json))?;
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

/// What may come next between the elements of the strokes array.
#[derive(Clone, Copy, PartialEq)]
enum Next {
    FirstElement,
    CommaOrEnd,
    Element,
}

/// Takes the elements of the strokes array out of the JSON as it comes in. What is kept, the
/// parser checks. What is dropped is checked here: whitespace and the commas between elements.
#[derive(Default)]
struct Splitter {
    in_string: bool,
    escaped: bool,
    /// The open brackets.
    open: Vec<u8>,
    /// The start of the last string, and whether it is all of it and as written.
    last: Vec<u8>,
    last_inexact: bool,
    /// The last thing was a colon.
    after_colon: bool,
    /// The current keys of the outermost objects, and all keys that they had.
    keys: [Vec<u8>; 3],
    seen: [Vec<Vec<u8>>; 3],
    /// Set while in the strokes array.
    array: Option<Next>,
    found: bool,
    /// Everything but the elements.
    rest: Vec<u8>,
    element: Vec<u8>,
    elements: usize,
    slots: Slots,
}

impl Splitter {
    /// The depth of the strokes array: the root and the objects along [PATH].
    const ARRAY_DEPTH: usize = PATH.len() + 1;

    fn in_element(&self) -> bool {
        self.array.is_some() && self.open.len() > Self::ARRAY_DEPTH
    }

    fn keep(&mut self, bytes: &[u8]) {
        if self.in_element() {
            self.element.extend_from_slice(bytes);
        } else {
            self.rest.extend_from_slice(bytes);
        }
    }

    /// Note a key of one of the outermost objects. None if it cannot be told apart from others
    /// by its bytes, or if it was there before.
    fn key(&mut self) -> Option<()> {
        let level = self.open.len().checked_sub(1)?;
        if level < self.keys.len() && self.open[level] == b'{' {
            if self.last_inexact || self.seen[level].contains(&self.last) {
                return None;
            }
            self.seen[level].push(self.last.clone());
            self.keys[level].clone_from(&self.last);
        }
        Some(())
    }

    /// A byte between the elements of the strokes array.
    fn between(&mut self, b: u8, next: Next) -> Option<()> {
        match b {
            b' ' | b'\t' | b'\n' | b'\r' => {}
            b',' if next == Next::CommaOrEnd => self.array = Some(Next::Element),
            b'{' if next != Next::CommaOrEnd => {
                self.open.push(b);
                self.element.push(b);
                self.array = Some(Next::CommaOrEnd);
            }
            b']' if next == Next::CommaOrEnd => {
                // Without its elements the array still has to hold the empty first slot.
                self.rest
                    .extend_from_slice(br#"{"value":null,"version":0}]"#);
                self.open.pop();
                self.array = None;
            }
            _ => return None,
        }
        Some(())
    }

    fn structure(&mut self, b: u8) -> Option<()> {
        if let Some(next) = self.array
            && !self.in_element()
        {
            return self.between(b, next);
        }
        let after_colon = std::mem::take(&mut self.after_colon);
        match b {
            b'"' => {
                self.in_string = true;
                self.last.clear();
                self.last_inexact = false;
                self.keep(&[b]);
            }
            b'{' | b'[' => {
                let strokes = b == b'['
                    && after_colon
                    && self.array.is_none()
                    && self.open == b"{{{"
                    && self
                        .keys
                        .iter()
                        .zip(PATH)
                        .all(|(key, on_path)| key == on_path);
                self.keep(&[b]);
                self.open.push(b);
                if self.open.len() > MAX_DEPTH {
                    return None;
                }
                if let Some(seen) = self.seen.get_mut(self.open.len() - 1) {
                    seen.clear();
                }
                if strokes {
                    if std::mem::replace(&mut self.found, true) {
                        return None;
                    }
                    self.array = Some(Next::FirstElement);
                }
            }
            b'}' | b']' => {
                let in_element = self.in_element();
                self.keep(&[b]);
                let opened = self.open.pop()?;
                if opened != if b == b'}' { b'{' } else { b'[' } {
                    return None;
                }
                if in_element && !self.in_element() {
                    self.elements += 1;
                    let next = self.slots.spare.pop().unwrap_or_default();
                    self.slots
                        .push(std::mem::replace(&mut self.element, next))?;
                }
            }
            b':' => {
                self.key()?;
                self.after_colon = true;
                self.keep(&[b]);
            }
            b' ' | b'\t' | b'\n' | b'\r' => {
                self.after_colon = after_colon;
                self.keep(&[b]);
            }
            _ => self.keep(&[b]),
        }
        Some(())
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
                    let room = MAX_KEY - self.last.len();
                    self.last.extend_from_slice(&chunk[..plain.min(room)]);
                    self.last_inexact |= plain > room;
                    self.keep(&chunk[..plain]);
                    chunk = &chunk[plain..];
                    continue;
                }
                if self.escaped {
                    self.escaped = false;
                } else if b == b'\\' {
                    self.escaped = true;
                    self.last_inexact = true;
                } else {
                    self.in_string = false;
                }
                self.keep(&[b]);
            } else {
                self.structure(b)?;
            }
            chunk = &chunk[1..];
        }
        Some(())
    }
}

/// Returns None for other versions and whenever the plain path should decide.
pub(super) fn parse(compressed: &[u8]) -> Option<EngineSnapshot> {
    // As the plain path does, which needs the size at the end.
    compressed.len().checked_sub(4)?;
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
    if !splitter.found || splitter.slots.parsed.len() != splitter.elements {
        return None;
    }

    let wrapper: RnotefileWrapper = serde_json::from_slice(&splitter.rest).ok()?;
    if !versions.matches(&wrapper.version) {
        return None;
    }
    let file: RnoteFileMaj0Min15 = ijson::from_value(&wrapper.data).ok()?;
    let mut snapshot: EngineSnapshot = ijson::from_value(&file.engine_snapshot).ok()?;
    snapshot.stroke_components = Arc::new(into_map(splitter.slots.parsed)?);
    Some(snapshot)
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

    fn gzip(data: &[u8]) -> Vec<u8> {
        super::super::compress_to_gzip(data).unwrap()
    }

    /// The snapshot as JSON, to compare.
    fn value(snapshot: &EngineSnapshot) -> serde_json::Value {
        serde_json::to_value(snapshot).unwrap()
    }

    /// Whether the document is read in pieces. If it is, the other path must agree.
    fn check(json: &[u8]) -> bool {
        let file = gzip(json);
        let Some(streamed) = parse(&file) else {
            return false;
        };
        let text = String::from_utf8_lossy(json);
        let plain = super::super::load_plain(&file)
            .unwrap_or_else(|e| panic!("only read in pieces ({e:#}): {text}"));
        assert_eq!(value(&streamed), value(&plain), "read differently: {text}");
        true
    }

    /// A few strokes of the test file as saving writes them, and the rest of its snapshot.
    fn small_document() -> (String, String) {
        let file = include_bytes!("../../../../../misc/file-tests/v0-15-0-test.rnote");
        let loaded = super::super::load_plain(file).unwrap();
        let saved = super::super::save_engine_snapshot(&loaded).unwrap();
        let json = super::super::decompress_from_gzip(&saved).unwrap();
        let mut splitter = Splitter::default();
        splitter.feed(&json).unwrap();
        let small = splitter
            .slots
            .batch
            .iter()
            .filter(|s| s.len() < 2000 && !s.starts_with(br#"{"value":null"#))
            .take(3)
            .map(|s| {
                assert!(canonical(s).is_some(), "saved strokes are read directly");
                std::str::from_utf8(s).unwrap()
            })
            .collect::<Vec<_>>();
        assert_eq!(small.len(), 3);
        let slots = format!(
            r#"[{{"value":null,"version":0}},{},{{"value":null,"version":2}}]"#,
            small.join(",")
        );
        let json: serde_json::Value = serde_json::from_slice(&json).unwrap();
        let mut snapshot = json["data"]["engine_snapshot"].clone();
        snapshot
            .as_object_mut()
            .unwrap()
            .remove("stroke_components");
        // The empty first slot.
        snapshot["chrono_components"] = serde_json::json!([{"value": null, "version": 0}]);
        let rest = snapshot.to_string();
        (slots, rest[1..rest.len() - 1].to_string())
    }

    fn document(data: &str) -> String {
        format!(r#"{{"version":"0.15.0","data":{data}}}"#)
    }

    #[test]
    fn crafted_documents() {
        let (slots, rest) = small_document();
        let key = "\"stroke_components\"";
        let inner = &slots[1..slots.len() - 1];
        let first = &inner[..inner.find(r#",{"value""#).unwrap()];
        let plain_doc = document(&format!(
            r#"{{"engine_snapshot":{{{key}:{slots},{rest}}}}}"#
        ));
        assert!(check(plain_doc.as_bytes()), "a valid document is not read");
        let engine = |body: String| document(&format!(r#"{{"engine_snapshot":{{{body}}}}}"#));
        let array = |a: String| engine(format!("{key}:{a},{rest}"));
        let cases = [
            engine(format!("{key}:[],{key}:{slots},{rest}")),
            engine(format!("{key}:{slots},{key}:[],{rest}")),
            engine(format!("{key}:[{first}],{rest},{key}:{slots}")),
            engine(format!(r#""earlier":{{{key}:[]}},{key}:{slots},{rest}"#)),
            engine(format!(r#""earlier":{{{key}:{slots}}},{rest}"#)),
            document(&format!(
                r#"{{"other":{{{key}:[]}},"engine_snapshot":{{{key}:{slots},{rest}}}}}"#
            )),
            document(&format!(
                r#"{{"engine_snapshot":{{{key}:{slots},{rest}}},"engine_snapshot":{{{rest}}}}}"#
            )),
            document(&format!(
                r#"{{"engine_snapshot":{{{rest}}},"engine_snapshot":{{{key}:{slots},{rest}}}}}"#
            )),
            engine(format!(
                r#""stroke\u005fcomponents":[],{key}:{slots},{rest}"#
            )),
            array(format!("[{inner},]")),
            array(format!("[,{inner}]")),
            array(format!("[{inner} 1]")),
            array(format!("[{inner},1]")),
            array(format!("[x{inner}]")),
            array(format!("[{inner}x]")),
            array(format!("[{inner}{first}]")),
            array(format!("[{inner},,{first}]")),
            array(format!("[{inner},null]")),
            array(format!(r#"[{inner},"a"]"#)),
            array(format!("[{inner},[null,2]]")),
            array("[]".to_string()),
            array(format!(
                r#"[{inner},{{"value":null,"version":2,"extra":1e999}}]"#
            )),
            array(format!(
                r#"[{inner},{{"value":null,"version":2,"version":4}}]"#
            )),
            array(format!(
                r#"[{inner},{{"value":null,"version":2,"extra":{}{}}}]"#,
                "[".repeat(123),
                "]".repeat(123)
            )),
        ];
        for case in &cases {
            check(case.as_bytes());
        }
        let mut invalid_utf8 = array(format!(
            r##"[{inner},{{"value":null,"version":2,"extra":"#"}}]"##
        ))
        .into_bytes();
        let at = invalid_utf8.iter().position(|b| *b == b'#').unwrap();
        invalid_utf8[at] = 0xff;
        check(&invalid_utf8);
    }

    #[test]
    fn mutated_strokes_read_directly() {
        use rand::{RngExt, SeedableRng};
        let (slots, _) = small_document();
        let mut splitter = Splitter::default();
        splitter
            .feed(
                format!(r#"{{"data":{{"engine_snapshot":{{"stroke_components":{slots}}}}}}}"#)
                    .as_bytes(),
            )
            .unwrap();
        const BYTES: &[u8] = b"{}[],:\"\\ 0123456789.-eE+a";
        let mut rng = rand_pcg::Pcg64::seed_from_u64(0x736c6f74);
        let mut direct = 0;
        for stroke in &splitter.slots.batch[1..4] {
            for _ in 0..5000 {
                let mut json = stroke.clone();
                let at = rng.random_range(0..json.len());
                let byte = BYTES[rng.random_range(0..BYTES.len())];
                match rng.random_range(0..3) {
                    0 => json[at] = byte,
                    1 => json.insert(at, byte),
                    _ => drop(json.remove(at)),
                }
                if let Some(slot) = canonical(&json) {
                    let plain = through_value(&json).expect("only read directly");
                    assert_eq!(slot.version, plain.version);
                    assert_eq!(
                        serde_json::to_value(&slot.value).unwrap(),
                        serde_json::to_value(&plain.value).unwrap(),
                        "{}",
                        String::from_utf8_lossy(&json)
                    );
                    direct += 1;
                }
            }
        }
        assert!(direct > 100, "{direct} read directly");
    }

    #[test]
    fn mutated_documents() {
        use rand::{RngExt, SeedableRng};
        let (slots, rest) = small_document();
        let original = document(&format!(
            r#"{{"engine_snapshot":{{"stroke_components":{slots},{rest}}}}}"#
        ))
        .into_bytes();
        const BYTES: &[u8] = b"{}[],:\"\\ 0123456789.-eEnulxa\n\xff";
        let mut rng = rand_pcg::Pcg64::seed_from_u64(0x6d6e6f7465);
        let mut accepted = 0;
        for _ in 0..6000 {
            let mut json = original.clone();
            for _ in 0..rng.random_range(1..=3) {
                let at = rng.random_range(0..json.len());
                let byte = BYTES[rng.random_range(0..BYTES.len())];
                match rng.random_range(0..6) {
                    0 => json[at] = byte,
                    1 => json.insert(at, byte),
                    2 => {
                        let end = json.len().min(at + rng.random_range(1..40));
                        json.drain(at..end);
                    }
                    // Copy or move from one comma or bracket to another, which duplicates and
                    // moves keys and elements.
                    kind => {
                        let marks: Vec<usize> = (0..json.len())
                            .filter(|i| b",{}[]".contains(&json[*i]))
                            .collect();
                        let mut pick = || marks[rng.random_range(0..marks.len())];
                        let (mut a, mut b, to) = (pick(), pick(), pick());
                        if a > b {
                            std::mem::swap(&mut a, &mut b);
                        }
                        let piece = json[a..b].to_vec();
                        if kind == 3 && (to <= a || to >= b) {
                            json.drain(a..b);
                            let to = if to >= b { to - (b - a) } else { to };
                            json.splice(to..to, piece);
                        } else {
                            json.splice(to..to, piece);
                        }
                        json.truncate(4 * original.len());
                    }
                }
                if json.is_empty() {
                    json.push(b'{');
                }
            }
            accepted += usize::from(check(&json));
        }
        assert!(
            accepted > 100,
            "{accepted} of the mutated documents read in pieces"
        );
    }

    #[test]
    fn splits_at_any_boundary() {
        let json = br#"{"a":"data","data":{"engine_snapshot":{"b":{"stroke_components":[1]},"stroke_components": [ {"value":{"t":"}]\"{"},"version":1} , {"value":null,"version":2}],"c":[1]}}}"#;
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
                br#"{"a":"data","data":{"engine_snapshot":{"b":{"stroke_components":[1]},"stroke_components": [{"value":null,"version":0}],"c":[1]}}}"#
            );
        }
    }
}
