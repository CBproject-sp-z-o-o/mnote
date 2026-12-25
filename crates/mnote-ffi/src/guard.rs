//! Looks at a file before the engine parses it. Files are untrusted input, and what goes wrong
//! here cannot be caught: the engine decompresses them whole, and its XML and SVG parsers recurse
//! for every level of nesting.

// Imports
use anyhow::{Context, bail};
use flate2::read::MultiGzDecoder;
use std::io::Read;

/// Xournal++ files are four levels deep.
const MAX_XOPP_DEPTH: usize = 100;
/// Drawings are rarely more than a few dozen deep.
const MAX_SVG_IMPORT_DEPTH: usize = 512;
/// Inside documents. More than at import, so that whatever was imported (and may have gained
/// wrappers in the engine) opens again.
const MAX_SVG_FILE_DEPTH: usize = 1024;

/// Decompress without keeping anything, giving each piece to `look`. Returns how large the file is
/// decompressed. No size is refused: how much is too much depends on the machine.
fn scan(data: &[u8], mut look: impl FnMut(&[u8]) -> anyhow::Result<()>) -> anyhow::Result<u64> {
    let mut reader = MultiGzDecoder::new(data);
    let mut chunk = vec![0; 256 << 10];
    let mut total = 0;
    loop {
        let n = reader.read(&mut chunk).context("decompressing failed")?;
        if n == 0 {
            return Ok(total);
        }
        total += n as u64;
        look(&chunk[..n])?;
    }
}

pub(crate) fn check_rnote(data: &[u8]) -> anyhow::Result<u64> {
    let mut json = JsonSvgs::default();
    scan(data, |chunk| json.feed_all(chunk))
}

/// Stroke content as JSON, not compressed.
pub(crate) fn check_stroke_content(data: &[u8]) -> anyhow::Result<()> {
    JsonSvgs::default().feed_all(data)
}

pub(crate) fn check_svg(data: &[u8]) -> anyhow::Result<()> {
    let mut xml = XmlDepth::svg(MAX_SVG_IMPORT_DEPTH);
    data.iter().try_for_each(|b| xml.feed(*b))
}

pub(crate) fn check_xopp(data: &[u8]) -> anyhow::Result<u64> {
    let mut xml = XmlDepth::xopp();
    scan(data, |chunk| chunk.iter().try_for_each(|b| xml.feed(*b)))
}

#[derive(Default)]
enum XmlState {
    #[default]
    Text,
    /// After `<`.
    Open,
    /// After `<!`.
    Bang,
    DocType {
        quote: Option<u8>,
        brackets: usize,
    },
    Comment {
        dashes: usize,
    },
    CData {
        brackets: usize,
    },
    Instruction {
        question: bool,
    },
    StartTag {
        quote: Option<u8>,
        slash: bool,
    },
    EndTag,
}

/// Follows just enough of XML to know how deeply its elements are nested.
struct XmlDepth {
    state: XmlState,
    depth: usize,
    max_depth: usize,
    /// SVG files often declare their type.
    doctype: bool,
}

impl XmlDepth {
    fn xopp() -> Self {
        Self {
            state: XmlState::Text,
            depth: 0,
            max_depth: MAX_XOPP_DEPTH,
            doctype: false,
        }
    }

    fn svg(max_depth: usize) -> Self {
        Self {
            max_depth,
            doctype: true,
            ..Self::xopp()
        }
    }

