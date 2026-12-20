//! Layout and drawing: parser.lua's circuit (as JSON) -> a preview frame (PNG
//! sized to terminal cells) or an export of the whole circuit (SVG, PDF, PNG).

use crate::canvas::{with_alpha, Canvas, Path, Raster, Rgba, Vector};
use crate::label::{Label, Labels};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::f64::consts::PI;
use std::rc::Rc;
use std::time::Instant;

fn num(v: &Value, k: &str, d: f64) -> f64 {
    v.get(k).and_then(Value::as_f64).unwrap_or(d)
}

fn int(v: &Value, k: &str, d: i64) -> i64 {
    v.get(k).and_then(Value::as_f64).map_or(d, |f| f as i64)
}

fn text<'a>(v: &'a Value, k: &str) -> &'a str {
    v.get(k).and_then(Value::as_str).unwrap_or("")
}

/// A list field. Lua sends an empty table as `{}`, so anything else is empty.
fn list<'a>(v: &'a Value, k: &str) -> &'a [Value] {
    v.get(k).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

fn rgb(v: &Value) -> Option<Rgba> {
    let h = v.as_str()?.trim_start_matches('#');
    let c = |i: usize| u8::from_str_radix(h.get(i..i + 2)?, 16).ok().map(|b| b as f64 / 255.0);
    Some([c(0)?, c(2)?, c(4)?, 1.0])
}

struct Colors {
    fg: Rgba,
    err: Rgba,
    warn: Rgba,
    accent: Rgba,
    muted: Rgba,
}

impl Colors {
    fn read(o: &Value, defaults: [[f64; 3]; 5]) -> Self {
        let given = o.get("colors");
        let pick = |k: &str, d: Rgba| match given.and_then(|g| g.get(k)) {
            Some(v) if !v.is_null() => rgb(v).unwrap_or([0.8, 0.8, 0.8, 1.0]),
            _ => d,
        };
        let [fg, err, warn, accent, muted] = defaults.map(|[r, g, b]| [r, g, b, 1.0]);
        Colors {
            fg: pick("fg", fg),
            err: pick("err", err),
            warn: pick("warn", warn),
            accent: pick("accent", accent),
            muted: pick("muted", muted),
        }
    }
}

const BOXED_MEASURES: &[&str] = &["measure", "measuretab", "meterD"];
const TEXTISH: &[&str] = &["lstick", "rstick", "midstick", "text"];
const SMALL_LABEL: &[&str] = &["phase", "trash", "ground"];

struct Node {
    id: Value,
    r: i64,
    c: i64,
    k: String,
    label: String,
    open: bool,
    severe: bool,
    wires: i64,
    lab: Option<Rc<Label>>,
    w: f64,
    h: f64,
}

impl Node {
    fn textish(&self) -> bool {
        TEXTISH.contains(&self.k.as_str())
    }
}

struct Layout {
    s: f64,
    rows: i64,
    cols: i64,
    small: f64,
    gmin: f64,
    nodes: Vec<Node>,
    at: HashMap<(i64, i64), usize>,
    covered: HashMap<(i64, i64), usize>,
    xl: Vec<f64>,
    xr: Vec<f64>,
    cxs: Vec<f64>,
    cys: Vec<f64>,
    gap: f64,
    pitch: f64,
    w: f64,
    h: f64,
    // only columns inside these x are drawn (a cropped preview)
    vx0: f64,
    vx1: f64,
}

fn get(v: &[f64], i: i64) -> f64 {
    usize::try_from(i).ok().and_then(|i| v.get(i)).copied().unwrap_or(0.0)
}

impl Layout {
    fn xl(&self, c: i64) -> f64 {
        get(&self.xl, c)
    }
    fn xr(&self, c: i64) -> f64 {
        get(&self.xr, c)
    }
    fn cx(&self, c: i64) -> f64 {
        get(&self.cxs, c)
    }
    fn cy(&self, r: i64) -> f64 {
        get(&self.cys, r)
    }
    fn lw(&self) -> f64 {
        (0.8 * self.s).max(1.0)
    }

    fn node(&self, r: i64, c: i64) -> Option<&Node> {
        self.at.get(&(r, c)).map(|&i| &self.nodes[i])
    }

    /// x0, y0, x1, y1 of a node's box.
    fn node_box(&self, n: &Node) -> (f64, f64, f64, f64) {
        let last = (n.r + n.wires - 1).min(self.rows);
        let (w, h) = (n.w, n.h);
        let (mut y0, mut y1);
        if n.wires > 1 {
            if n.textish() {
                y0 = self.cy(n.r) - self.pitch * 0.38;
                y1 = self.cy(last) + self.pitch * 0.38;
            } else {
                y0 = self.cy(n.r) - h.max(self.gmin) / 2.0;
                y1 = self.cy(last) + h.max(self.gmin) / 2.0;
                if y1 - y0 < h {
                    let mid = (y0 + y1) / 2.0;
                    (y0, y1) = (mid - h / 2.0, mid + h / 2.0);
                }
            }
        } else {
            (y0, y1) = (self.cy(n.r) - h / 2.0, self.cy(n.r) + h / 2.0);
        }
        let (x0, x1) = match n.k.as_str() {
            "lstick" => (self.xr(n.c) - w, self.xr(n.c)),
            "rstick" => (self.xl(n.c), self.xl(n.c) + w),
            _ => (self.cx(n.c) - w / 2.0, self.cx(n.c) + w / 2.0),
        };
        (x0, y0, x1, y1)
    }

