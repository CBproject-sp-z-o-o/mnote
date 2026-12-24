//! Loading and saving Rnote's `.rnote` file format
//!
//! Older formats can be added, with the naming scheme `RnoteFileMaj<X>Min<Y>`,
//! where X: semver major, Y: semver minor version.
//!
//! Then [TryFrom] can be implemented to allow conversions and chaining from older to newer versions.

// Modules
mod current;
pub(crate) mod maj0min13;
pub(crate) mod maj0min15;
pub(crate) mod maj0min5patch8;
pub(crate) mod maj0min5patch9;
pub(crate) mod maj0min6;
pub(crate) mod maj0min9;

// Imports
use self::maj0min5patch8::RnoteFileMaj0Min5Patch8;
use self::maj0min5patch9::RnoteFileMaj0Min5Patch9;
use self::maj0min6::RnoteFileMaj0Min6;
use self::maj0min9::RnoteFileMaj0Min9;
use self::maj0min13::RnoteFileMaj0Min13;
use self::maj0min15::RnoteFileMaj0Min15;

use super::{FileFormatLoader, FileFormatSaver};
use crate::engine::EngineSnapshot;
use anyhow::Context;
use serde::{Deserialize, Serialize};
use std::io::{BufWriter, Read, Write};
use tracing::debug;
use tracing::warn;

/// Compress bytes with gzip.
fn compress_to_gzip(to_compress: &[u8]) -> Result<Vec<u8>, anyhow::Error> {
    let mut encoder = flate2::write::GzEncoder::new(Vec::<u8>::new(), flate2::Compression::new(5));
    encoder.write_all(to_compress)?;
    Ok(encoder.finish()?)
}

/// The most memory reserved up front on the word of the gzip size trailer.
const PREALLOC_MAX: usize = 64 << 20;

/// Decompress from gzip.
fn decompress_from_gzip(compressed: &[u8]) -> Result<Vec<u8>, anyhow::Error> {
    // Optimization for the gzip format, defined by RFC 1952
    // capacity of the vector defined by the size of the uncompressed data
    // given in little endian format, by the last 4 bytes of "compressed"
    //
    //   ISIZE (Input SIZE)
    //     This contains the size of the original (uncompressed) input data modulo 2^32.
    let mut bytes: Vec<u8> = {
        let mut decompressed_size: [u8; 4] = [0; 4];
        let idx_start = compressed
            .len()
            .checked_sub(4)
            // only happens if the file has less than 4 bytes
            .ok_or_else(|| {
                anyhow::anyhow!("Invalid file")
                    .context("Failed to get the size of the decompressed data")
            })?;
        decompressed_size.copy_from_slice(&compressed[idx_start..]);
        // u32 -> usize to avoid issues on 32-bit architectures
        // also more reasonable since the uncompressed size is given by 4 bytes
        // The trailer is not verified yet, a damaged file can claim up to 4 GiB.
        Vec::with_capacity((u32::from_le_bytes(decompressed_size) as usize).min(PREALLOC_MAX))
    };

    let mut decoder = flate2::read::MultiGzDecoder::new(compressed);
    decoder.read_to_end(&mut bytes)?;
    Ok(bytes)
}

/// The rnote file wrapper.
///
/// Used to extract and match the version up front, before deserializing the data.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename = "rnotefile_wrapper")]
struct RnotefileWrapper {
    #[serde(rename = "version")]
    version: semver::Version,
    #[serde(rename = "data")]
    data: ijson::IValue,
}

/// The Rnote file in the newest format version.
///
/// This struct exists to allow for upgrading older versions before loading the file in.
pub type RnoteFile = RnoteFileMaj0Min15;

impl RnoteFile {
    pub const SEMVER: &'static str = crate::utils::crate_version();
}

