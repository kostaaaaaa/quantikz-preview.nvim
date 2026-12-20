//! Paths, and the two surfaces they are drawn on: a pixmap (preview, PNG)
//! and a vector recording (SVG, PDF).

use std::f64::consts::{FRAC_PI_2, PI};
use std::fmt::Write as _;

/// Red, green, blue, alpha in 0..=1.
pub type Rgba = [f64; 4];

pub fn with_alpha([r, g, b, _]: Rgba, a: f64) -> Rgba {
    [r, g, b, a]
}

#[derive(Clone, Copy, Debug)]
pub enum Seg {
    Move(f64, f64),
    Line(f64, f64),
    Quad(f64, f64, f64, f64),
    Cubic(f64, f64, f64, f64, f64, f64),
    Close,
}

#[derive(Clone, Default, Debug)]
pub struct Path {
    pub segs: Vec<Seg>,
    cur: Option<(f64, f64)>,
    start: (f64, f64),
}

impl Path {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn move_to(&mut self, x: f64, y: f64) -> &mut Self {
        self.segs.push(Seg::Move(x, y));
        self.cur = Some((x, y));
        self.start = (x, y);
        self
    }

    pub fn line_to(&mut self, x: f64, y: f64) -> &mut Self {
        if self.cur.is_none() {
            return self.move_to(x, y);
        }
        self.segs.push(Seg::Line(x, y));
        self.cur = Some((x, y));
        self
    }

    pub fn quad_to(&mut self, x1: f64, y1: f64, x: f64, y: f64) -> &mut Self {
        self.segs.push(Seg::Quad(x1, y1, x, y));
        self.cur = Some((x, y));
        self
    }

    pub fn curve_to(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64) -> &mut Self {
        self.segs.push(Seg::Cubic(x1, y1, x2, y2, x, y));
        self.cur = Some((x, y));
        self
    }

    pub fn close(&mut self) -> &mut Self {
        if self.cur.is_some() {
            self.segs.push(Seg::Close);
            self.cur = Some(self.start);
        }
        self
    }

    /// The next arc starts a subpath instead of joining the last point.
    pub fn new_sub_path(&mut self) -> &mut Self {
        self.cur = None;
        self
    }

    pub fn rect(&mut self, x: f64, y: f64, w: f64, h: f64) -> &mut Self {
        self.move_to(x, y).line_to(x + w, y).line_to(x + w, y + h).line_to(x, y + h).close()
    }

    /// Clockwise on screen from a1 to a2, joined to the current point by a
    /// line if there is one.
    pub fn arc(&mut self, xc: f64, yc: f64, r: f64, a1: f64, mut a2: f64) -> &mut Self {
        while a2 < a1 {
            a2 += 2.0 * PI;
        }
        self.line_to(xc + r * a1.cos(), yc + r * a1.sin());
        let n = ((a2 - a1) / FRAC_PI_2).ceil().max(1.0) as usize;
        let step = (a2 - a1) / n as f64;
        let k = 4.0 / 3.0 * (step / 4.0).tan() * r;
        for i in 0..n {
            let (a, b) = (a1 + step * i as f64, a1 + step * (i + 1) as f64);
            let (ca, sa, cb, sb) = (a.cos(), a.sin(), b.cos(), b.sin());
            self.curve_to(
                xc + r * ca - k * sa,
                yc + r * sa + k * ca,
                xc + r * cb + k * sb,
                yc + r * sb - k * cb,
                xc + r * cb,
                yc + r * sb,
            );
        }
        self
    }

    pub fn circle(&mut self, xc: f64, yc: f64, r: f64) -> &mut Self {
        self.new_sub_path().arc(xc, yc, r, 0.0, 2.0 * PI).close()
    }

    pub fn rounded(&mut self, x0: f64, y0: f64, x1: f64, y1: f64, rad: f64) -> &mut Self {
        let rad = rad.min((x1 - x0) / 2.0).min((y1 - y0) / 2.0).max(0.0);
        self.new_sub_path()
            .arc(x1 - rad, y0 + rad, rad, -FRAC_PI_2, 0.0)
            .arc(x1 - rad, y1 - rad, rad, 0.0, FRAC_PI_2)
            .arc(x0 + rad, y1 - rad, rad, FRAC_PI_2, PI)
            .arc(x0 + rad, y0 + rad, rad, PI, 1.5 * PI)
            .close()
    }