    /// Where a wire meets cell (r, c), coming in from the left or going out.
    fn wire_x(&self, r: i64, c: i64, going_in: bool) -> f64 {
        let n = self.node(r, c).or_else(|| {
            let cov = self.covered.get(&(r, c)).map(|&i| &self.nodes[i])?;
            cov.textish().then_some(cov)
        });
        match n {
            Some(n) if n.textish() => {
                let (x0, _, x1, _) = self.node_box(n);
                if going_in {
                    x0 - 2.0 * self.s
                } else {
                    x1 + 2.0 * self.s
                }
            }
            _ => self.cx(c),
        }
    }
}

#[derive(Default)]
pub struct Renderer {
    labels: Labels,
}

impl Renderer {
    /// Typeset a few labels, so the fonts are read before the first frame.
    pub fn warmup(&mut self) {
        for tex in [r"R_z(\theta)", r"\ket{0}", "H", r"\sqrt{X}", r"U^\dagger"] {
            self.labels.get(tex, "math", 15.0);
        }
        self.labels.get("ancilla $q_0$", "text", 15.0);
    }

    pub fn handle(&mut self, req: &Value) -> Result<Value, String> {
        let circ = req.get("circuit").ok_or("the request has no circuit")?;
        let o = req.get("opts").unwrap_or(&Value::Null);
        if req.get("cmd").and_then(Value::as_str) == Some("export") {
            self.export(circ, o)
        } else {
            self.render(circ, o)
        }
    }

    fn layout(&mut self, circ: &Value, s: f64) -> Layout {
        let (rows, cols) = (int(circ, "nrows", 0), int(circ, "ncols", 0));
        let (fs, small) = (12.0 * s, 9.5 * s);
        let (pad_x, pad_y, gmin) = (6.0 * s, 4.0 * s, 22.0 * s);

        let mut nodes: Vec<Node> = Vec::new();
        let mut at = HashMap::new();
        for v in list(circ, "nodes") {
            let k = text(v, "k").to_string();
            let mut raw = text(v, "label").to_string();
            let mut mode = v.get("mode").and_then(Value::as_str).unwrap_or("math").to_string();
            if (k == "unknown" || k == "unsupported") && raw.trim().is_empty() {
                let name = v.get("name").and_then(Value::as_str).filter(|n| !n.is_empty()).unwrap_or("?");
                raw = format!(r"$\backslash${name}");
                mode = "text".into();
            }
            let size = if SMALL_LABEL.contains(&k.as_str()) { small } else { fs };
            let lab = (!raw.trim().is_empty()).then(|| self.labels.get(&raw, &mode, size));
            let (lw, lh) = lab.as_ref().map_or((0.0, 0.0), |l| (l.w, l.h));
            let wires = int(v, "wires", 1).max(1);
            let (w, h) = match k.as_str() {
                "gate" | "unknown" | "unsupported" | "measure" | "measuretab" | "meterD" => {
                    let extra = if BOXED_MEASURES.contains(&k.as_str()) { 6.0 * s } else { 0.0 };
                    ((lw + 2.0 * pad_x + extra).max(gmin), (lh + 2.0 * pad_y).max(gmin))
                }
                "meter" => (28.0 * s, 20.0 * s),
                "ctrl" | "phase" => (7.0 * s, 7.0 * s),
                "targ" => (15.0 * s, 15.0 * s),
                "targX" => (10.0 * s, 10.0 * s),
                "lstick" | "rstick" => (lw + 5.0 * s + if wires > 1 { 9.0 * s } else { 0.0 }, lh),
                "midstick" => (lw + 8.0 * s, lh),
                "text" => (lw + 4.0 * s, lh),
                "trash" | "ground" => (14.0 * s, 14.0 * s),
                _ => (0.0, 0.0),
            };
            let node = Node {
                id: v.get("id").cloned().unwrap_or(Value::Null),
                r: int(v, "r", 0),
                c: int(v, "c", 0),
                k,
                label: text(v, "label").to_string(),
                open: v.get("open").and_then(Value::as_bool).unwrap_or(false),
                severe: v.get("severe").and_then(Value::as_bool).unwrap_or(false),
                wires,
                lab,
                w,
                h,
            };
            // one node per cell; a later one replaces an earlier one
            match at.get(&(node.r, node.c)) {
                Some(&i) => nodes[i] = node,
                None => {
                    at.insert((node.r, node.c), nodes.len());
                    nodes.push(node);
                }
            }
        }

        // columns
        let n = (cols.max(0) + 2) as usize;
        let mut colw = vec![0.0f64; n];
        for nd in &nodes {
            if (1..=cols).contains(&nd.c) {
                colw[nd.c as usize] = colw[nd.c as usize].max(nd.w);
            }
        }
        let (gap, margin) = (14.0 * s, 8.0 * s);
        let (mut xl, mut xr, mut cxs) = (vec![0.0; n], vec![0.0; n], vec![0.0; n]);
        let mut x = margin;
        for c in 1..=cols.max(0) as usize {
            let w = colw[c].max(10.0 * s);
            (xl[c], xr[c], cxs[c]) = (x, x + w, x + w / 2.0);
            x += w + gap;
        }
        let width = x - gap + margin;

        // rows
        let mut tallest = gmin;
        for nd in &nodes {
            if nd.wires == 1 && !nd.textish() {
                tallest = tallest.max(nd.h);
            }
        }
        let pitch = (tallest + 12.0 * s).max(32.0 * s);
        let mut top = margin;
        let has_top_label = list(circ, "slices").iter().any(|g| !text(g, "label").trim().is_empty())
            || list(circ, "groups").iter().any(|g| !text(g, "label").trim().is_empty() && int(g, "r", 0) == 1)
            || nodes.iter().any(|nd| (nd.k == "phase" || nd.k == "meter") && !nd.label.is_empty() && nd.r == 1);
        if has_top_label {
            top += small * 1.4 + 4.0 * s;
        }
        let cys: Vec<f64> = (0..rows.max(0) + 2).map(|r| top + pitch * (r as f64 - 0.5)).collect();
        let mut bottom = top + pitch * rows as f64 + margin;
        if nodes.iter().any(|nd| (nd.k == "trash" || nd.k == "ground") && !nd.label.is_empty()) {
            bottom += small * 1.4;
        }

        // multi-row nodes cover the cells below them
        let mut covered = HashMap::new();
        for (i, nd) in nodes.iter().enumerate() {
            if nd.wires > 1 {
                for rr in nd.r + 1..=(nd.r + nd.wires - 1).min(rows) {
                    covered.insert((rr, nd.c), i);
                }
            }
        }

        Layout {
            s,
            rows,
            cols,
            small,
            gmin,
            nodes,
            at,
            covered,
            xl,
            xr,
            cxs,
            cys,
            gap,
            pitch,
            w: width,
            h: bottom,
            vx0: -1e9,
            vx1: 1e9,
        }
    }

