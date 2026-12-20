//! Gate labels: quantikz label text -> math for RaTeX -> outlines from the
//! KaTeX fonts built into the binary.

use crate::canvas::{Canvas, Path, Rgba};
use ratex_font::FontId;
use ratex_types::display_item::DisplayItem;
use ratex_types::path_command::PathCommand;
use std::collections::HashMap;
use std::rc::Rc;

/// What KaTeX lacks, defined in front of every label (`\ketbra`, `\proj` as
/// in the physics package).
const PRELUDE: &str = r"\def\ensuremath#1{#1}\def\mbox#1{\text{#1}}\def\ketbra#1#2{|#1\rangle\langle #2|}\def\proj#1{|#1\rangle\langle #1|}";

/// In pixels from the label box's top left.
enum Ink {
    Fill(Path, bool), // even-odd
    Stroke(Path, f64),
}

#[derive(Default)]
pub struct Label {
    pub w: f64,
    pub h: f64,
    pub ok: bool,
    pub error: Option<String>,
    ink: Vec<Ink>,
}

impl Label {
    pub fn is_empty(&self) -> bool {
        self.ink.is_empty()
    }

    /// Box's top left at (x, y), on whole pixels on a raster so glyphs stay sharp.
    pub fn draw(&self, cv: &mut dyn Canvas, x: f64, y: f64, c: Rgba) {
        let (x, y) = if cv.is_raster() { (x.round(), y.round()) } else { (x, y) };
        for ink in &self.ink {
            match ink {
                Ink::Fill(p, eo) => cv.fill(&p.translated(x, y), c, *eo),
                Ink::Stroke(p, w) => cv.stroke(&p.translated(x, y), c, *w, &[]),
            }
        }
    }
}

#[derive(Default)]
pub struct Labels {
    cache: HashMap<(String, String, i64), Rc<Label>>,
    faces: HashMap<FontId, Option<ttf_parser::Face<'static>>>,
}

impl Labels {
    /// `raw` in `mode` ("math" or "text") at `size` pixels per em. A label
    /// RaTeX can't typeset comes back as its plain letters, `ok` false.
    pub fn get(&mut self, raw: &str, mode: &str, size: f64) -> Rc<Label> {
        let key = (raw.to_string(), mode.to_string(), (size * 4.0).round() as i64);
        if let Some(hit) = self.cache.get(&key) {
            return hit.clone();
        }
        let tex = prepare(raw, mode);
        let lab = if tex.is_empty() {
            Label { ok: true, ..Default::default() }
        } else {
            match self.typeset(&tex, size) {
                Ok(l) => l,
                Err(err) => {
                    let mut l = self.typeset(&format!(r"\text{{{}}}", plain(raw)), size).unwrap_or_default();
                    l.ok = false;
                    l.error = Some(err);
                    l
                }
            }
        };
        if self.cache.len() > 4000 {
            self.cache.clear();
        }
        let lab = Rc::new(lab);
        self.cache.insert(key, lab.clone());
        lab
    }

    fn typeset(&mut self, tex: &str, size: f64) -> Result<Label, String> {
        let src = format!("{PRELUDE}{tex}");
        // a RaTeX panic on odd input must not take the renderer down
        let list = std::panic::catch_unwind(|| -> Result<_, String> {
            let ast = ratex_parser::parse(&src).map_err(|e| e.to_string())?;
            let opts =
                ratex_layout::LayoutOptions { style: ratex_types::math_style::MathStyle::Text, ..Default::default() };
            let lbox = ratex_layout::layout(&ast, &opts);
            ratex_layout::validate_layout(&lbox)?;
            Ok(ratex_layout::to_display_list(&lbox))
        })
        .map_err(|_| "RaTeX failed on this label".to_string())?
        .map_err(|e| short_error(&e))?;

        let mut glyphs = Path::new();
        let mut ink = Vec::new();
        let mut missing = Vec::new();
        let px = |v: f64| v * size;
        for item in &list.items {
            match item {
                DisplayItem::GlyphPath { x, y, scale, font, char_code, .. } => {
                    let id = FontId::parse(font).unwrap_or(FontId::MainRegular);
                    let ch = ratex_font::katex_ttf_glyph_char(id, *char_code);
                    if !self.outline(id, ch, px(*x), px(*y), size * scale, &mut glyphs) {
                        missing.push(ch);
                    }
                }
                DisplayItem::Line { x, y, width, thickness, .. } => {
                    let t = px(*thickness).max(size / 30.0);
                    glyphs.rect(px(*x), px(*y) - t / 2.0, px(*width), t);
                }
                DisplayItem::Rect { x, y, width, height, .. } => {
                    glyphs.rect(px(*x), px(*y), px(*width), px(*height));
                }
                DisplayItem::Path { x, y, commands, fill, .. } => {
                    // filled: each subpath on its own, even-odd, as RaTeX draws them
                    let mut p = Path::new();
                    let (ox, oy) = (px(*x), px(*y));
                    let (ax, ay) = (|v| ox + px(v), |v| oy + px(v));
                    for c in commands {
                        match *c {
                            PathCommand::MoveTo { x, y } => {
                                if *fill && !p.segs.is_empty() {
                                    ink.push(Ink::Fill(std::mem::take(&mut p), true));
                                }
                                p.move_to(ax(x), ay(y));
                            }
                            PathCommand::LineTo { x, y } => {
                                p.line_to(ax(x), ay(y));
                            }
                            PathCommand::QuadTo { x1, y1, x, y } => {
                                p.quad_to(ax(x1), ay(y1), ax(x), ay(y));
                            }
                            PathCommand::CubicTo { x1, y1, x2, y2, x, y } => {
                                p.curve_to(ax(x1), ay(y1), ax(x2), ay(y2), ax(x), ay(y));
                            }
                            PathCommand::Close => {
                                p.close();
                            }
                        }
                    }
                    if !p.segs.is_empty() {
                        ink.push(if *fill { Ink::Fill(p, true) } else { Ink::Stroke(p, size / 25.0) });
                    }
                }
            }
        }
        if !glyphs.segs.is_empty() {
            ink.insert(0, Ink::Fill(glyphs, false));
        }
        let chars: String = missing.into_iter().collect();
        Ok(Label {
            w: px(list.width),
            h: px(list.height + list.depth),
            ok: chars.is_empty(),
            error: (!chars.is_empty()).then(|| format!("no glyph for '{chars}' in the KaTeX fonts")),
            ink,
        })
    }

