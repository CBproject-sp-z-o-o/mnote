//! imgdiff A.png B.png [--out diff.png] [--threshold PERCENT] [--tolerance 0-255] [--radius PX]
//! Exit status: 0 within threshold, 1 above it (or sizes differ), 2 usage or I/O error.

use std::process::ExitCode;

const USAGE: &str =
    "usage: imgdiff A.png B.png [--out diff.png] [--threshold 0.5] [--tolerance 32] [--radius 1]";

fn run() -> Result<bool, Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let (mut files, mut out, mut threshold) = (Vec::new(), None, 0.5_f64);
    let mut opts = imgdiff::Options::default();
    while let Some(arg) = args.next() {
        let mut value = || args.next().ok_or(USAGE);
        match arg.as_str() {
            "--out" => out = Some(value()?),
            "--threshold" => threshold = value()?.parse()?,
            "--tolerance" => opts.tolerance = value()?.parse()?,
            "--radius" => opts.radius = value()?.parse()?,
            _ => files.push(arg),
        }
    }
    let [a, b] = files.as_slice() else {
        return Err(USAGE.into());
    };
    let load = |p: &String| image::open(p).map_err(|e| format!("{p}: {e}"));
    let (a, b) = (load(a)?.to_rgba8(), load(b)?.to_rgba8());
    let Some(diff) = imgdiff::compare(&a, &b, opts) else {
        println!("sizes differ: {:?} vs {:?}", a.dimensions(), b.dimensions());
        return Ok(false);
    };
    println!(
        "{:.4}% of pixels differ ({} of {}; {:.2}% of inked), threshold {}%",
        diff.percent(),
        diff.differing,
        diff.total,
        diff.percent_of_inked(),
        threshold
    );
    if let Some(out) = out {
        diff.image.save(out)?;
    }
    Ok(diff.percent() <= threshold)
}

fn main() -> ExitCode {
    match run() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(2)
        }
    }
}