    fn bad(l: &Layout) -> Vec<Value> {
        l.nodes
            .iter()
            .filter_map(|n| {
                let lab = n.lab.as_ref()?;
                (!lab.ok).then(|| json!({"id": n.id, "r": n.r, "c": n.c, "msg": lab.error}))
            })
            .collect()
    }

    fn render(&mut self, circ: &Value, o: &Value) -> Result<Value, String> {
        let t0 = Instant::now();
        let base = num(o, "scale", 1.3);
        let max_w = num(o, "max_w", 1600.0).floor().max(50.0);
        let max_h = num(o, "max_h", 600.0).floor().max(30.0);
        let focus = o.get("focus").and_then(Value::as_array).filter(|f| f.len() >= 2);
        let (fr, fc) =
            focus.map_or((0, 0), |f| (f[0].as_f64().unwrap_or(0.0) as i64, f[1].as_f64().unwrap_or(0.0) as i64));
        let col = Colors::read(
            o,
            [[0.85, 0.87, 0.91], [0.94, 0.33, 0.31], [0.92, 0.72, 0.29], [0.40, 0.65, 0.95], [0.55, 0.57, 0.62]],
        );
        let out = o.get("out").and_then(Value::as_str).ok_or("opts.out is missing")?;

        let mut l = self.layout(circ, base);
        // shrink (to 75% at most) only if that makes it all fit; else crop
        // around the cursor
        let mut s = base;
        if l.w > max_w && l.w * 0.75 <= max_w {
            s = base * max_w / l.w;
        }
        if l.h > max_h {
            s = s.min(base * (max_h / l.h).max(0.6));
        }
        if s != base {
            l = self.layout(circ, s);
        }

        let (vw, vh) = (l.w.min(max_w), l.h.min(max_h));
        let (mut x0, mut y0) = (0.0, 0.0);
        if l.w > vw {
            let fx = if (1..=l.cols).contains(&fc) { l.cx(fc) } else { 0.0 };
            x0 = (fx - vw / 2.0).max(0.0).min(l.w - vw);
        }
        if l.h > vh {
            let fy = if (1..=l.rows).contains(&fr) { l.cy(fr) } else { 0.0 };
            y0 = (fy - vh / 2.0).max(0.0).min(l.h - vh);
        }
        let (mut w, mut h) = (vw.ceil(), vh.ceil());
        let (mut ox, mut oy) = (0.0, 0.0);
        let mut cells = Value::Null;
        let mut cell_rows = Value::Null;
        if let Some(cell) = o.get("cell").and_then(Value::as_array).filter(|c| c.len() >= 2) {
            // pad to whole terminal cells so kitty doesn't stretch the image
            let cw = cell[0].as_f64().unwrap_or(10.0).max(1.0);
            let ch = cell[1].as_f64().unwrap_or(20.0).max(1.0);
            let (nc, nr) = ((vw / cw).ceil().max(1.0), (vh / ch).ceil().max(1.0));
            w = (nc * cw).floor().max(1.0);
            h = (nr * ch).floor().max(1.0);
            (ox, oy) = ((w - vw) / 2.0, (h - vh) / 2.0);
            (cells, cell_rows) = (json!(nc as i64), json!(nr as i64));
        }
        (l.vx0, l.vx1) = (x0 - l.gap, x0 + vw + l.gap);

        let mut cv = Raster::new(w as u32, h as u32)?;
        cv.set_offset((ox - x0).round(), (oy - y0).round());
        self.draw(&mut cv, &l, circ, &col, fr, fc);
        cv.set_offset(0.0, 0.0);
        let hidden = [
            (1..=l.cols).filter(|&c| l.cx(c) < x0).count(),
            (1..=l.cols).filter(|&c| l.cx(c) > x0 + vw).count(),
            (1..=l.rows).filter(|&r| l.cy(r) < y0).count(),
            (1..=l.rows).filter(|&r| l.cy(r) > y0 + vh).count(),
        ];
        self.draw_crop_badges(&mut cv, &l, &col, hidden, w, h);
        cv.write_png(out, true)?;

        Ok(json!({
            "path": out,
            "w": w as i64,
            "h": h as i64,
            "cols": cells,
            "rows": cell_rows,
            "scale": s,
            "hidden": hidden,
            "bad": Self::bad(&l),
            "ms": (t0.elapsed().as_secs_f64() * 10000.0).round() / 10.0,
        }))
    }