    pub fn translated(&self, dx: f64, dy: f64) -> Path {
        let segs = self
            .segs
            .iter()
            .map(|s| match *s {
                Seg::Move(x, y) => Seg::Move(x + dx, y + dy),
                Seg::Line(x, y) => Seg::Line(x + dx, y + dy),
                Seg::Quad(a, b, x, y) => Seg::Quad(a + dx, b + dy, x + dx, y + dy),
                Seg::Cubic(a, b, c, d, x, y) => Seg::Cubic(a + dx, b + dy, c + dx, d + dy, x + dx, y + dy),
                Seg::Close => Seg::Close,
            })
            .collect();
        Path { segs, ..Path::default() }
    }

    /// The rectangle this path is, if `rect` drew it.
    fn as_rect(&self) -> Option<[f64; 4]> {
        match self.segs[..] {
            [Seg::Move(x0, y0), Seg::Line(x1, ya), Seg::Line(xb, y1), Seg::Line(xc, yb), Seg::Close]
                if ya == y0 && xb == x1 && yb == y1 && xc == x0 =>
            {
                Some([x0.min(x1), y0.min(y1), x0.max(x1), y0.max(y1)])
            }
            _ => None,
        }
    }

    /// The rectangles a solid stroke of width `w` covers, if the path is one
    /// rectangle or only horizontal and vertical lines.
    fn stroke_rects(&self, w: f64) -> Option<Vec<[f64; 4]>> {
        let h = w / 2.0;
        if let Some([x0, y0, x1, y1]) = self.as_rect() {
            return Some(vec![
                [x0 - h, y0 - h, x1 + h, y0 + h],
                [x0 - h, y1 - h, x1 + h, y1 + h],
                [x0 - h, y0 + h, x0 + h, y1 - h],
                [x1 - h, y0 + h, x1 + h, y1 - h],
            ]);
        }
        self.segs
            .chunks(2)
            .map(|pair| match *pair {
                [Seg::Move(xa, ya), Seg::Line(xb, yb)] if ya == yb => Some([xa.min(xb), ya - h, xa.max(xb), ya + h]),
                [Seg::Move(xa, ya), Seg::Line(xb, yb)] if xa == xb => Some([xa - h, ya.min(yb), xa + h, ya.max(yb)]),
                _ => None,
            })
            .collect()
    }

    fn to_skia(&self, dx: f64, dy: f64) -> Option<tiny_skia::Path> {
        let mut b = tiny_skia::PathBuilder::with_capacity(self.segs.len(), self.segs.len() * 3);
        let x = |v: f64| (v + dx) as f32;
        let y = |v: f64| (v + dy) as f32;
        for s in &self.segs {
            match *s {
                Seg::Move(a, c) => b.move_to(x(a), y(c)),
                Seg::Line(a, c) => b.line_to(x(a), y(c)),
                Seg::Quad(a, c, d, e) => b.quad_to(x(a), y(c), x(d), y(e)),
                Seg::Cubic(a, c, d, e, f, g) => b.cubic_to(x(a), y(c), x(d), y(e), x(f), y(g)),
                Seg::Close => b.close(),
            }
        }
        b.finish()
    }
}

pub trait Canvas {
    fn fill(&mut self, p: &Path, c: Rgba, even_odd: bool);
    fn stroke(&mut self, p: &Path, c: Rgba, width: f64, dash: &[f64]);
    /// Blank a shape so wires don't show through a gate: to transparent in
    /// the preview, to the fill colour in an export.
    fn clear(&mut self, p: &Path);
    /// Paint under what is already drawn.
    fn fill_behind(&mut self, p: &Path, c: Rgba);
    fn set_offset(&mut self, dx: f64, dy: f64);
    fn is_raster(&self) -> bool;
}

pub struct Raster {
    pm: tiny_skia::Pixmap,
    dx: f64,
    dy: f64,
    /// Some: `clear` paints this colour instead of erasing.
    pub fill: Option<Rgba>,
}

impl Raster {
    pub fn new(w: u32, h: u32) -> Result<Self, String> {
        let pm = tiny_skia::Pixmap::new(w.max(1), h.max(1)).ok_or_else(|| format!("can't make a {w}x{h} image"))?;
        Ok(Self { pm, dx: 0.0, dy: 0.0, fill: None })
    }

    pub fn paint_all(&mut self, c: Rgba) {
        self.pm.fill(color(c));
    }