    fn feed(&mut self, b: u8) -> anyhow::Result<()> {
        use XmlState::*;
        self.state = match std::mem::take(&mut self.state) {
            Text if b == b'<' => Open,
            Text => Text,
            Open => match b {
                b'!' => Bang,
                b'?' => Instruction { question: false },
                b'/' => EndTag,
                _ => StartTag {
                    quote: None,
                    slash: false,
                },
            },
            Bang => match b {
                b'-' => Comment { dashes: 0 },
                b'[' => CData { brackets: 0 },
                _ if self.doctype => DocType {
                    quote: None,
                    brackets: 0,
                },
                _ => bail!("document type declarations are not supported"),
            },
            // Entities holding markup would nest elements where this cannot see them.
            DocType {
                quote: Some(quote),
                brackets,
            } => {
                if b == b'<' || b == b'&' {
                    bail!("entities with markup are not supported");
                }
                DocType {
                    quote: (b != quote).then_some(quote),
                    brackets,
                }
            }
            DocType {
                quote: None,
                brackets,
            } => match b {
                b'>' if brackets == 0 => Text,
                b'"' | b'\'' => DocType {
                    quote: Some(b),
                    brackets,
                },
                b'[' => DocType {
                    quote: None,
                    brackets: brackets + 1,
                },
                b']' => DocType {
                    quote: None,
                    brackets: brackets.saturating_sub(1),
                },
                _ => DocType {
                    quote: None,
                    brackets,
                },
            },
            Comment { dashes } => match b {
                b'>' if dashes >= 2 => Text,
                b'-' => Comment { dashes: dashes + 1 },
                _ => Comment { dashes: 0 },
            },
            CData { brackets } => match b {
                b'>' if brackets >= 2 => Text,
                b']' => CData {
                    brackets: brackets + 1,
                },
                _ => CData { brackets: 0 },
            },
            Instruction { question } => match b {
                b'>' if question => Text,
                _ => Instruction {
                    question: b == b'?',
                },
            },
            StartTag {
                quote: Some(quote),
                slash,
            } => StartTag {
                quote: (b != quote).then_some(quote),
                slash,
            },
            StartTag { quote: None, slash } => match b {
                b'>' => {
                    if !slash {
                        self.depth += 1;
                        if self.depth > self.max_depth {
                            bail!("the XML is nested too deeply");
                        }
                    }
                    Text
                }
                b'"' | b'\'' => StartTag {
                    quote: Some(b),
                    slash: false,
                },
                _ => StartTag {
                    quote: None,
                    slash: b == b'/',
                },
            },
            EndTag if b == b'>' => {
                self.depth = self.depth.saturating_sub(1);
                Text
            }
            EndTag => EndTag,
        };
        Ok(())
    }
}

/// The key under which images hold their SVG.
const SVG_KEY: &[u8] = b"svg_data";

#[derive(Default, Clone, Copy)]
enum Escape {
    #[default]
    None,
    Backslash,
    /// Digits of `\\u` read, and their value so far.
    Unicode(u8, u32),
}

/// Finds the SVG strings in JSON and checks each of them. Whether the JSON is valid is the
/// parser's business.
#[derive(Default)]
struct JsonSvgs {
    in_string: bool,
    escape: Escape,
    /// The start of the last string, enough to compare it with the key.
    last: Vec<u8>,
    /// The last thing was `"svg_data":`.
    svg_follows: bool,
    svg: Option<XmlDepth>,
}

impl JsonSvgs {
    fn feed_all(&mut self, mut chunk: &[u8]) -> anyhow::Result<()> {
        while let Some(&b) = chunk.first() {
            // Skip over long strings which are of no interest, such as pixel data.
            if self.in_string
                && self.svg.is_none()
                && matches!(self.escape, Escape::None)
                && self.last.len() > SVG_KEY.len()
            {
                let plain = chunk
                    .iter()
                    .position(|b| matches!(b, b'"' | b'\\'))
                    .unwrap_or(chunk.len());
                if plain > 0 {
                    chunk = &chunk[plain..];
                    continue;
                }
            }
            self.feed(b)?;
            chunk = &chunk[1..];
        }
        Ok(())
    }

    fn feed(&mut self, b: u8) -> anyhow::Result<()> {
        if !self.in_string {
            match b {
                b'"' => {
                    self.in_string = true;
                    self.svg = std::mem::take(&mut self.svg_follows)
                        .then(|| XmlDepth::svg(MAX_SVG_FILE_DEPTH));
                    self.last.clear();
                }
                b':' => self.svg_follows = self.last == SVG_KEY,
                b' ' | b'\t' | b'\r' | b'\n' => {}
                _ => {
                    self.svg_follows = false;
                    self.last.clear();
                }
            }
            return Ok(());
        }
        let decoded = match std::mem::take(&mut self.escape) {
            Escape::None => match b {
                b'\\' => {
                    self.escape = Escape::Backslash;
                    return Ok(());
                }
                b'"' => {
                    self.in_string = false;
                    self.svg = None;
                    return Ok(());
                }
                _ => b,
            },
            Escape::Backslash => match b {
                b'u' => {
                    self.escape = Escape::Unicode(0, 0);
                    return Ok(());
                }
                b'n' => b'\n',
                b't' => b'\t',
                b'r' => b'\r',
                _ => b,
            },
            Escape::Unicode(digits, value) => {
                let value = value * 16 + char::from(b).to_digit(16).unwrap_or(0);
                if digits < 3 {
                    self.escape = Escape::Unicode(digits + 1, value);
                    return Ok(());
                }
                // Only ASCII matters to the structure of XML.
                u8::try_from(value).unwrap_or(0x80)
            }
        };
        if self.last.len() <= SVG_KEY.len() {
            self.last.push(decoded);
        }
        match self.svg.as_mut() {
            Some(svg) => svg.feed(decoded),
            None => Ok(()),
        }
    }
}