    /// The whole circuit to an SVG, PDF or PNG file, by extension: no cursor,
    /// no problem marks, no cropping.
    fn export(&mut self, circ: &Value, o: &Value) -> Result<Value, String> {
        let t0 = Instant::now();
        let mut circ = circ.clone();
        circ["marks"] = json!([]);
        let out = o.get("out").and_then(Value::as_str).ok_or("opts.out is missing")?;
        let fmt = match out.rsplit_once('.') {
            Some((_, ext)) if !ext.contains('/') => ext.to_lowercase(),
            _ => "svg".into(),
        };
        if !["svg", "pdf", "png"].contains(&fmt.as_str()) {
            return Err(format!("can't export .{fmt}: use .svg, .pdf or .png"));
        }
        let col =
            Colors::read(o, [[0.0; 3], [0.80, 0.15, 0.15], [0.75, 0.50, 0.05], [0.20, 0.45, 0.85], [0.45, 0.45, 0.45]]);
        let bg = o.get("background").and_then(rgb);
        // SVG and PDF units are points; a PNG is drawn `density` times larger
        let density = if fmt == "png" { num(o, "density", 3.0) } else { 1.0 };
        let s = num(o, "scale", 1.0) * density;
        let l = self.layout(&circ, s);
        let pad = 6.0 * s;
        let (w, h) = ((l.w + 2.0 * pad).ceil(), (l.h + 2.0 * pad).ceil());
        if fmt == "png" {
            let mut cv = Raster::new(w as u32, h as u32)?;
            if let Some(bg) = bg {
                cv.paint_all(bg);
            }
            cv.fill = Some(bg.unwrap_or([1.0; 4]));
            cv.set_offset(pad, pad);
            self.draw(&mut cv, &l, &circ, &col, 0, 0);
            cv.write_png(out, false)?;
        } else {
            let mut cv = Vector::new(w, h, bg);
            cv.set_offset(pad, pad);
            self.draw(&mut cv, &l, &circ, &col, 0, 0);
            let data = if fmt == "svg" { cv.svg().into_bytes() } else { cv.pdf() };
            std::fs::write(out, data).map_err(|e| format!("{out}: {e}"))?;
        }
        Ok(json!({
            "path": out,
            "w": w as i64,
            "h": h as i64,
            "format": fmt,
            "bad": Self::bad(&l),
            "ms": (t0.elapsed().as_secs_f64() * 10000.0).round() / 10.0,
        }))
    }

    /// Draw a label centred on (x, y) ('c'), or with its left ('l') or right
    /// ('r') middle there.
    fn label(cv: &mut dyn Canvas, lab: Option<&Rc<Label>>, x: f64, y: f64, c: Rgba, anchor: char) {
        let Some(lab) = lab.filter(|l| !l.is_empty()) else {
            return;
        };
        let px = match anchor {
            'l' => x,
            'r' => x - lab.w,
            _ => x - lab.w / 2.0,
        };
        lab.draw(cv, px, y - lab.h / 2.0, c);
    }

    /// A curly brace with its point at x_tip; d = +1 opens right ({), -1 left (}).
    fn brace(x_tip: f64, y0: f64, y1: f64, width: f64, d: f64) -> Path {
        let xa = x_tip + d * width; // arm ends
        let xm = x_tip + d * width / 2.0; // the brace's spine
        let m = (y0 + y1) / 2.0;
        let c = ((y1 - y0) * 0.18).min(width);
        let mut p = Path::new();
        p.move_to(xa, y0)
            .curve_to(xm, y0, xm, y0, xm, y0 + c)
            .line_to(xm, m - c)
            .curve_to(xm, m, xm, m, x_tip, m)
            .curve_to(xm, m, xm, m, xm, m + c)
            .line_to(xm, y1 - c)
            .curve_to(xm, y1, xm, y1, xa, y1);
        p
    }

    /// A bundle's slash across a wire at (x, y).
    fn slash(x: f64, y: f64, s: f64) -> Path {
        let mut p = Path::new();
        p.move_to(x - 3.0 * s, y + 5.0 * s).line_to(x + 3.0 * s, y - 5.0 * s);
        p
    }

    fn hwire(cv: &mut dyn Canvas, l: &Layout, x1: f64, x2: f64, y: f64, t: &str, c: Rgba) {
        if t == "n" || x2 <= x1 {
            return;
        }
        let s = l.s;
        let mut p = Path::new();
        if t == "c" {
            for dy in [-1.3 * s, 1.3 * s] {
                p.move_to(x1, y + dy).line_to(x2, y + dy);
            }
        } else {
            p.move_to(x1, y).line_to(x2, y);
        }
        cv.stroke(&p, c, l.lw(), &[]);
        if t == "b" {
            cv.stroke(&Self::slash((x1 + x2) / 2.0, y, s), c, l.lw(), &[]);
        }
    }