    /// Append one glyph's outline, baseline at (x, y), `em` pixels per em.
    fn outline(&mut self, id: FontId, ch: char, x: f64, y: f64, em: f64, out: &mut Path) -> bool {
        let face = self.faces.entry(id).or_insert_with(|| {
            let bytes = ratex_katex_fonts::ttf_bytes(&format!("KaTeX_{}.ttf", id.as_str()))?;
            let bytes: &'static [u8] = match bytes {
                std::borrow::Cow::Borrowed(b) => b,
                std::borrow::Cow::Owned(v) => Box::leak(v.into_boxed_slice()),
            };
            ttf_parser::Face::parse(bytes, 0).ok()
        });
        let Some(face) = face else { return false };
        let Some(gid) = face.glyph_index(ch) else { return false };
        let k = em / face.units_per_em() as f64;
        // a space has no outline, and that is fine
        face.outline_glyph(gid, &mut Outline { out, x, y, k });
        true
    }
}

struct Outline<'a> {
    out: &'a mut Path,
    x: f64,
    y: f64,
    k: f64,
}

impl Outline<'_> {
    fn p(&self, x: f32, y: f32) -> (f64, f64) {
        (self.x + x as f64 * self.k, self.y - y as f64 * self.k) // font units have y up
    }
}

impl ttf_parser::OutlineBuilder for Outline<'_> {
    fn move_to(&mut self, x: f32, y: f32) {
        let (x, y) = self.p(x, y);
        self.out.move_to(x, y);
    }
    fn line_to(&mut self, x: f32, y: f32) {
        let (x, y) = self.p(x, y);
        self.out.line_to(x, y);
    }
    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        let ((a, b), (x, y)) = (self.p(x1, y1), self.p(x, y));
        self.out.quad_to(a, b, x, y);
    }
    fn curve_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        let ((a, b), (c, d), (x, y)) = (self.p(x1, y1), self.p(x2, y2), self.p(x, y));
        self.out.curve_to(a, b, c, d, x, y);
    }
    fn close(&mut self) {
        self.out.close();
    }
}

/// Drops "ParseError at position N: ": N counts the prelude, so it means
/// nothing to the user.
fn short_error(e: &str) -> String {
    match e.strip_prefix("ParseError at position ") {
        Some(rest) => rest.split_once(": ").map_or(rest, |(_, m)| m).to_string(),
        None => e.to_string(),
    }
}

/// quantikz label -> math for RaTeX, or "" for no label.
pub fn prepare(raw: &str, mode: &str) -> String {
    let raw = raw.trim();
    if raw.is_empty() {
        return String::new();
    }
    let body = if mode == "math" && !raw.contains('$') { raw.to_string() } else { text_to_math(raw) };
    physics_braket(&body).trim().to_string()
}

/// `s[i] == '{'`: (what is inside, index after the closing brace).
fn read_group(s: &[char], i: usize) -> (String, usize) {
    let mut depth = 0;
    let mut j = i;
    while j < s.len() {
        match s[j] {
            '\\' => {
                j += 2;
                continue;
            }
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return (s[i + 1..j].iter().collect(), j + 1);
                }
            }
            _ => {}
        }
        j += 1;
    }
    (s[(i + 1).min(s.len())..].iter().collect(), s.len())
}

/// A control word or symbol at `s[i] == '\\'`, with a `*` if one follows a word.
fn read_cs(s: &[char], i: usize) -> String {
    let mut j = i + 1;
    while j < s.len() && s[j].is_ascii_alphabetic() {
        j += 1;
    }
    if j == i + 1 {
        return s[i..(i + 2).min(s.len())].iter().collect();
    }
    if j < s.len() && s[j] == '*' {
        j += 1;
    }
    s[i..j].iter().collect()
}