/// The bytes of a `.rnote` file of the current version holding the snapshot.
///
/// Writes the same JSON as [RnoteFile::save_as_bytes], without first building it as a JSON value,
/// which takes half of the time of saving a large document. It is compressed while it is being
/// written, on a second thread, so that it is never in memory as a whole.
pub(crate) fn save_engine_snapshot(snapshot: &EngineSnapshot) -> anyhow::Result<Vec<u8>> {
    #[derive(Serialize)]
    struct Wrapper<'a> {
        version: semver::Version,
        data: Data<'a>,
    }
    #[derive(Serialize)]
    struct Data<'a> {
        engine_snapshot: &'a EngineSnapshot,
    }

    let wrapper = Wrapper {
        version: semver::Version::parse(RnoteFile::SEMVER).unwrap(),
        data: Data {
            engine_snapshot: snapshot,
        },
    };
    // Bounded, so that the chunks do not pile up when compressing is the slower of the two.
    let (sender, receiver) = std::sync::mpsc::sync_channel::<Vec<u8>>(4);

    std::thread::scope(|scope| {
        let compressor = std::thread::Builder::new()
            .name("rnote-compress".into())
            .spawn_scoped(scope, move || -> std::io::Result<Vec<u8>> {
                let mut encoder =
                    flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::new(5));
                for chunk in receiver {
                    encoder.write_all(&chunk)?;
                }
                encoder.finish()
            })?;

        let mut writer = BufWriter::with_capacity(SAVE_CHUNK, ChannelWriter(sender));
        let serialized = wrapper
            .serialize(&mut serde_json::Serializer::with_formatter(
                &mut writer,
                AsThroughValue::default(),
            ))
            .and_then(|()| writer.flush().map_err(serde_json::Error::io));
        // Closes the channel, which ends the compressor.
        drop(writer);
        let compressed = compressor
            .join()
            .map_err(|_| anyhow::anyhow!("compressing panicked."))?;
        serialized.context("Serializing RnoteFileWrapper failed.")?;
        compressed.context("compressing bytes failed.")
    })
}

/// The fields of a snapshot which may be `null`. Every other `null` stands for a number.
/// `value` is that of a slot without a stroke.
const NULLABLE: [&str; 5] = ["fill_color", "max_width", "seed", "stroke_color", "value"];

/// Writes numbers as they come out after going through an [ijson::IValue]: the sign of zero is
/// lost there, and `f32`s become `f64`s.
///
/// serde_json writes numbers which are not finite as `null`, and such a file cannot be opened
/// again. Zero is written for them.
#[derive(Default)]
struct AsThroughValue {
    in_key: bool,
    nullable: bool,
}

impl serde_json::ser::Formatter for AsThroughValue {
    fn begin_object_key<W: ?Sized + Write>(
        &mut self,
        writer: &mut W,
        first: bool,
    ) -> std::io::Result<()> {
        self.in_key = true;
        serde_json::ser::CompactFormatter.begin_object_key(writer, first)
    }

    fn end_object_key<W: ?Sized + Write>(&mut self, _writer: &mut W) -> std::io::Result<()> {
        self.in_key = false;
        Ok(())
    }

    fn write_string_fragment<W: ?Sized + Write>(
        &mut self,
        writer: &mut W,
        fragment: &str,
    ) -> std::io::Result<()> {
        if self.in_key {
            self.nullable = NULLABLE.contains(&fragment);
        }
        writer.write_all(fragment.as_bytes())
    }

    fn write_null<W: ?Sized + Write>(&mut self, writer: &mut W) -> std::io::Result<()> {
        writer.write_all(if self.nullable { b"null" } else { b"0.0" })
    }

    fn write_f32<W: ?Sized + Write>(&mut self, writer: &mut W, value: f32) -> std::io::Result<()> {
        self.write_f64(writer, value.into())
    }

    fn write_f64<W: ?Sized + Write>(&mut self, writer: &mut W, value: f64) -> std::io::Result<()> {
        let value = if value == 0.0 { 0.0 } else { value };
        serde_json::ser::CompactFormatter.write_f64(writer, value)
    }
}

/// The size of the chunks handed to the compressor.
const SAVE_CHUNK: usize = 256 << 10;

struct ChannelWriter(std::sync::mpsc::SyncSender<Vec<u8>>);

impl Write for ChannelWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0
            .send(buf.to_vec())
            .map_err(|_| std::io::ErrorKind::BrokenPipe)?;
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Loads the engine snapshot of a `.rnote` file.
///
/// Files of the current version are read straight into the engine types, the strokes in parallel.
/// Everything else goes through JSON values, where older versions are converted.
pub(crate) fn load_engine_snapshot(bytes: &[u8]) -> anyhow::Result<EngineSnapshot> {
    if let Some(snapshot) = current::parse(bytes) {
        return Ok(snapshot);
    }
    load_plain(bytes)
}