    fn draw(&mut self, cv: &mut dyn Canvas, l: &Layout, circ: &Value, col: &Colors, fr: i64, fc: i64) {
        let s = l.s;
        let fg = col.fg;
        let lw = l.lw();

        // 1. horizontal wires: each cell draws the wire coming in from its left
        for (r, row) in list(circ, "rows").iter().enumerate() {
            let r = r as i64 + 1;
            let segs = list(row, "segs");
            for c in 2..=int(row, "len", 0) {
                if l.cx(c) < l.vx0 || l.cx(c - 1) > l.vx1 {
                    continue;
                }
                let t = segs.get((c - 1) as usize).and_then(Value::as_str).unwrap_or("q");
                Self::hwire(cv, l, l.wire_x(r, c - 1, false), l.wire_x(r, c, true), l.cy(r), t, fg);
            }
        }
        for hl in list(circ, "hlines") {
            let (r, c1, c2) = (int(hl, "r", 0), int(hl, "c1", 1).max(1), int(hl, "c2", 0));
            if (1..=l.rows).contains(&r) && c1 <= l.cols {
                let c2 = c2.min(l.cols);
                let x2 = if c2 >= 1 { l.cx(c2) } else { l.cx(1) };
                let t = hl.get("t").and_then(Value::as_str).unwrap_or("q");
                Self::hwire(cv, l, l.cx(c1), x2, l.cy(r), t, fg);
            }
        }

        // 2. vertical lines (controls, swaps, \vqw)
        for v in list(circ, "vlines") {
            let (r, c, to) = (int(v, "r", 0), int(v, "c", 0), int(v, "to", 0));
            if !((1..=l.rows).contains(&r) && (1..=l.rows).contains(&to) && (1..=l.cols).contains(&c)) {
                continue;
            }
            let x = l.cx(c);
            let offs: &[f64] = if text(v, "t") == "c" { &[-1.3 * s, 1.3 * s] } else { &[0.0] };
            let mut p = Path::new();
            for dx in offs {
                p.move_to(x + dx, l.cy(r)).line_to(x + dx, l.cy(to));
            }
            cv.stroke(&p, fg, lw, &[]);
        }

        // 3. bundle slashes
        for b in list(circ, "bundles") {
            let (r, c) = (int(b, "r", 0), int(b, "c", 0));
            if !((1..=l.rows).contains(&r) && (2..=l.cols).contains(&c)) {
                continue;
            }
            let xm = (l.wire_x(r, c - 1, false) + l.wire_x(r, c, true)) / 2.0;
            let y = l.cy(r);
            cv.stroke(&Self::slash(xm, y, s), fg, lw, &[]);
            let lab = self.labels.get(text(b, "label"), "text", l.small);
            Self::label(cv, Some(&lab), xm + 3.0 * s, y - 6.0 * s - lab.h / 2.0, fg, 'l');
        }

        // 4. nodes
        for n in &l.nodes {
            if l.xr(n.c) < l.vx0 || l.xl(n.c) > l.vx1 {
                continue;
            }
            Self::draw_node(cv, l, n, col);
        }

        // 5. slices and gate groups
        for sl in list(circ, "slices") {
            let c = int(sl, "c", 0);
            if !(1..=l.cols).contains(&c) {
                continue;
            }
            let x = if c < l.cols { (l.xr(c) + l.xl(c + 1)) / 2.0 } else { l.xr(c) + l.gap / 2.0 };
            let y_top = l.cy(1) - l.pitch / 2.0;
            let mut p = Path::new();
            p.move_to(x, y_top).line_to(x, l.cy(l.rows) + l.pitch / 2.0 - 2.0 * s);
            cv.stroke(&p, col.muted, lw, &[4.0 * s, 3.0 * s]);
            let lab = self.labels.get(text(sl, "label"), "text", l.small);
            Self::label(cv, Some(&lab), x, y_top - lab.h / 2.0 - 2.0 * s, fg, 'c');
        }
        for g in list(circ, "groups") {
            let (r, c) = (int(g, "r", 0), int(g, "c", 0));
            if !((1..=l.rows).contains(&r) && (1..=l.cols).contains(&c)) {
                continue;
            }
            let r2 = (r + int(g, "wires", 1).max(1) - 1).min(l.rows);
            let c2 = (c + int(g, "steps", 1).max(1) - 1).min(l.cols);
            let (gx0, gx1) = (l.xl(c) - 5.0 * s, l.xr(c2) + 5.0 * s);
            let (gy0, gy1) = (l.cy(r) - l.pitch / 2.0 + 3.0 * s, l.cy(r2) + l.pitch / 2.0 - 3.0 * s);
            let mut p = Path::new();
            p.rounded(gx0, gy0, gx1, gy1, 4.0 * s);
            cv.stroke(&p, col.muted, lw, &[4.0 * s, 3.0 * s]);
            let lab = self.labels.get(text(g, "label"), "text", l.small);
            Self::label(cv, Some(&lab), (gx0 + gx1) / 2.0, gy0 - lab.h / 2.0 - s, fg, 'c');
        }

        // 6. behind everything: problem cells, then the cursor's column
        let marks: Vec<(i64, i64, i64)> = list(circ, "marks")
            .iter()
            .map(|m| (int(m, "r", 0), int(m, "c", 0), int(m, "sev", 2)))
            .filter(|&(r, c, _)| (1..=l.rows).contains(&r) && (1..=l.cols).contains(&c))
            .collect();
        let cell_box = |r: i64, c: i64, inset: f64| {
            let mut p = Path::new();
            p.rounded(
                l.xl(c) - l.gap / 2.0 + inset,
                l.cy(r) - l.pitch / 2.0 + inset,
                l.xr(c) + l.gap / 2.0 - inset,
                l.cy(r) + l.pitch / 2.0 - inset,
                4.0 * s,
            );
            p
        };
        for &(r, c, sev) in &marks {
            cv.fill_behind(&cell_box(r, c, s), with_alpha(if sev == 1 { col.err } else { col.warn }, 0.22));
        }
        let focus_col = (1..=l.cols).contains(&fc);
        if focus_col {
            let mut p = Path::new();
            p.rect(l.xl(fc) - l.gap / 2.0, 0.0, l.xr(fc) - l.xl(fc) + l.gap, l.h);
            cv.fill_behind(&p, with_alpha(col.accent, 0.10));
        }
        if focus_col && (1..=l.rows).contains(&fr) {
            cv.stroke(&cell_box(fr, fc, 1.5 * s), with_alpha(col.accent, 0.9), (1.2 * s).max(1.0), &[]);
        }
        for &(r, c, sev) in &marks {
            if (r, c) != (fr, fc) {
                let ink = with_alpha(if sev == 1 { col.err } else { col.warn }, 0.85);
                cv.stroke(&cell_box(r, c, s), ink, s.max(1.0), &[3.0 * s, 2.0 * s]);
            }
        }
    }