const SPACES: &[&str] = &["\\ ", "\\,", "\\;", "\\:", "\\!", "\\quad", "\\qquad", "\\\\", "\\enspace"];

/// Text-mode LaTeX ('ancilla $q_0$') -> math: text runs go in \text{},
/// $...$ and commands stay math.
fn text_to_math(s: &str) -> String {
    let s: Vec<char> = s.chars().collect();
    let mut out = String::new();
    let mut buf = String::new();
    let flush = |out: &mut String, buf: &mut String| {
        if !buf.is_empty() {
            out.push_str(&format!(r"\text{{{buf}}}"));
            buf.clear();
        }
    };
    let mut i = 0;
    while i < s.len() {
        let ch = s[i];
        if ch == '$' {
            let j = s[i + 1..].iter().position(|&c| c == '$').map_or(s.len(), |p| i + 1 + p);
            flush(&mut out, &mut buf);
            out.extend(&s[i + 1..j]);
            i = j + 1;
        } else if ch == '\\' {
            let tok = read_cs(&s, i);
            i += tok.chars().count();
            if SPACES.contains(&tok.as_str()) {
                buf.push(' ');
            } else if tok.len() == 2 && "$%&#_{}".contains(tok.chars().nth(1).unwrap_or('x')) {
                buf.push_str(&tok); // \& etc. are fine inside \text
            } else {
                flush(&mut out, &mut buf);
                out.push_str(&tok);
                while i < s.len() && s[i] == '{' {
                    let (g, j) = read_group(&s, i);
                    out.push_str(&format!("{{{g}}}"));
                    i = j;
                }
                out.push(' ');
            }
        } else if ch == '{' || ch == '}' {
            i += 1;
        } else {
            buf.push(ch);
            i += 1;
        }
    }
    flush(&mut out, &mut buf);
    out
}

/// physics' `\braket{a}{b}` -> `\langle a|b\rangle`; KaTeX's own one-argument
/// `\braket{a|b}` is left as it is.
fn physics_braket(s: &str) -> String {
    let c: Vec<char> = s.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < c.len() {
        if c[i] == '\\' && read_cs(&c, i) == "\\braket" {
            let mut j = i + 7;
            while j < c.len() && c[j] == ' ' {
                j += 1;
            }
            if j < c.len() && c[j] == '{' {
                let (a, k) = read_group(&c, j);
                let mut m = k;
                while m < c.len() && c[m] == ' ' {
                    m += 1;
                }
                if m < c.len() && c[m] == '{' {
                    let (b, n) = read_group(&c, m);
                    out.push_str(&format!(r"\langle {a}|{b}\rangle "));
                    i = n;
                    continue;
                }
            }
        }
        out.push(c[i]);
        i += 1;
    }
    out
}

/// Last resort: the label's letters, no markup.
fn plain(raw: &str) -> String {
    let mut out = String::new();
    let mut chars = raw.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            // a command: keep its name's letters
            while let Some(&n) = chars.peek() {
                if !n.is_ascii_alphabetic() {
                    break;
                }
                out.push(n);
                chars.next();
            }
        } else if !"{}$^_%#&~".contains(ch) {
            out.push(ch);
        }
    }
    let out = out.trim().to_string();
    if out.is_empty() {
        "?".into()
    } else {
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrites() {
        assert_eq!(prepare(r"\ket{0}", "text"), r"\ket{0}");
        assert_eq!(prepare("ancilla $q_0$", "text"), r"\text{ancilla }q_0");
        assert_eq!(prepare(r"R_z(\theta)", "math"), r"R_z(\theta)");
        assert_eq!(prepare(r"a \& b", "text"), r"\text{a \& b}");
        assert_eq!(prepare("", "math"), "");
        assert_eq!(prepare(r"\braket{\phi}{\psi}", "math"), r"\langle \phi|\psi\rangle");
        assert_eq!(prepare(r"\braket{\phi|\psi}", "math"), r"\braket{\phi|\psi}");
        assert_eq!(plain(r"\gaet{X}_1"), "gaetX1");
    }

    #[test]
    fn labels_typeset_or_fall_back() {
        let mut l = Labels::default();
        let good = l.get(r"\sqrt{X}^\dagger", "math", 15.0);
        assert!(good.ok && good.w > 0.0 && !good.is_empty());
        for s in [r"\ket{0}", r"\ketbra{0}{1}", r"\proj{+}", r"\braket{0}{1}", r"\mbox{a}", "ancilla $q_0$"] {
            let lab = l.get(s, "text", 15.0);
            assert!(lab.ok, "{s}: {:?}", lab.error);
        }
        let bad = l.get(r"\notacommand{x}", "math", 15.0);
        assert!(!bad.ok, "expected a failure report");
        assert_eq!(bad.error.as_deref(), Some(r"Undefined control sequence: \notacommand"));
        assert!(bad.w > 0.0, "expected the plain-text fallback");
    }
}