/// The path through JSON values, which reads every version. [current::parse] has to accept and
/// return exactly what this does, or nothing.
fn load_plain(bytes: &[u8]) -> anyhow::Result<EngineSnapshot> {
    let json = decompress_from_gzip(bytes).context("decompressing bytes failed.")?;
    let mut rnote_file = load_from_json(&json).context("loading RnoteFile from bytes failed.")?;
    let snapshot: EngineSnapshot = match ijson::from_value(&rnote_file.engine_snapshot) {
        Ok(snapshot) => snapshot,
        Err(e) => {
            // Earlier versions saved numbers which are not finite as `null`.
            // Only the geometry of strokes and the view, where a wrong value shows up and does
            // no harm.
            let repaired = ["stroke_components", "camera"]
                .into_iter()
                .filter_map(|key| {
                    let value = rnote_file.engine_snapshot.get_mut(key)?;
                    Some(repair_numbers(value, key))
                })
                .sum::<usize>();
            if repaired == 0 {
                return Err(e.into());
            }
            warn!("The file holds {repaired} values which are no numbers, they were replaced.");
            let mut snapshot: EngineSnapshot = ijson::from_value(&rnote_file.engine_snapshot)?;
            snapshot.repaired_numbers = repaired;
            snapshot
        }
    };
    check_stroke_count(&rnote_file.engine_snapshot, &snapshot)?;
    Ok(snapshot)
}

/// Replace the `null`s standing for numbers, returning how many. `key` is the field holding
/// `value`.
fn repair_numbers(value: &mut ijson::IValue, key: &str) -> usize {
    if value.is_null() {
        if NULLABLE.contains(&key) {
            return 0;
        }
        *value = match key {
            "pressure" => ijson::IValue::from(0.5),
            _ => ijson::IValue::from(0),
        };
        1
    } else if let Some(array) = value.as_array_mut() {
        array.iter_mut().map(|v| repair_numbers(v, key)).sum()
    } else if let Some(object) = value.as_object_mut() {
        object
            .iter_mut()
            .map(|(k, v)| repair_numbers(v, k.as_str()))
            .sum()
    } else {
        0
    }
}

/// Losing strokes when loading would lose them for good with the next save.
fn check_stroke_count(json: &ijson::IValue, snapshot: &EngineSnapshot) -> anyhow::Result<()> {
    let in_file = json
        .get("stroke_components")
        .and_then(|slots| slots.as_array())
        .map_or(0, |slots| {
            slots
                .iter()
                .filter(|slot| {
                    // A slot is an object, or an array of value and version.
                    let value = slot.get("value").or_else(|| slot.as_array()?.first());
                    value.is_some_and(|value| !value.is_null())
                })
                .count()
        });
    anyhow::ensure!(
        snapshot.stroke_components.len() == in_file,
        "the file holds {in_file} strokes, but {} were loaded",
        snapshot.stroke_components.len()
    );
    Ok(())
}

fn load_from_json(json: &[u8]) -> anyhow::Result<RnoteFile> {
    let wrapper = serde_json::from_slice::<RnotefileWrapper>(json)
        .context("deserializing RnotefileWrapper from bytes failed.")?;
    debug!("loading rnote file v'{}'", wrapper.version);

    // Conversions for older file format versions happen here
    if semver::VersionReq::parse(">=0.15.0")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min15>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min15 failed.")
    } else if semver::VersionReq::parse(">=0.13.0")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min13>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min13 failed.")
            .and_then(RnoteFileMaj0Min15::try_from)
            .context("converting RnoteFileMaj0Min13 to newest file version failed.")
    } else if semver::VersionReq::parse(">=0.9.0")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min9>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min9 failed.")
            .and_then(RnoteFileMaj0Min13::try_from)
            .and_then(RnoteFileMaj0Min15::try_from)
            .context("converting RnoteFileMaj0Min9 to newest file version failed.")
    } else if semver::VersionReq::parse(">=0.5.10")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min6>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min6 failed.")
            .and_then(RnoteFileMaj0Min9::try_from)
            .and_then(RnoteFileMaj0Min13::try_from)
            .and_then(RnoteFileMaj0Min15::try_from)
            .context("converting RnoteFileMaj0Min6 to newest file version failed.")
    } else if semver::VersionReq::parse(">=0.5.9")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min5Patch9>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min5Patch9 failed.")
            .and_then(RnoteFileMaj0Min6::try_from)
            .and_then(RnoteFileMaj0Min9::try_from)
            .and_then(RnoteFileMaj0Min13::try_from)
            .and_then(RnoteFileMaj0Min15::try_from)
            .context("converting RnoteFileMaj0Min5Patch9 to newest file version failed.")
    } else if semver::VersionReq::parse(">=0.5.0")
        .unwrap()
        .matches(&wrapper.version)
    {
        ijson::from_value::<RnoteFileMaj0Min5Patch8>(&wrapper.data)
            .context("deserializing RnoteFileMaj0Min5Patch8 failed")
            .and_then(RnoteFileMaj0Min5Patch9::try_from)
            .and_then(RnoteFileMaj0Min6::try_from)
            .and_then(RnoteFileMaj0Min9::try_from)
            .and_then(RnoteFileMaj0Min13::try_from)
            .and_then(RnoteFileMaj0Min15::try_from)
            .context("converting RnoteFileMaj0Min5Patch8 to newest file version failed.")
    } else {
        Err(anyhow::anyhow!(
            "failed to load rnote file from bytes, unsupported version: {}.",
            wrapper.version
        ))
    }
}

