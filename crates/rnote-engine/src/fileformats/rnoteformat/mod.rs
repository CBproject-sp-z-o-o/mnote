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
use std::io::{Read, Write};
use tracing::debug;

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

/// Loads the engine snapshot of a `.rnote` file.
///
/// Files of the current version are read straight into the engine types, the strokes in parallel.
/// Everything else goes through JSON values, where older versions are converted.
pub(crate) fn load_engine_snapshot(bytes: &[u8]) -> anyhow::Result<EngineSnapshot> {
    let json = decompress_from_gzip(bytes).context("decompressing bytes failed.")?;
    if let Some(snapshot) = current::parse(&json) {
        return Ok(snapshot);
    }
    let rnote_file = load_from_json(&json).context("loading RnoteFile from bytes failed.")?;
    Ok(ijson::from_value(&rnote_file.engine_snapshot)?)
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
