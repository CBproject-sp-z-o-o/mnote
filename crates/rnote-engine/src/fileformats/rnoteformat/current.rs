//! Reading files of the current version without the detour through JSON values.

use crate::engine::EngineSnapshot;
use crate::store::{ChronoComponent, StrokeKey};
use crate::strokes::{Stroke, TextStroke};
use crate::{Camera, Document};
use rayon::iter::{IntoParallelRefIterator, ParallelIterator};
use serde::Deserialize;
use serde_json::value::RawValue;
use slotmap::{SecondaryMap, SlotMap};
use std::fmt::Write;
use std::sync::Arc;

#[derive(Deserialize)]
struct Wrapper<'a> {
    version: semver::Version,
    #[serde(borrow)]
    data: Data<'a>,
}

#[derive(Deserialize)]
struct Data<'a> {
    #[serde(borrow)]
    engine_snapshot: Snapshot<'a>,
}

/// [EngineSnapshot], with the strokes not parsed yet.
#[derive(Deserialize)]
struct Snapshot<'a> {
    document: Option<Document>,
    camera: Option<Camera>,
    #[serde(borrow)]
    stroke_components: Vec<Slot<'a>>,
    chrono_components: Arc<SecondaryMap<StrokeKey, Arc<ChronoComponent>>>,
    chrono_counter: u32,
}

/// A slot of a [SlotMap] as it is serialized.
#[derive(Deserialize)]
struct Slot<'a> {
    #[serde(borrow)]
    value: Option<&'a RawValue>,
    version: u32,
}

/// Returns None for other versions and for anything unexpected.
pub(super) fn parse(json: &[u8]) -> Option<EngineSnapshot> {
    let wrapper: Wrapper = serde_json::from_slice(json).ok()?;
    if !semver::VersionReq::parse(">=0.15.0")
        .ok()?
        .matches(&wrapper.version)
    {
        return None;
    }
    let snapshot = wrapper.data.engine_snapshot;
    let defaults = EngineSnapshot::default();

    Some(EngineSnapshot {
        document: snapshot.document.unwrap_or(defaults.document),
        camera: snapshot.camera.unwrap_or(defaults.camera),
        stroke_components: Arc::new(parse_strokes(&snapshot.stroke_components)?),
        chrono_components: snapshot.chrono_components,
        chrono_counter: snapshot.chrono_counter,
    })
}

/// Parses the strokes in parallel into a map with the keys that they were saved with.
fn parse_strokes(slots: &[Slot]) -> Option<SlotMap<StrokeKey, Arc<Stroke>>> {
    let strokes = slots
        .par_iter()
        .filter_map(|slot| slot.value)
        .map(|value| serde_json::from_str::<Stroke>(value.get()).map(Arc::new))
        .collect::<Result<Vec<_>, _>>()
        .ok()?;

    // A map can only be filled with chosen keys by deserializing it. Do that with cheap
    // placeholders and put the strokes in afterwards.
    let placeholder = serde_json::to_string(&Stroke::TextStroke(TextStroke::default())).ok()?;
    let mut skeleton = String::from("[");
    for (i, slot) in slots.iter().enumerate() {
        let value = slot.value.map_or("null", |_| &placeholder);
        let separator = if i == 0 { "" } else { "," };
        write!(
            skeleton,
            r#"{separator}{{"value":{value},"version":{}}}"#,
            slot.version
        )
        .ok()?;
    }
    skeleton.push(']');

    let mut map: SlotMap<StrokeKey, Arc<Stroke>> = serde_json::from_str(&skeleton).ok()?;
    if map.len() != strokes.len() {
        return None;
    }
    for (value, stroke) in map.values_mut().zip(strokes) {
        *value = stroke;
    }
    Some(map)
}