    fn paint(c: Rgba, blend: tiny_skia::BlendMode) -> tiny_skia::Paint<'static> {
        let mut p = tiny_skia::Paint { anti_alias: true, blend_mode: blend, ..Default::default() };
        p.set_color(color(c));
        p
    }

    /// About twice as fast as filling the same rectangle as a path.
    fn fill_rect(&mut self, [x0, y0, x1, y1]: [f64; 4], paint: &tiny_skia::Paint) {
        let (dx, dy) = (self.dx, self.dy);
        if let Some(r) =
            tiny_skia::Rect::from_ltrb((x0 + dx) as f32, (y0 + dy) as f32, (x1 + dx) as f32, (y1 + dy) as f32)
        {
            self.pm.fill_rect(r, paint, tiny_skia::Transform::identity(), None);
        }
    }

    fn fill_with(&mut self, p: &Path, paint: &tiny_skia::Paint, even_odd: bool) {
        if let Some(r) = p.as_rect() {
            return self.fill_rect(r, paint);
        }
        if let Some(sp) = p.to_skia(self.dx, self.dy) {
            let rule = if even_odd { tiny_skia::FillRule::EvenOdd } else { tiny_skia::FillRule::Winding };
            self.pm.fill_path(&sp, paint, rule, tiny_skia::Transform::identity(), None);
        }
    }

    /// `fast` for preview frames, which are written on every redraw and read once.
    pub fn write_png(&self, path: &str, fast: bool) -> Result<(), String> {
        // premultiplied -> straight alpha; most pixels are clear or opaque
        let mut data = self.pm.data().to_vec();
        #[allow(unknown_lints, clippy::chunks_exact_to_as_chunks)] // as_chunks: Rust 1.88+
        for px in data.chunks_exact_mut(4) {
            let a = px[3] as u32;
            if a != 0 && a != 255 {
                for c in &mut px[..3] {
                    *c = ((*c as u32 * 255 + a / 2) / a).min(255) as u8;
                }
            }
        }
        let file = std::fs::File::create(path).map_err(|e| format!("{path}: {e}"))?;
        let mut enc = png::Encoder::new(std::io::BufWriter::new(file), self.pm.width(), self.pm.height());
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        if fast {
            enc.set_compression(png::Compression::Fast);
            enc.set_filter(png::FilterType::NoFilter);
        } else {
            enc.set_compression(png::Compression::Best);
        }
        let mut w = enc.write_header().map_err(|e| e.to_string())?;
        w.write_image_data(&data).map_err(|e| e.to_string())?;
        w.finish().map_err(|e| e.to_string())
    }
}

fn color(c: Rgba) -> tiny_skia::Color {
    let v = |i: usize| c[i].clamp(0.0, 1.0) as f32;
    tiny_skia::Color::from_rgba(v(0), v(1), v(2), v(3)).unwrap_or(tiny_skia::Color::BLACK)
}

impl Canvas for Raster {
    fn fill(&mut self, p: &Path, c: Rgba, even_odd: bool) {
        self.fill_with(p, &Self::paint(c, tiny_skia::BlendMode::SourceOver), even_odd);
    }

    fn stroke(&mut self, p: &Path, c: Rgba, width: f64, dash: &[f64]) {
        let paint = Self::paint(c, tiny_skia::BlendMode::SourceOver);
        if let Some(rects) = p.stroke_rects(width).filter(|_| dash.is_empty()) {
            return rects.into_iter().for_each(|r| self.fill_rect(r, &paint));
        }
        let Some(sp) = p.to_skia(self.dx, self.dy) else { return };
        let stroke = tiny_skia::Stroke {
            width: width as f32,
            miter_limit: 10.0,
            dash: tiny_skia::StrokeDash::new(dash.iter().map(|&d| d as f32).collect(), 0.0),
            ..Default::default()
        };
        self.pm.stroke_path(&sp, &paint, &stroke, tiny_skia::Transform::identity(), None);
    }

    fn clear(&mut self, p: &Path) {
        let paint = match self.fill {
            Some(c) => Self::paint(c, tiny_skia::BlendMode::SourceOver),
            None => Self::paint([0.0, 0.0, 0.0, 1.0], tiny_skia::BlendMode::Clear),
        };
        self.fill_with(p, &paint, false);
    }

    fn fill_behind(&mut self, p: &Path, c: Rgba) {
        self.fill_with(p, &Self::paint(c, tiny_skia::BlendMode::DestinationOver), false);
    }

    fn set_offset(&mut self, dx: f64, dy: f64) {
        (self.dx, self.dy) = (dx, dy);
    }

    fn is_raster(&self) -> bool {
        true
    }
}

enum Op {
    Fill { path: Path, c: Rgba, even_odd: bool },
    Stroke { path: Path, c: Rgba, width: f64, dash: Vec<f64> },
}

