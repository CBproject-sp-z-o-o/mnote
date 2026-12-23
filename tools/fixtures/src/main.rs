//! Deterministic `.rnote` (0.15 format) test files.
//!
//! usage: fixtures <out_dir> [--seed N]
//! Writes strokes-1k.rnote, strokes-10k.rnote, strokes-50k.rnote, text-media.rnote and test.pdf.

mod media;
mod rnote;
mod strokes;

use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let (mut out, mut seed) = (None, 1_u64);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--seed" => seed = args.next().ok_or("--seed needs a value")?.parse()?,
            _ => out = Some(PathBuf::from(a)),
        }
    }
    let out = out.ok_or("usage: fixtures <out_dir> [--seed N]")?;
    std::fs::create_dir_all(&out)?;

    let write = |name: &str, bytes: Vec<u8>| -> std::io::Result<()> {
        println!("{} ({} bytes)", out.join(name).display(), bytes.len());
        std::fs::write(out.join(name), bytes)
    };
    for (name, n) in [("1k", 1_000), ("10k", 10_000), ("50k", 50_000)] {
        write(
            &format!("strokes-{name}.rnote"),
            strokes::document(n, seed).encode()?,
        )?;
    }
    let pdf = media::test_pdf();
    write("text-media.rnote", media::document(&pdf, seed)?.encode()?)?;
    write("test.pdf", pdf)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deterministic_and_seed_dependent() {
        let a = strokes::document(50, 7).encode().unwrap();
        assert_eq!(a, strokes::document(50, 7).encode().unwrap());
        assert_ne!(a, strokes::document(50, 8).encode().unwrap());
    }

    #[test]
    fn stroke_count_and_pressure() {
        let doc = strokes::document(200, 1);
        assert_eq!(doc.len(), 200);
        let json = doc.to_json();
        let strokes = json["data"]["engine_snapshot"]["stroke_components"]
            .as_array()
            .unwrap();
        assert_eq!(strokes.len(), 201); // slotmap sentinel
        let segs = strokes[1]["value"]["brushstroke"]["path"]["segments"]
            .as_array()
            .unwrap();
        let p: Vec<f64> = segs
            .iter()
            .map(|s| s["lineto"]["end"]["pressure"].as_f64().unwrap())
            .collect();
        assert!(p.iter().all(|p| (0.0..=1.0).contains(p)));
        assert!(p.windows(2).any(|w| w[0] != w[1]));
    }
}