    fn draw_node(cv: &mut dyn Canvas, l: &Layout, n: &Node, col: &Colors) {
        let (s, lw) = (l.s, l.lw());
        let fg = col.fg;
        let lab = n.lab.as_ref();
        let (x0, y0, x1, y1) = l.node_box(n);
        let (cx, cy) = ((x0 + x1) / 2.0, (y0 + y1) / 2.0);
        let mut rect = Path::new();
        rect.rect(x0, y0, x1 - x0, y1 - y0);

        match n.k.as_str() {
            "gate" => {
                cv.clear(&rect);
                cv.stroke(&rect, fg, lw, &[]);
                Self::label(cv, lab, cx, cy, fg, 'c');
            }
            "unknown" | "unsupported" => {
                let rgb = match (n.k.as_str(), n.severe) {
                    ("unknown", true) => col.err,
                    ("unknown", false) => col.warn,
                    _ => col.muted,
                };
                cv.clear(&rect);
                cv.stroke(&rect, rgb, lw, &[3.0 * s, 2.0 * s]);
                Self::label(cv, lab, cx, cy, rgb, 'c');
            }
            "meter" => {
                cv.clear(&rect);
                cv.stroke(&rect, fg, lw, &[]);
                let h = y1 - y0;
                let (ax, ay, rad) = (cx, y1 - h * 0.18, h * 0.55);
                let mut p = Path::new();
                p.arc(ax, ay, rad, PI * 1.15, PI * 1.85);
                cv.stroke(&p, fg, lw, &[]);
                let ang = -PI * 0.27;
                let mut p = Path::new();
                p.move_to(ax, ay).line_to(ax + rad * 1.15 * ang.cos(), ay + rad * 1.15 * ang.sin());
                cv.stroke(&p, fg, lw, &[]);
                if let Some(lb) = lab {
                    Self::label(cv, Some(lb), cx, y0 - lb.h / 2.0 - 2.0 * s, fg, 'c');
                }
            }
            "measure" | "measuretab" | "meterD" => {
                let h = y1 - y0;
                let mut p = Path::new();
                match n.k.as_str() {
                    "measure" => {
                        p.rounded(x0, y0, x1, y1, h / 2.0);
                    }
                    "measuretab" => {
                        p.move_to(x0 + h * 0.35, y0)
                            .line_to(x1, y0)
                            .line_to(x1, y1)
                            .line_to(x0 + h * 0.35, y1)
                            .line_to(x0, cy)
                            .close();
                    }
                    _ => {
                        p.move_to(x0, y0)
                            .line_to(x1 - h / 2.0, y0)
                            .arc(x1 - h / 2.0, cy, h / 2.0, -PI / 2.0, PI / 2.0)
                            .line_to(x0, y1)
                            .close();
                    }
                }
                cv.clear(&p);
                cv.stroke(&p, fg, lw, &[]);
                Self::label(cv, lab, cx, cy, fg, 'c');
            }
            "ctrl" => {
                let mut p = Path::new();
                p.circle(cx, cy, 3.3 * s);
                if n.open {
                    cv.clear(&p);
                    cv.stroke(&p, fg, lw, &[]);
                } else {
                    cv.fill(&p, fg, false);
                }
            }
            "phase" => {
                let mut p = Path::new();
                p.circle(cx, cy, 3.3 * s);
                cv.fill(&p, fg, false);
                if let Some(lb) = lab {
                    Self::label(cv, Some(lb), cx + 4.0 * s, cy - 4.0 * s - lb.h / 2.0, fg, 'l');
                }
            }
            "targ" => {
                let rad = 7.0 * s;
                let mut p = Path::new();
                p.circle(cx, cy, rad);
                cv.clear(&p);
                p.move_to(cx - rad, cy).line_to(cx + rad, cy);
                p.move_to(cx, cy - rad).line_to(cx, cy + rad);
                cv.stroke(&p, fg, lw, &[]);
            }
            "targX" => {
                let d = 4.5 * s;
                let mut p = Path::new();
                p.move_to(cx - d, cy - d).line_to(cx + d, cy + d);
                p.move_to(cx - d, cy + d).line_to(cx + d, cy - d);
                cv.stroke(&p, fg, lw, &[]);
            }
            "lstick" => {
                let brace_w = if n.wires > 1 { 6.0 * s } else { 0.0 };
                let shift = if brace_w > 0.0 { brace_w + 3.0 * s } else { 0.0 };
                Self::label(cv, lab, x1 - 3.0 * s - shift, cy, fg, 'r');
                if brace_w > 0.0 {
                    cv.stroke(&Self::brace(x1 - 3.0 * s - brace_w, y0, y1, brace_w, 1.0), fg, lw, &[]);
                }
            }
            "rstick" => {
                let brace_w = if n.wires > 1 { 6.0 * s } else { 0.0 };
                let shift = if brace_w > 0.0 { brace_w + 3.0 * s } else { 0.0 };
                if brace_w > 0.0 {
                    cv.stroke(&Self::brace(x0 + 2.0 * s + brace_w, y0, y1, brace_w, -1.0), fg, lw, &[]);
                }
                Self::label(cv, lab, x0 + 3.0 * s + shift, cy, fg, 'l');
            }
            "midstick" | "text" => Self::label(cv, lab, cx, cy, fg, 'c'),
            "trash" | "ground" => {
                let ty = l.cy(n.r);
                let mut p = Path::new();
                if n.k == "ground" {
                    // three bars of falling height where the wire ends
                    for (i, half) in [6.0, 4.0, 2.0].into_iter().enumerate() {
                        let xx = cx - 3.0 * s + i as f64 * 3.0 * s;
                        p.move_to(xx, ty - half * s).line_to(xx, ty + half * s);
                    }
                } else {
                    p.move_to(cx - 5.0 * s, ty - 6.0 * s).line_to(cx + 5.0 * s, ty - 6.0 * s);
                    p.move_to(cx - 4.0 * s, ty - 6.0 * s)
                        .line_to(cx - 3.0 * s, ty + 6.0 * s)
                        .line_to(cx + 3.0 * s, ty + 6.0 * s)
                        .line_to(cx + 4.0 * s, ty - 6.0 * s);
                }
                cv.stroke(&p, fg, lw, &[]);
                if let Some(lb) = lab {
                    Self::label(cv, Some(lb), cx, ty + 8.0 * s + lb.h / 2.0, fg, 'c');
                }
            }
            _ => {}
        }
    }