/// Fills and strokes, written out as SVG or PDF. Units are points; y grows
/// downwards, as on screen.
pub struct Vector {
    w: f64,
    h: f64,
    background: Option<Rgba>,
    ops: Vec<Op>,
    dx: f64,
    dy: f64,
}

impl Vector {
    pub fn new(w: f64, h: f64, background: Option<Rgba>) -> Self {
        Self { w, h, background, ops: Vec::new(), dx: 0.0, dy: 0.0 }
    }

    pub fn svg(&self) -> String {
        let (w, h) = (num(self.w), num(self.h));
        let mut s = format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
             <svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{w}pt\" height=\"{h}pt\" viewBox=\"0 0 {w} {h}\">\n"
        );
        if let Some(bg) = self.background {
            let _ = writeln!(s, r#"<rect width="100%" height="100%" fill="{}"/>"#, hex(bg));
        }
        for op in &self.ops {
            match op {
                Op::Fill { path, c, even_odd } => {
                    let _ = write!(s, r#"<path d="{}" fill="{}""#, svg_d(path), hex(*c));
                    if c[3] < 1.0 {
                        let _ = write!(s, r#" fill-opacity="{}""#, num(c[3]));
                    }
                    if *even_odd {
                        s.push_str(r#" fill-rule="evenodd""#);
                    }
                }
                Op::Stroke { path, c, width, dash } => {
                    let _ = write!(
                        s,
                        r#"<path d="{}" fill="none" stroke="{}" stroke-width="{}" stroke-miterlimit="10""#,
                        svg_d(path),
                        hex(*c),
                        num(*width)
                    );
                    if c[3] < 1.0 {
                        let _ = write!(s, r#" stroke-opacity="{}""#, num(c[3]));
                    }
                    if !dash.is_empty() {
                        let d: Vec<String> = dash.iter().map(|&v| num(v)).collect();
                        let _ = write!(s, r#" stroke-dasharray="{}""#, d.join(" "));
                    }
                }
            }
            s.push_str("/>\n");
        }
        s + "</svg>\n"
    }

    /// One page the drawing's size. Exports draw nothing translucent, so
    /// alpha is left out.
    pub fn pdf(&self) -> Vec<u8> {
        use pdf_writer::{Content, Filter, Pdf, Rect, Ref};
        let f = |v: f64| v as f32;
        let mut c = Content::new();
        c.transform([1.0, 0.0, 0.0, -1.0, 0.0, f(self.h)]);
        c.set_line_cap(pdf_writer::types::LineCapStyle::ButtCap);
        c.set_miter_limit(10.0);
        if let Some(bg) = self.background {
            c.set_fill_rgb(f(bg[0]), f(bg[1]), f(bg[2]));
            c.rect(0.0, 0.0, f(self.w), f(self.h));
            c.fill_nonzero();
        }
        for op in &self.ops {
            let (Op::Fill { path, .. } | Op::Stroke { path, .. }) = op;
            let (mut cur, mut start) = ((0.0, 0.0), (0.0, 0.0));
            for s in &path.segs {
                match *s {
                    Seg::Move(x, y) => {
                        c.move_to(f(x), f(y));
                        (cur, start) = ((x, y), (x, y));
                    }
                    Seg::Line(x, y) => {
                        c.line_to(f(x), f(y));
                        cur = (x, y);
                    }
                    Seg::Quad(qx, qy, x, y) => {
                        // PDF has no quadratic curves
                        let (x0, y0) = cur;
                        let (k1, k2) = ((x0 + 2.0 * qx) / 3.0, (y0 + 2.0 * qy) / 3.0);
                        c.cubic_to(f(k1), f(k2), f((x + 2.0 * qx) / 3.0), f((y + 2.0 * qy) / 3.0), f(x), f(y));
                        cur = (x, y);
                    }
                    Seg::Cubic(a, b, d, e, x, y) => {
                        c.cubic_to(f(a), f(b), f(d), f(e), f(x), f(y));
                        cur = (x, y);
                    }
                    Seg::Close => {
                        c.close_path();
                        cur = start;
                    }
                }
            }
            match op {
                Op::Fill { c: col, even_odd, .. } => {
                    c.set_fill_rgb(f(col[0]), f(col[1]), f(col[2]));
                    if *even_odd {
                        c.fill_even_odd();
                    } else {
                        c.fill_nonzero();
                    }
                }
                Op::Stroke { c: col, width, dash, .. } => {
                    c.set_stroke_rgb(f(col[0]), f(col[1]), f(col[2]));
                    c.set_line_width(f(*width));
                    c.set_dash_pattern(dash.iter().map(|&d| f(d)), 0.0);
                    c.stroke();
                }
            }
        }
        let mut z = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::best());
        let data = std::io::Write::write_all(&mut z, &c.finish()).and_then(|_| z.finish()).unwrap_or_default();

        let (catalog, tree, page, content) = (Ref::new(1), Ref::new(2), Ref::new(3), Ref::new(4));
        let mut pdf = Pdf::new();
        pdf.catalog(catalog).pages(tree);
        pdf.pages(tree).kids([page]).count(1);
        pdf.page(page).media_box(Rect::new(0.0, 0.0, f(self.w), f(self.h))).parent(tree).contents(content);
        pdf.stream(content, &data).filter(Filter::FlateDecode);
        pdf.finish()
    }
}

impl Canvas for Vector {
    fn fill(&mut self, p: &Path, c: Rgba, even_odd: bool) {
        self.ops.push(Op::Fill { path: p.translated(self.dx, self.dy), c, even_odd });
    }

    fn stroke(&mut self, p: &Path, c: Rgba, width: f64, dash: &[f64]) {
        self.ops.push(Op::Stroke { path: p.translated(self.dx, self.dy), c, width, dash: dash.to_vec() });
    }

    fn clear(&mut self, p: &Path) {
        self.fill(p, self.background.unwrap_or([1.0; 4]), false);
    }

    fn fill_behind(&mut self, p: &Path, c: Rgba) {
        self.ops.insert(0, Op::Fill { path: p.translated(self.dx, self.dy), c, even_odd: false });
    }

    fn set_offset(&mut self, dx: f64, dy: f64) {
        (self.dx, self.dy) = (dx, dy);
    }

    fn is_raster(&self) -> bool {
        false
    }
}

/// At most 3 decimals, no trailing zeros.
fn num(v: f64) -> String {
    let s = format!("{v:.3}");
    let s = s.trim_end_matches('0').trim_end_matches('.');
    if s == "-0" || s.is_empty() {
        "0".into()
    } else {
        s.into()
    }
}

fn hex(c: Rgba) -> String {
    let b = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    format!("#{:02x}{:02x}{:02x}", b(c[0]), b(c[1]), b(c[2]))
}

fn svg_d(p: &Path) -> String {
    let mut d = String::new();
    for s in &p.segs {
        let _ = match *s {
            Seg::Move(x, y) => write!(d, "M{} {}", num(x), num(y)),
            Seg::Line(x, y) => write!(d, "L{} {}", num(x), num(y)),
            Seg::Quad(a, b, x, y) => write!(d, "Q{} {} {} {}", num(a), num(b), num(x), num(y)),
            Seg::Cubic(a, b, c, e, x, y) => {
                write!(d, "C{} {} {} {} {} {}", num(a), num(b), num(c), num(e), num(x), num(y))
            }
            Seg::Close => write!(d, "Z"),
        };
    }
    d
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn arc_joins_the_current_point() {
        let mut p = Path::new();
        p.move_to(0.0, 0.0).arc(10.0, 0.0, 5.0, PI, 2.0 * PI);
        assert!(matches!(p.segs[1], Seg::Line(x, y) if (x - 5.0).abs() < 1e-9 && y.abs() < 1e-9));
        let mut q = Path::new();
        q.arc(0.0, 0.0, 1.0, 0.0, PI);
        assert!(matches!(q.segs[0], Seg::Move(..)), "a fresh arc starts a subpath");
    }

    #[test]
    fn rectangles_and_straight_lines_take_the_fast_path() {
        let mut r = Path::new();
        r.rect(1.0, 2.0, 3.0, 4.0);
        assert_eq!(r.as_rect(), Some([1.0, 2.0, 4.0, 6.0]));
        assert_eq!(r.stroke_rects(1.0).map(|v| v.len()), Some(4));
        let mut wires = Path::new();
        wires.move_to(0.0, 5.0).line_to(9.0, 5.0).move_to(3.0, 0.0).line_to(3.0, 8.0);
        assert_eq!(wires.stroke_rects(2.0), Some(vec![[0.0, 4.0, 9.0, 6.0], [2.0, 0.0, 4.0, 8.0]]));
        let mut slant = Path::new();
        slant.move_to(0.0, 0.0).line_to(1.0, 1.0);
        assert!(slant.stroke_rects(1.0).is_none() && slant.as_rect().is_none());
    }

    #[test]
    fn numbers_are_short() {
        assert_eq!(num(1.5), "1.5");
        assert_eq!(num(2.0), "2");
        assert_eq!(num(-0.0001), "0");
        assert_eq!(num(0.12345), "0.123");
    }
}