impl FileFormatLoader for RnoteFile {
    fn load_from_bytes(bytes: &[u8]) -> anyhow::Result<Self> {
        load_from_json(&decompress_from_gzip(bytes).context("decompressing bytes failed.")?)
    }
}

impl FileFormatSaver for RnoteFile {
    fn save_as_bytes(&self, _file_name: &str) -> anyhow::Result<Vec<u8>> {
        let wrapper = RnotefileWrapper {
            version: semver::Version::parse(Self::SEMVER).unwrap(),
            data: ijson::to_value(self).context("converting RnoteFile to JSON value failed.")?,
        };
        let compressed = compress_to_gzip(
            &serde_json::to_vec(&wrapper).context("Serializing RnoteFileWrapper failed.")?,
        )
        .context("compressing bytes failed.")?;

        Ok(compressed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Upstream saves through a JSON value, the files have to hold the same bytes.
    fn assert_saved_as_through_a_value(snapshot: &EngineSnapshot) {
        let through_value = RnoteFile {
            engine_snapshot: ijson::to_value(snapshot).unwrap(),
        }
        .save_as_bytes("")
        .unwrap();
        let direct = save_engine_snapshot(snapshot).unwrap();
        let (through_value, direct) = (
            decompress_from_gzip(&through_value).unwrap(),
            decompress_from_gzip(&direct).unwrap(),
        );
        let differs = through_value.iter().zip(&direct).position(|(a, b)| a != b);
        if let Some(at) = differs {
            let context = |bytes: &[u8]| {
                String::from_utf8_lossy(&bytes[at.saturating_sub(60)..(at + 40).min(bytes.len())])
                    .into_owned()
            };
            panic!("{}\n{}", context(&through_value), context(&direct));
        }
        assert_eq!(through_value.len(), direct.len());
    }

    #[test]
    fn snapshots_are_saved_as_through_a_json_value() {
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../../misc/file-tests");
        let mut files = 0;
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.extension().is_some_and(|e| e == "rnote") {
                let snapshot = load_engine_snapshot(&std::fs::read(path).unwrap()).unwrap();
                assert_saved_as_through_a_value(&snapshot);
                files += 1;
            }
        }
        assert_eq!(files, 6);

        // Numbers that the two ways could write differently.
        for x in [
            -0.0,
            -0.0001,
            1.0,
            -3.0,
            0.1 + 0.2,
            1e-7,
            1e16,
            1e21,
            1.5e300,
            9_007_199_254_740_993.0,
            f64::MIN_POSITIVE,
        ] {
            let mut snapshot = EngineSnapshot::default();
            snapshot.document.x = x;
            snapshot.document.config.background.color.r = x;
            snapshot.chrono_counter = u32::MAX;
            assert_saved_as_through_a_value(&snapshot);
        }
    }

    #[test]
    fn saving_never_writes_a_file_which_does_not_open() {
        for x in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            let mut snapshot = EngineSnapshot::default();
            snapshot.document.x = x;
            snapshot.document.config.background.color.r = x;
            let loaded = load_engine_snapshot(&save_engine_snapshot(&snapshot).unwrap()).unwrap();
            assert_eq!(loaded.document.x, 0.0);
            assert_eq!(loaded.repaired_numbers, 0);
        }
    }

    #[test]
    fn size_trailer_does_not_drive_preallocation() {
        let mut bytes = compress_to_gzip(b"data").unwrap();
        assert_eq!(decompress_from_gzip(&bytes).unwrap(), b"data");
        let trailer = bytes.len() - 4;
        bytes[trailer..].copy_from_slice(&u32::MAX.to_le_bytes());
        // The wrong size is detected by the decoder.
        assert!(decompress_from_gzip(&bytes).is_err());
    }
}