    /// Mark the edges where columns or rows are cut off, with their count.
    fn draw_crop_badges(&mut self, cv: &mut dyn Canvas, l: &Layout, col: &Colors, hidden: [usize; 4], w: f64, h: f64) {
        let s = l.s;
        for (count, side) in hidden.into_iter().zip(['l', 'r', 't', 'b']) {
            if count == 0 {
                continue;
            }
            let txt = match side {
                'l' => format!(r"$\blacktriangleleft$ {count}"),
                'r' => format!(r"{count} $\blacktriangleright$"),
                't' => format!(r"$\blacktriangle$ {count}"),
                _ => format!(r"$\blacktriangledown$ {count}"),
            };
            let lab = self.labels.get(&txt, "text", l.small);
            let pad = 4.0 * s;
            let (bw, bh) = (lab.w + 2.0 * pad, lab.h + pad);
            let (bx, by) = match side {
                'l' => (2.0 * s, 2.0 * s),
                'r' => (w - bw - 2.0 * s, 2.0 * s),
                't' => ((w - bw) / 2.0, 2.0 * s),
                _ => ((w - bw) / 2.0, h - bh - 2.0 * s),
            };
            let mut p = Path::new();
            p.rounded(bx, by, bx + bw, by + bh, bh / 2.0);
            cv.fill(&p, with_alpha(col.accent, 0.30), false);
            Self::label(cv, Some(&lab), bx + bw / 2.0, by + bh / 2.0, col.fg, 'c');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> String {
        let dir = std::env::temp_dir().join(format!("quantikz-render-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join(name).to_string_lossy().into_owned()
    }

    fn circuit(rows: Value, nodes: Value, vlines: Value) -> Value {
        let n = rows.as_array().unwrap().len();
        let cols = rows.as_array().unwrap().iter().map(|r| r["len"].as_i64().unwrap()).max().unwrap();
        json!({"nrows": n, "ncols": cols, "rows": rows, "nodes": nodes, "vlines": vlines,
               "hlines": {}, "bundles": {}, "slices": {}, "groups": {}, "marks": {}})
    }

    fn bell() -> Value {
        let row = json!({"len": 4, "segs": ["", "q", "q", "q"]});
        circuit(
            json!([row, row]),
            json!([
                {"id": 1, "r": 1, "c": 1, "k": "lstick", "label": r"$\ket{0}$", "mode": "text"},
                {"id": 2, "r": 1, "c": 2, "k": "gate", "label": "H", "mode": "math"},
                {"id": 3, "r": 1, "c": 3, "k": "ctrl"},
                {"id": 4, "r": 1, "c": 4, "k": "meter", "label": ""},
                {"id": 5, "r": 2, "c": 1, "k": "lstick", "label": r"$\ket{0}$", "mode": "text"},
                {"id": 6, "r": 2, "c": 3, "k": "targ"},
                {"id": 7, "r": 2, "c": 4, "k": "meter", "label": ""},
            ]),
            json!([{"r": 1, "c": 3, "to": 2, "t": "q"}]),
        )
    }

    fn wide(cols: i64, rows: i64) -> Value {
        let mut nodes = vec![];
        let mut id = 0;
        for r in 1..=rows {
            id += 1;
            nodes.push(json!({"id": id, "r": r, "c": 1, "k": "lstick", "label": format!("$q_{r}$"), "mode": "text"}));
            for c in 2..=cols {
                if (r + c) % 3 == 0 {
                    id += 1;
                    nodes.push(json!({"id": id, "r": r, "c": c, "k": "gate", "label": r"R_z(\theta)", "mode": "math"}));
                }
            }
        }
        let mut segs = vec![json!("")];
        segs.extend((1..cols).map(|_| json!("q")));
        let row = json!({"len": cols, "segs": segs});
        circuit(Value::Array((0..rows).map(|_| row.clone()).collect()), Value::Array(nodes), json!({}))
    }

    fn req(c: Value, out: &str, extra: Value) -> Value {
        let mut o = json!({"scale": 1.3, "max_w": 1600, "max_h": 600, "out": tmp(out)});
        for (k, v) in extra.as_object().unwrap() {
            o[k] = v.clone();
        }
        json!({"circuit": c, "opts": o})
    }

    fn read_png(path: &str) -> (u32, u32, Vec<u8>) {
        let dec = png::Decoder::new(std::fs::File::open(path).unwrap());
        let mut r = dec.read_info().unwrap();
        let mut buf = vec![0; r.output_buffer_size()];
        let info = r.next_frame(&mut buf).unwrap();
        assert_eq!(info.color_type, png::ColorType::Rgba);
        buf.truncate(info.buffer_size());
        (info.width, info.height, buf)
    }

    #[test]
    fn renders_bell() {
        let out = Renderer::default().handle(&req(bell(), "bell.png", json!({}))).unwrap();
        let (w, h, px) = read_png(out["path"].as_str().unwrap());
        assert_eq!((w as i64, h as i64), (out["w"].as_i64().unwrap(), out["h"].as_i64().unwrap()));
        let clear = px.chunks(4).filter(|p| p[3] == 0).count() as f64 / (w * h) as f64;
        assert!(clear > 0.5, "background should be transparent, {clear}");
        assert!(px.chunks(4).any(|p| p[3] == 255), "something should be drawn");
        assert_eq!(out["bad"], json!([]));
    }

    #[test]
    fn long_circuit_is_cropped_around_the_cursor() {
        let out =
            Renderer::default().handle(&req(wide(60, 8), "wide.png", json!({"max_w": 900, "focus": [4, 40]}))).unwrap();
        assert!(out["w"].as_i64().unwrap() <= 900, "{out}");
        assert!(out["hidden"][0].as_i64().unwrap() > 0 && out["hidden"][1].as_i64().unwrap() > 0, "{out}");
        assert!((out["scale"].as_f64().unwrap() - 1.3).abs() < 1e-9, "a circuit that can't fit is not shrunk");
    }

    #[test]
    fn short_overflow_is_shrunk_to_fit() {
        let mut r = Renderer::default();
        let full = r.handle(&req(wide(12, 2), "full.png", json!({}))).unwrap()["w"].as_f64().unwrap();
        let out = r.handle(&req(wide(12, 2), "shrunk.png", json!({"max_w": (full * 0.85) as i64}))).unwrap();
        assert_eq!(out["hidden"], json!([0, 0, 0, 0]), "{out}");
        assert!(out["scale"].as_f64().unwrap() < 1.3, "{out}");
    }

    #[test]
    fn padded_to_whole_cells() {
        let out = Renderer::default().handle(&req(bell(), "cells.png", json!({"cell": [9.6, 21.0]}))).unwrap();
        let (cols, rows) = (out["cols"].as_f64().unwrap(), out["rows"].as_f64().unwrap());
        assert_eq!(out["w"].as_i64().unwrap(), (cols * 9.6).floor() as i64, "{out}");
        assert_eq!(out["h"].as_i64().unwrap(), (rows * 21.0).floor() as i64, "{out}");
    }

    #[test]
    fn unknown_labels_are_reported() {
        let row = json!({"len": 2, "segs": ["", "q"]});
        let c = circuit(
            json!([row]),
            json!([{"id": 9, "r": 1, "c": 2, "k": "gate", "label": r"\notacommand{x}", "mode": "math"}]),
            json!({}),
        );
        let out = Renderer::default().handle(&req(c, "bad.png", json!({}))).unwrap();
        assert_eq!(out["bad"][0]["id"], json!(9), "{out}");
        assert!(out["bad"][0]["msg"].as_str().unwrap().contains(r"\notacommand"), "{out}");
    }

    #[test]
    fn exports() {
        let mut r = Renderer::default();
        let export = |r: &mut Renderer, name: &str| {
            let q = json!({"cmd": "export", "circuit": bell(), "opts": {"out": tmp(name), "scale": 1, "density": 3}});
            r.handle(&q)
        };
        let svg = std::fs::read_to_string(export(&mut r, "e.svg").unwrap()["path"].as_str().unwrap()).unwrap();
        assert!(svg.contains("<path") && !svg.contains("<image"), "all vector");
        let pdf = std::fs::read(export(&mut r, "e.pdf").unwrap()["path"].as_str().unwrap()).unwrap();
        assert!(pdf.starts_with(b"%PDF-"));
        let png = export(&mut r, "e.png").unwrap();
        let (w, _, _) = read_png(png["path"].as_str().unwrap());
        assert!(w > 300, "drawn at 3 pixels per point: {w}");
        let err = export(&mut r, "e.jpg").unwrap_err();
        assert!(err.contains("can't export .jpg"), "{err}");
    }

    #[test]
    fn timing() {
        let mut r = Renderer::default();
        let median = |r: &mut Renderer, q: &Value| {
            r.handle(q).unwrap();
            let mut ts: Vec<f64> = (0..5)
                .map(|_| {
                    let t = Instant::now();
                    r.handle(q).unwrap();
                    t.elapsed().as_secs_f64() * 1000.0
                })
                .collect();
            ts.sort_by(f64::total_cmp);
            ts[2]
        };
        let big = median(&mut r, &req(wide(60, 8), "t1.png", json!({"max_w": 1900, "focus": [2, 5]})));
        let small = median(&mut r, &req(bell(), "t2.png", json!({"focus": [1, 2]})));
        println!("redraw: Bell {small:.1} ms, 8x60 {big:.1} ms");
        if std::env::var_os("CI").is_none() && !cfg!(debug_assertions) {
            assert!(small < 30.0 && big < 150.0, "Bell {small:.1} ms, 8x60 {big:.1} ms");
        }
    }
}
