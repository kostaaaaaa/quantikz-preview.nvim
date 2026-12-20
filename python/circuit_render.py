#!/usr/bin/env python3
"""Circuit renderer for quantikz-preview: one long-lived process per Neovim,
one JSON request per line on stdin and one reply per line on stdout. Drawn
with cairo; labels typeset by matplotlib's mathtext, so no TeX run.

By hand:  python3 circuit_render.py --once request.json
"""

import json
import logging
import math
import re
import sys
import time
import traceback
import warnings

warnings.filterwarnings("ignore")
logging.disable(logging.WARNING)  # matplotlib's font-fallback chatter

import cairo  # noqa: E402
import matplotlib  # noqa: E402
import numpy as np  # noqa: E402

matplotlib.use("Agg")
from matplotlib import rcParams  # noqa: E402
from matplotlib.font_manager import FontProperties  # noqa: E402
from matplotlib.mathtext import MathTextParser  # noqa: E402

rcParams["mathtext.fontset"] = "cm"
rcParams["axes.formatter.use_mathtext"] = True

# ------------------------------------------------------------------ labels


def _read_group(s, i):
    """s[i] == '{': return (inside, index after the closing brace)."""
    depth, j = 0, i
    while j < len(s):
        ch = s[j]
        if ch == "\\":
            j += 2
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return s[i + 1 : j], j + 1
        j += 1
    return s[i + 1 :], len(s)


def _read_arg(s, i):
    while i < len(s) and s[i].isspace():
        i += 1
    if i >= len(s):
        return "", i
    if s[i] == "{":
        return _read_group(s, i)
    if s[i] == "\\":
        m = re.match(r"\\([A-Za-z]+|.)", s[i:])
        return m.group(0), i + len(m.group(0))
    return s[i], i + 1


def _sub_cmd(s, name, nargs, fn):
    pat = re.compile(r"\\" + name + r"(?![A-Za-z])")
    out, i = [], 0
    while True:
        m = pat.search(s, i)
        if not m:
            out.append(s[i:])
            return "".join(out)
        out.append(s[i : m.start()])
        j, args = m.end(), []
        for _ in range(nargs):
            a, j = _read_arg(s, j)
            args.append(a)
        out.append(fn(*args))
        i = j


# LaTeX that mathtext does not know, rewritten into what it does.
_REWRITES = [
    ("ket", 1, lambda a: "|" + a + r"\rangle "),
    ("bra", 1, lambda a: r"\langle " + a + "|"),
    ("braket", 2, lambda a, b: r"\langle " + a + "|" + b + r"\rangle "),
    ("ketbra", 2, lambda a, b: "|" + a + r"\rangle\langle " + b + "|"),
    ("proj", 1, lambda a: "|" + a + r"\rangle\langle " + a + "|"),
    ("tfrac", 2, lambda a, b: r"\frac{" + a + "}{" + b + "}"),
    ("dfrac", 2, lambda a, b: r"\frac{" + a + "}{" + b + "}"),
    ("ensuremath", 1, lambda a: a),
    ("textrm", 1, lambda a: r"\mathrm{" + a + "}"),
    ("textnormal", 1, lambda a: r"\mathrm{" + a + "}"),
    ("textup", 1, lambda a: r"\mathrm{" + a + "}"),
    ("textit", 1, lambda a: r"\mathit{" + a + "}"),
    ("emph", 1, lambda a: r"\mathit{" + a + "}"),
    ("textbf", 1, lambda a: r"\mathbf{" + a + "}"),
    ("boldsymbol", 1, lambda a: r"\mathbf{" + a + "}"),
    ("bm", 1, lambda a: r"\mathbf{" + a + "}"),
    ("textsf", 1, lambda a: r"\mathsf{" + a + "}"),
    ("texttt", 1, lambda a: r"\mathtt{" + a + "}"),
    ("mbox", 1, lambda a: r"\text{" + a + "}"),
    ("operatorname", 1, lambda a: r"\mathrm{" + a + "}"),
]
_SIMPLE = [
    (r"\\operatorname\*", r"\\operatorname"),
    (r"\\middle(?![A-Za-z])", ""),
    (r"\\dag(?![A-Za-z])", r"\\dagger"),
    (r"\\[lr]?vert(?![A-Za-z])", "|"),
    (r"\\[lr]?Vert(?![A-Za-z])", r"\\|"),
    (r"\\(?:big|Big|bigg|Bigg)[lr]?(?![A-Za-z])", ""),
    (r"\\(?:displaystyle|textstyle|scriptstyle|limits|nolimits)(?![A-Za-z])", ""),
    (r"\\coloneqq(?![A-Za-z])", ":="),
    (r"~", r"\\ "),
]


def _math_fixups(s):
    for pat, rep in _SIMPLE:
        s = re.sub(pat, rep, s)
    for name, nargs, fn in _REWRITES:
        s = _sub_cmd(s, name, nargs, fn)
    return s


_SPACES = {"\\ ", "\\,", "\\;", "\\:", "\\!", "\\quad", "\\qquad", "\\\\", "\\enspace"}
_ESCAPES = {"\\$", "\\%", "\\&", "\\#", "\\_", "\\{", "\\}"}


def _text_to_math(s):
    """Text-mode LaTeX ('ancilla $q_0$', '\\ket{0}') -> one math expression."""
    out, buf, i = [], [], 0

    def flush():
        if buf:
            out.append(r"\text{" + "".join(buf) + "}")
            buf.clear()

    while i < len(s):
        ch = s[i]
        if ch == "$":
            j = s.find("$", i + 1)
            j = len(s) if j < 0 else j
            flush()
            out.append(s[i + 1 : j])
            i = j + 1
        elif ch == "\\":
            m = re.match(r"\\([A-Za-z]+\*?|.)", s[i:])
            tok = m.group(0) if m else "\\"
            i += len(tok)
            if tok in _SPACES:
                buf.append(" ")
            elif tok in _ESCAPES:
                buf.append(tok[1])
            else:
                flush()
                args = ""
                while i < len(s) and s[i] == "{":
                    g, i = _read_group(s, i)
                    args += "{" + g + "}"
                out.append(tok + args + " ")
        elif ch in "{}":
            i += 1
        else:
            buf.append(ch)
            i += 1
    flush()
    return "".join(out)


def prepare(raw, mode):
    """quantikz label -> mathtext string, or '' for no label."""
    raw = (raw or "").strip()
    if not raw:
        return ""
    if mode == "math" and "$" not in raw:
        body = raw
    else:
        body = _text_to_math(raw)
    body = _math_fixups(body).strip()
    return "$" + body + "$" if body else ""


def _plain(raw):
    """Last resort: the label's letters, no markup."""
    s = re.sub(r"\\([A-Za-z]+)", r"\1", raw or "")
    s = re.sub(r"[{}$^_\\%#&~]", "", s)
    return s.strip() or "?"


class Label:
    __slots__ = ("w", "h", "surf", "buf", "ok", "error", "tex", "size", "outline")

    def __init__(self, arr=None, ok=True, error=None):
        self.ok, self.error = ok, error
        self.surf = self.buf = None
        self.w = self.h = 0
        self.tex = self.size = self.outline = None  # for vector output
        if arr is not None and arr.size:
            h, w = arr.shape
            stride = cairo.ImageSurface.format_stride_for_width(cairo.FORMAT_A8, w)
            buf = np.zeros((h, stride), dtype=np.uint8)
            buf[:, :w] = arr
            self.buf = buf  # cairo borrows this memory
            self.surf = cairo.ImageSurface.create_for_data(memoryview(buf), cairo.FORMAT_A8, w, h, stride)
            self.w, self.h = w, h


class Labels:
    def __init__(self):
        self.parser = MathTextParser("agg")
        self.cache = {}

    def _raster(self, tex, size):
        r = self.parser.parse(tex, dpi=72, prop=FontProperties(size=size))
        return np.asarray(r.image)

    def get(self, raw, mode, size):
        key = (raw, mode, round(size * 4) / 4)
        hit = self.cache.get(key)
        if hit is not None:
            return hit
        tex = prepare(raw, mode)
        if not tex:
            lab = Label()
        else:
            try:
                lab = Label(self._raster(tex, size))
            except Exception as e:  # mathtext can't typeset it
                msg = str(e).strip().splitlines()
                err = msg[-1] if msg else type(e).__name__
                tex = r"$\text{" + _plain(raw) + "}$"
                try:
                    lab = Label(self._raster(tex, size), ok=False, error=err)
                except Exception:
                    lab = Label(ok=False, error=err)
            lab.tex, lab.size = tex, size
        if len(self.cache) > 4000:
            self.cache.clear()
        self.cache[key] = lab
        return lab


    def outline(self, lab):
        """The label's glyph outlines, for vector output (SVG, PDF)."""
        if lab.outline is None:
            from matplotlib.textpath import TextPath

            path = TextPath((0, 0), lab.tex, size=lab.size, prop=FontProperties(size=lab.size))
            lab.outline = (path, path.get_extents())
        return lab.outline


# ------------------------------------------------------------------ output


PNG_LEVEL = 1


def write_png(surf, path, level=None):
    """Write a cairo ARGB32 surface as PNG with light compression: cairo's
    own writer takes ~70 ms for a wide preview, most of a redraw."""
    import zlib

    surf.flush()
    if sys.byteorder != "little":
        surf.write_to_png(path)
        return
    w, h, stride = surf.get_width(), surf.get_height(), surf.get_stride()
    # cairo: uint32 0xAARRGGBB, premultiplied; PNG: bytes R, G, B, A, straight
    v = np.ascontiguousarray(np.ndarray((h, stride // 4), np.uint32, surf.get_data())[:, :w]).reshape(-1)
    out = v & 0xFF00FF00
    out |= (v >> 16) & 0xFF
    out |= (v & 0xFF) << 16
    # only pixels with 0 < A < 255 change; A - 1 wraps around for A = 0
    a = v >> 24
    idx = np.flatnonzero((a - 1) < 254)
    if idx.size:
        px, al = out[idx], a[idx]
        half = al // 2
        fixed = al << 24
        for shift in (0, 8, 16):
            ch = (px >> shift) & 0xFF
            fixed |= np.minimum((ch * 255 + half) // al, 255) << shift
        out[idx] = fixed
    raw = np.empty((h, w * 4 + 1), np.uint8)
    raw[:, 0] = 0  # PNG filter type "none" for every row
    raw[:, 1:] = out.view(np.uint8).reshape(h, w * 4)
    raw = raw.tobytes()
    level = PNG_LEVEL if level is None else level

    def chunk(tag, data):
        return len(data).to_bytes(4, "big") + tag + data + (zlib.crc32(tag + data) & 0xFFFFFFFF).to_bytes(4, "big")

    ihdr = w.to_bytes(4, "big") + h.to_bytes(4, "big") + bytes([8, 6, 0, 0, 0])
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, level)) + chunk(b"IEND", b""))


# ------------------------------------------------------------------ drawing


def _rgb(hexstr, default=(0.8, 0.8, 0.8)):
    try:
        h = hexstr.lstrip("#")
        return tuple(int(h[i : i + 2], 16) / 255 for i in (0, 2, 4))
    except Exception:
        return default


def _lst(x):
    return x if isinstance(x, list) else []


BOXES = {"gate", "meter", "meterD", "measure", "measuretab", "unknown", "unsupported"}
TEXTISH = {"lstick", "rstick", "midstick", "text"}
SMALL_LABEL = {"phase", "trash", "ground"}


class Layout:
    pass


class Renderer:
    def __init__(self):
        self.labels = Labels()
        self.vector = False  # draw labels as outlines (SVG, PDF export)
        self.fill = None  # gate fill for exports; None: clear to transparent

    def warmup(self):
        for tex in (r"R_z(\theta)", r"\ket{0}", "H", r"\sqrt{X}", "U^\\dagger"):
            self.labels.get(tex, "math", 15)
        self.labels.get("ancilla $q_0$", "text", 15)

    # ---------------------------------------------------------- layout
    def layout(self, circ, s):
        L = Layout()
        L.s = s
        R, C = int(circ.get("nrows", 0)), int(circ.get("ncols", 0))
        L.R, L.C = R, C
        fs, small = 12.0 * s, 9.5 * s
        L.fs, L.small = fs, small
        nodes = {}
        for n in _lst(circ.get("nodes")):
            nodes[(n["r"], n["c"])] = n
        L.nodes = nodes

        # labels and node sizes
        pad_x, pad_y, gmin = 6 * s, 4 * s, 22 * s
        L.gmin = gmin
        for n in nodes.values():
            k = n["k"]
            raw = n.get("label") or ""
            if k in ("unknown", "unsupported") and not raw.strip():
                raw, mode = r"$\backslash$" + (n.get("name") or "?"), "text"
            else:
                mode = n.get("mode", "math")
            size = small if k in SMALL_LABEL else fs
            lab = self.labels.get(raw, mode, size) if raw.strip() else None
            n["_lab"] = lab
            lw, lh = (lab.w, lab.h) if lab else (0, 0)
            wires = max(1, int(n.get("wires") or 1))
            n["_wires"] = wires
            if k == "gate" or k in ("measure", "measuretab", "meterD", "unknown", "unsupported"):
                w = max(lw + 2 * pad_x + (6 * s if k in ("measure", "measuretab", "meterD") else 0), gmin)
                h = max(lh + 2 * pad_y, gmin)
            elif k == "meter":
                w, h = 28 * s, 20 * s
            elif k == "ctrl" or k == "phase":
                w, h = 7 * s, 7 * s
            elif k == "targ":
                w, h = 15 * s, 15 * s
            elif k == "targX":
                w, h = 10 * s, 10 * s
            elif k in ("lstick", "rstick"):
                w, h = lw + 5 * s + (9 * s if wires > 1 else 0), lh
            elif k == "midstick":
                w, h = lw + 8 * s, lh
            elif k == "text":
                w, h = lw + 4 * s, lh
            elif k in ("trash", "ground"):
                w, h = 14 * s, 14 * s
            else:
                w, h = 0, 0
            n["_w"], n["_h"] = w, h

        # columns
        colw = [0.0] * (C + 2)
        for (r, c), n in nodes.items():
            if 1 <= c <= C:
                colw[c] = max(colw[c], n["_w"])
        gap = 14 * s
        margin = 8 * s
        L.xl, L.xr, L.cx = [0.0] * (C + 2), [0.0] * (C + 2), [0.0] * (C + 2)
        x = margin
        for c in range(1, C + 1):
            w = max(colw[c], 10 * s)
            L.xl[c], L.xr[c], L.cx[c] = x, x + w, x + w / 2
            x += w + gap
        L.gap = gap
        width = x - gap + margin

        # rows
        tallest = gmin
        for n in nodes.values():
            if n["_wires"] == 1 and n["k"] not in TEXTISH:
                tallest = max(tallest, n["_h"])
        pitch = max(tallest + 12 * s, 32 * s)
        L.pitch = pitch
        top = margin
        has_top_label = any((g.get("label") or "").strip() for g in _lst(circ.get("slices"))) or any(
            (g.get("label") or "").strip() and g.get("r") == 1 for g in _lst(circ.get("groups"))
        )
        if has_top_label or any(n["k"] in ("phase", "meter") and n.get("label") and r == 1 for (r, _), n in nodes.items()):
            top += small * 1.4 + 4 * s
        L.top = top
        L.cy = [0.0] * (R + 2)
        for r in range(1, R + 1):
            L.cy[r] = top + pitch * (r - 0.5)
        bottom = top + pitch * R + margin
        if any(n["k"] in ("trash", "ground") and n.get("label") for n in nodes.values()):
            bottom += small * 1.4
        L.W, L.H = width, bottom

        # multi-row nodes cover the cells below them
        L.covered = {}
        for (r, c), n in nodes.items():
            if n["_wires"] > 1:
                for rr in range(r + 1, min(r + n["_wires"] - 1, R) + 1):
                    L.covered[(rr, c)] = n
        return L

    # ---------------------------------------------------------- geometry
    def node_box(self, L, n):
        """x0, y0, x1, y1 of a node's box."""
        r, c, k = n["r"], n["c"], n["k"]
        w, h = n["_w"], n["_h"]
        last = min(r + n["_wires"] - 1, L.R)
        if n["_wires"] > 1:
            y0 = L.cy[r] - max(h, L.gmin) / 2 if k not in TEXTISH else L.cy[r] - L.pitch * 0.38
            y1 = L.cy[last] + max(h, L.gmin) / 2 if k not in TEXTISH else L.cy[last] + L.pitch * 0.38
            if k not in TEXTISH and y1 - y0 < h:
                mid = (y0 + y1) / 2
                y0, y1 = mid - h / 2, mid + h / 2
        else:
            y0, y1 = L.cy[r] - h / 2, L.cy[r] + h / 2
        if k == "lstick":
            x1 = L.xr[c]
            x0 = x1 - w
        elif k == "rstick":
            x0 = L.xl[c]
            x1 = x0 + w
        else:
            x0, x1 = L.cx[c] - w / 2, L.cx[c] + w / 2
        return x0, y0, x1, y1

    def wire_x(self, L, r, c, side):
        """Where a wire meets cell (r, c); side 'in' (from the left) or 'out'."""
        n = L.nodes.get((r, c))
        if n is None:
            cov = L.covered.get((r, c))
            if cov is not None and cov["k"] in TEXTISH:
                n = cov
        if n is not None and n["k"] in TEXTISH:
            x0, _, x1, _ = self.node_box(L, n)
            return x0 - 2 * L.s if side == "in" else x1 + 2 * L.s
        return L.cx[c]

    # ---------------------------------------------------------- render
    def render(self, req):
        t0 = time.perf_counter()
        circ, o = req["circuit"], req.get("opts", {})
        base = float(o.get("scale", 1.3))
        max_w = max(50, int(o.get("max_w", 1600)))
        max_h = max(30, int(o.get("max_h", 600)))
        focus = o.get("focus") or None
        col = {k: _rgb(v) for k, v in (o.get("colors") or {}).items()}
        col.setdefault("fg", (0.85, 0.87, 0.91))
        col.setdefault("err", (0.94, 0.33, 0.31))
        col.setdefault("warn", (0.92, 0.72, 0.29))
        col.setdefault("accent", (0.40, 0.65, 0.95))
        col.setdefault("muted", (0.55, 0.57, 0.62))

        L = self.layout(circ, base)
        s = base
        # shrink (to 75% at most) only if that makes it all fit; else crop
        # around the cursor
        if L.W > max_w and L.W * 0.75 <= max_w:
            s = base * max_w / L.W
        if L.H > max_h:
            s = min(s, base * max(max_h / L.H, 0.6))
        if s != base:
            L = self.layout(circ, s)

        vw, vh = min(L.W, max_w), min(L.H, max_h)
        fr, fc = (focus[0], focus[1]) if focus else (None, None)
        x0 = y0 = 0.0
        if L.W > vw:
            fx = L.cx[fc] if fc and 1 <= fc <= L.C else 0
            x0 = min(max(fx - vw / 2, 0), L.W - vw)
        if L.H > vh:
            fy = L.cy[fr] if fr and 1 <= fr <= L.R else 0
            y0 = min(max(fy - vh / 2, 0), L.H - vh)
        W, H = int(math.ceil(vw)), int(math.ceil(vh))
        ox = oy = 0.0
        cols = rows = None
        cell = o.get("cell")
        if cell:
            # pad to whole terminal cells so kitty doesn't stretch the image
            cw, ch = float(cell[0]), float(cell[1])
            cols, rows = max(1, math.ceil(vw / cw)), max(1, math.ceil(vh / ch))
            W = max(1, int(math.floor(cols * cw)))
            H = max(1, int(math.floor(rows * ch)))
            ox, oy = (W - vw) / 2, (H - vh) / 2
        L.vx0, L.vx1 = x0 - L.gap, x0 + vw + L.gap  # only draw what is visible
        surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, W, H)
        ctx = cairo.Context(surf)
        ctx.translate(round(ox - x0), round(oy - y0))
        ctx.set_line_cap(cairo.LINE_CAP_BUTT)
        self.draw(ctx, L, circ, col, fr, fc)
        ctx.identity_matrix()
        hidden = [
            sum(1 for c in range(1, L.C + 1) if L.cx[c] < x0),
            sum(1 for c in range(1, L.C + 1) if L.cx[c] > x0 + vw),
            sum(1 for r in range(1, L.R + 1) if L.cy[r] < y0),
            sum(1 for r in range(1, L.R + 1) if L.cy[r] > y0 + vh),
        ]
        self.draw_crop_badges(ctx, L, col, hidden, W, H)

        out = o["out"]
        write_png(surf, out)
        bad = []
        for n in L.nodes.values():
            lab = n.get("_lab")
            if lab is not None and not lab.ok:
                bad.append({"id": n.get("id"), "r": n["r"], "c": n["c"], "msg": lab.error})
        return {
            "path": out,
            "w": W,
            "h": H,
            "cols": cols,
            "rows": rows,
            "scale": s,
            "hidden": hidden,
            "bad": bad,
            "ms": round((time.perf_counter() - t0) * 1000, 1),
        }

    def export(self, req):
        """Write the whole circuit to an SVG, PDF or PNG file, by extension:
        no cursor, no problem marks, no cropping."""
        t0 = time.perf_counter()
        circ, o = dict(req["circuit"]), req.get("opts", {})
        circ["marks"] = []
        out = o["out"]
        fmt = out.rsplit(".", 1)[-1].lower() if "." in out else "svg"
        if fmt not in ("svg", "pdf", "png"):
            raise ValueError(f"can't export .{fmt}: use .svg, .pdf or .png")
        col = {k: _rgb(v) for k, v in (o.get("colors") or {}).items()}
        col.setdefault("fg", (0, 0, 0))
        col.setdefault("err", (0.80, 0.15, 0.15))
        col.setdefault("warn", (0.75, 0.50, 0.05))
        col.setdefault("accent", (0.20, 0.45, 0.85))
        col.setdefault("muted", (0.45, 0.45, 0.45))
        bg = o.get("background")
        bg = _rgb(bg) if bg else None
        # SVG and PDF units are points; a PNG is drawn `density` times larger
        s = float(o.get("scale", 1.0)) * (float(o.get("density", 3)) if fmt == "png" else 1.0)
        L = self.layout(circ, s)
        pad = 6 * s
        W, H = int(math.ceil(L.W + 2 * pad)), int(math.ceil(L.H + 2 * pad))
        if fmt == "svg":
            surf = cairo.SVGSurface(out, W, H)
        elif fmt == "pdf":
            surf = cairo.PDFSurface(out, W, H)
        else:
            surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, W, H)
        ctx = cairo.Context(surf)
        if bg:
            ctx.set_source_rgb(*bg)
            ctx.paint()
        ctx.translate(pad, pad)
        ctx.set_line_cap(cairo.LINE_CAP_BUTT)
        self.vector = fmt != "png"
        self.fill = (*(bg or (1, 1, 1)), 1)
        try:
            self.draw(ctx, L, circ, col, None, None)
        finally:
            self.vector, self.fill = False, None
        if fmt == "png":
            surf.write_to_png(out)  # cairo's own writer: slower, smaller
        surf.finish()
        bad = []
        for n in L.nodes.values():
            lab = n.get("_lab")
            if lab is not None and not lab.ok:
                bad.append({"id": n.get("id"), "r": n["r"], "c": n["c"], "msg": lab.error})
        return {"path": out, "w": W, "h": H, "format": fmt, "bad": bad, "ms": round((time.perf_counter() - t0) * 1000, 1)}

    # ---------------------------------------------------------- pieces
    def _stroke(self, ctx, rgb, lw, alpha=1.0, dash=None):
        ctx.set_source_rgba(*rgb, alpha)
        ctx.set_line_width(lw)
        ctx.set_dash(dash or [])
        ctx.stroke()

    def _clear(self, ctx):
        """Blank a gate's inside so wires don't show through: cleared to the
        terminal's background in the preview, filled in an export."""
        ctx.save()
        if self.fill is None:
            ctx.set_operator(cairo.OPERATOR_CLEAR)
        else:
            ctx.set_source_rgba(*self.fill)
        ctx.fill()
        ctx.restore()

    def _label(self, ctx, lab, x, y, rgb, anchor="c"):
        """Draw a label; (x, y) is its centre ('c'), or its left/right middle."""
        if lab is None or lab.surf is None:
            return
        if anchor == "l":
            px = x
        elif anchor == "r":
            px = x - lab.w
        else:
            px = x - lab.w / 2
        py = y - lab.h / 2
        ctx.set_source_rgba(*rgb, 1)
        if self.vector:
            self._outline(ctx, lab, px, py)
            return
        ctx.mask_surface(lab.surf, round(px), round(py))

    def _outline(self, ctx, lab, px, py):
        """Fill the label's glyph outlines, centred where its bitmap would be."""
        from matplotlib.path import Path

        path, ext = self.labels.outline(lab)
        ox = px + (lab.w - ext.width) / 2 - ext.x0
        oy = py + (lab.h - ext.height) / 2 + ext.y1  # outlines have y up
        ctx.new_path()
        for v, code in path.iter_segments(curves=True, simplify=False):
            if code == Path.MOVETO:
                ctx.move_to(ox + v[0], oy - v[1])
            elif code == Path.LINETO:
                ctx.line_to(ox + v[0], oy - v[1])
            elif code == Path.CURVE3:  # quadratic: raise it to a cubic
                x0, y0 = ctx.get_current_point()
                qx, qy, x, y = ox + v[0], oy - v[1], ox + v[2], oy - v[3]
                ctx.curve_to(
                    x0 + 2 / 3 * (qx - x0), y0 + 2 / 3 * (qy - y0), x + 2 / 3 * (qx - x), y + 2 / 3 * (qy - y), x, y
                )
            elif code == Path.CURVE4:
                ctx.curve_to(ox + v[0], oy - v[1], ox + v[2], oy - v[3], ox + v[4], oy - v[5])
            elif code == Path.CLOSEPOLY:
                ctx.close_path()
        ctx.fill()

    def _rounded(self, ctx, x0, y0, x1, y1, rad):
        rad = min(rad, (x1 - x0) / 2, (y1 - y0) / 2)
        ctx.new_sub_path()
        ctx.arc(x1 - rad, y0 + rad, rad, -math.pi / 2, 0)
        ctx.arc(x1 - rad, y1 - rad, rad, 0, math.pi / 2)
        ctx.arc(x0 + rad, y1 - rad, rad, math.pi / 2, math.pi)
        ctx.arc(x0 + rad, y0 + rad, rad, math.pi, 3 * math.pi / 2)
        ctx.close_path()

    def _brace(self, ctx, x_tip, y0, y1, width, direction):
        """Curly brace with its point at x_tip; direction +1 opens right ({), -1 left (})."""
        d = direction
        xa = x_tip + d * width  # arm ends
        xm = x_tip + d * width / 2  # the brace's spine
        m = (y0 + y1) / 2
        c = min((y1 - y0) * 0.18, width)
        ctx.move_to(xa, y0)
        ctx.curve_to(xm, y0, xm, y0, xm, y0 + c)
        ctx.line_to(xm, m - c)
        ctx.curve_to(xm, m, xm, m, x_tip, m)
        ctx.curve_to(xm, m, xm, m, xm, m + c)
        ctx.line_to(xm, y1 - c)
        ctx.curve_to(xm, y1, xm, y1, xa, y1)

    def _hwire(self, ctx, x1, x2, y, t, rgb, lw, s):
        if t == "n" or x2 <= x1:
            return
        if t == "c":
            for dy in (-1.3 * s, 1.3 * s):
                ctx.move_to(x1, y + dy)
                ctx.line_to(x2, y + dy)
        else:
            ctx.move_to(x1, y)
            ctx.line_to(x2, y)
        self._stroke(ctx, rgb, lw)
        if t == "b":  # bundle: a slash in the middle
            xm = (x1 + x2) / 2
            ctx.move_to(xm - 3 * s, y + 5 * s)
            ctx.line_to(xm + 3 * s, y - 5 * s)
            self._stroke(ctx, rgb, lw)

    def draw(self, ctx, L, circ, col, fr, fc):
        s = L.s
        fg = col["fg"]
        lw = max(1.0, 0.8 * s)

        vx0, vx1 = getattr(L, "vx0", -1e9), getattr(L, "vx1", 1e9)

        # 1. horizontal wires: each cell draws the wire coming in from its left
        for r, row in enumerate(_lst(circ.get("rows")), start=1):
            segs = _lst(row.get("segs"))
            n = int(row.get("len", 0))
            for c in range(2, n + 1):
                if L.cx[c] < vx0 or L.cx[c - 1] > vx1:
                    continue
                t = segs[c - 1] if c - 1 < len(segs) else "q"
                self._hwire(ctx, self.wire_x(L, r, c - 1, "out"), self.wire_x(L, r, c, "in"), L.cy[r], t, fg, lw, s)
        for h in _lst(circ.get("hlines")):
            r, c1, c2 = h["r"], max(1, h["c1"]), h["c2"]
            if 1 <= r <= L.R and c1 <= L.C:
                c2 = min(c2, L.C)
                x2 = L.cx[c2] if c2 >= 1 else L.cx[1]
                self._hwire(ctx, L.cx[c1], x2, L.cy[r], h.get("t", "q"), fg, lw, s)

        # 2. vertical lines (controls, swaps, \vqw)
        for v in _lst(circ.get("vlines")):
            r, c, to = v["r"], v["c"], v["to"]
            if not (1 <= r <= L.R and 1 <= to <= L.R and 1 <= c <= L.C):
                continue
            x = L.cx[c]
            offs = (-1.3 * s, 1.3 * s) if v.get("t") == "c" else (0,)
            for dx in offs:
                ctx.move_to(x + dx, L.cy[r])
                ctx.line_to(x + dx, L.cy[to])
            self._stroke(ctx, fg, lw)

        # 3. bundle slashes
        for b in _lst(circ.get("bundles")):
            r, c = b["r"], b["c"]
            if not (1 <= r <= L.R and 2 <= c <= L.C):
                continue
            xm = (self.wire_x(L, r, c - 1, "out") + self.wire_x(L, r, c, "in")) / 2
            y = L.cy[r]
            ctx.move_to(xm - 3 * s, y + 5 * s)
            ctx.line_to(xm + 3 * s, y - 5 * s)
            self._stroke(ctx, fg, lw)
            lab = self.labels.get(b.get("label") or "", "text", L.small)
            self._label(ctx, lab, xm + 3 * s, y - 6 * s - lab.h / 2, fg, "l")

        # 4. nodes
        for n in L.nodes.values():
            if L.xr[n["c"]] < vx0 or L.xl[n["c"]] > vx1:
                continue
            self.draw_node(ctx, L, n, col, lw)

        # 5. slices and gate groups
        for sl in _lst(circ.get("slices")):
            c = sl["c"]
            if not (1 <= c <= L.C):
                continue
            x = (L.xr[c] + L.xl[c + 1]) / 2 if c < L.C else L.xr[c] + L.gap / 2
            y_top = L.cy[1] - L.pitch / 2
            ctx.move_to(x, y_top)
            ctx.line_to(x, L.cy[L.R] + L.pitch / 2 - 2 * s)
            self._stroke(ctx, col["muted"], lw, dash=[4 * s, 3 * s])
            lab = self.labels.get(sl.get("label") or "", "text", L.small)
            self._label(ctx, lab, x, y_top - lab.h / 2 - 2 * s, fg)
        for g in _lst(circ.get("groups")):
            r, c = g["r"], g["c"]
            r2 = min(r + max(1, g.get("wires", 1)) - 1, L.R)
            c2 = min(c + max(1, g.get("steps", 1)) - 1, L.C)
            if not (1 <= r <= L.R and 1 <= c <= L.C):
                continue
            gx0, gx1 = L.xl[c] - 5 * s, L.xr[c2] + 5 * s
            gy0, gy1 = L.cy[r] - L.pitch / 2 + 3 * s, L.cy[r2] + L.pitch / 2 - 3 * s
            self._rounded(ctx, gx0, gy0, gx1, gy1, 4 * s)
            self._stroke(ctx, col["muted"], lw, dash=[4 * s, 3 * s])
            lab = self.labels.get(g.get("label") or "", "text", L.small)
            self._label(ctx, lab, (gx0 + gx1) / 2, gy0 - lab.h / 2 - 1 * s, fg)

        # 6. behind everything: problem cells, then the cursor's column
        ctx.save()
        ctx.set_operator(cairo.OPERATOR_DEST_OVER)
        for m in _lst(circ.get("marks")):
            r, c = m["r"], m["c"]
            if not (1 <= r <= L.R and 1 <= c <= L.C):
                continue
            rgb = col["err"] if m.get("sev") == 1 else col["warn"]
            self._rounded(
                ctx, L.xl[c] - L.gap / 2 + s, L.cy[r] - L.pitch / 2 + s, L.xr[c] + L.gap / 2 - s, L.cy[r] + L.pitch / 2 - s, 4 * s
            )
            ctx.set_source_rgba(*rgb, 0.22)
            ctx.fill()
        if fc and 1 <= fc <= L.C:
            ctx.rectangle(L.xl[fc] - L.gap / 2, 0, L.xr[fc] - L.xl[fc] + L.gap, L.H)
            ctx.set_source_rgba(*col["accent"], 0.10)
            ctx.fill()
        ctx.restore()
        if fc and fr and 1 <= fc <= L.C and 1 <= fr <= L.R:
            self._rounded(
                ctx,
                L.xl[fc] - L.gap / 2 + 1.5 * s,
                L.cy[fr] - L.pitch / 2 + 1.5 * s,
                L.xr[fc] + L.gap / 2 - 1.5 * s,
                L.cy[fr] + L.pitch / 2 - 1.5 * s,
                4 * s,
            )
            self._stroke(ctx, col["accent"], max(1.0, 1.2 * s), alpha=0.9)
        for m in _lst(circ.get("marks")):
            r, c = m["r"], m["c"]
            if not (1 <= r <= L.R and 1 <= c <= L.C) or (r == fr and c == fc):
                continue
            rgb = col["err"] if m.get("sev") == 1 else col["warn"]
            self._rounded(
                ctx, L.xl[c] - L.gap / 2 + s, L.cy[r] - L.pitch / 2 + s, L.xr[c] + L.gap / 2 - s, L.cy[r] + L.pitch / 2 - s, 4 * s
            )
            self._stroke(ctx, rgb, max(1.0, 1.0 * s), alpha=0.85, dash=[3 * s, 2 * s])

    def draw_node(self, ctx, L, n, col, lw):
        s, k = L.s, n["k"]
        fg = col["fg"]
        lab = n.get("_lab")
        x0, y0, x1, y1 = self.node_box(L, n)
        cx, cy = (x0 + x1) / 2, (y0 + y1) / 2

        if k == "gate":
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._clear(ctx)
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._stroke(ctx, fg, lw)
            self._label(ctx, lab, cx, cy, fg)
        elif k in ("unknown", "unsupported"):
            rgb = col["err"] if (k == "unknown" and n.get("severe")) else (col["warn"] if k == "unknown" else col["muted"])
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._clear(ctx)
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._stroke(ctx, rgb, lw, dash=[3 * s, 2 * s])
            self._label(ctx, lab, cx, cy, rgb)
        elif k == "meter":
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._clear(ctx)
            ctx.rectangle(x0, y0, x1 - x0, y1 - y0)
            self._stroke(ctx, fg, lw)
            h = y1 - y0
            ax, ay, rad = cx, y1 - h * 0.18, h * 0.55
            ctx.arc(ax, ay, rad, math.pi * 1.15, math.pi * 1.85)
            self._stroke(ctx, fg, lw)
            ang = -math.pi * 0.27
            ctx.move_to(ax, ay)
            ctx.line_to(ax + rad * 1.15 * math.cos(ang), ay + rad * 1.15 * math.sin(ang))
            self._stroke(ctx, fg, lw)
            if lab is not None:
                self._label(ctx, lab, cx, y0 - lab.h / 2 - 2 * s, fg)
        elif k in ("measure", "measuretab", "meterD"):
            h = y1 - y0
            if k == "measure":
                self._rounded(ctx, x0, y0, x1, y1, h / 2)
            elif k == "measuretab":
                ctx.move_to(x0 + h * 0.35, y0)
                ctx.line_to(x1, y0)
                ctx.line_to(x1, y1)
                ctx.line_to(x0 + h * 0.35, y1)
                ctx.line_to(x0, cy)
                ctx.close_path()
            else:
                ctx.move_to(x0, y0)
                ctx.line_to(x1 - h / 2, y0)
                ctx.arc(x1 - h / 2, cy, h / 2, -math.pi / 2, math.pi / 2)
                ctx.line_to(x0, y1)
                ctx.close_path()
            path = ctx.copy_path()
            self._clear(ctx)
            ctx.append_path(path)
            self._stroke(ctx, fg, lw)
            self._label(ctx, lab, cx, cy, fg)
        elif k == "ctrl":
            rad = 3.3 * s
            ctx.arc(cx, cy, rad, 0, 2 * math.pi)
            if n.get("open"):
                self._clear(ctx)
                ctx.arc(cx, cy, rad, 0, 2 * math.pi)
                self._stroke(ctx, fg, lw)
            else:
                ctx.set_source_rgb(*fg)
                ctx.fill()
        elif k == "phase":
            ctx.arc(cx, cy, 3.3 * s, 0, 2 * math.pi)
            ctx.set_source_rgb(*fg)
            ctx.fill()
            if lab is not None:
                self._label(ctx, lab, cx + 4 * s, cy - 4 * s - lab.h / 2, fg, "l")
        elif k == "targ":
            rad = 7.0 * s
            ctx.arc(cx, cy, rad, 0, 2 * math.pi)
            self._clear(ctx)
            ctx.arc(cx, cy, rad, 0, 2 * math.pi)
            ctx.move_to(cx - rad, cy)
            ctx.line_to(cx + rad, cy)
            ctx.move_to(cx, cy - rad)
            ctx.line_to(cx, cy + rad)
            self._stroke(ctx, fg, lw)
        elif k == "targX":
            d = 4.5 * s
            ctx.move_to(cx - d, cy - d)
            ctx.line_to(cx + d, cy + d)
            ctx.move_to(cx - d, cy + d)
            ctx.line_to(cx + d, cy - d)
            self._stroke(ctx, fg, lw)
        elif k == "lstick":
            brace_w = 6 * s if n["_wires"] > 1 else 0
            if lab is not None:
                self._label(ctx, lab, x1 - 3 * s - (brace_w + 3 * s if brace_w else 0), cy, fg, "r")
            if brace_w:
                self._brace(ctx, x1 - 3 * s - brace_w, y0, y1, brace_w, +1)
                self._stroke(ctx, fg, lw)
        elif k == "rstick":
            brace_w = 6 * s if n["_wires"] > 1 else 0
            if brace_w:
                self._brace(ctx, x0 + 2 * s + brace_w, y0, y1, brace_w, -1)
                self._stroke(ctx, fg, lw)
            if lab is not None:
                self._label(ctx, lab, x0 + 3 * s + (brace_w + 3 * s if brace_w else 0), cy, fg, "l")
        elif k in ("midstick", "text"):
            self._label(ctx, lab, cx, cy, fg)
        elif k in ("trash", "ground"):
            ty = L.cy[n["r"]]
            if k == "ground":  # three bars of falling height where the wire ends
                for i, half in enumerate((6, 4, 2)):
                    xx = cx - 3 * s + i * 3 * s
                    ctx.move_to(xx, ty - half * s)
                    ctx.line_to(xx, ty + half * s)
            else:
                ctx.move_to(cx - 5 * s, ty - 6 * s)
                ctx.line_to(cx + 5 * s, ty - 6 * s)
                ctx.move_to(cx - 4 * s, ty - 6 * s)
                ctx.line_to(cx - 3 * s, ty + 6 * s)
                ctx.line_to(cx + 3 * s, ty + 6 * s)
                ctx.line_to(cx + 4 * s, ty - 6 * s)
            self._stroke(ctx, fg, lw)
            if lab is not None:
                self._label(ctx, lab, cx, ty + 8 * s + lab.h / 2, fg)

    def draw_crop_badges(self, ctx, L, col, hidden, W, H):
        """Mark the edges where columns or rows are cut off, with their count."""
        s = L.s
        texts = {
            "l": r"$\blacktriangleleft$ %d",
            "r": r"%d $\blacktriangleright$",
            "t": r"$\blacktriangle$ %d",
            "b": r"$\blacktriangledown$ %d",
        }
        for count, side in zip(hidden, "lrtb"):
            if not count:
                continue
            lab = self.labels.get(texts[side] % count, "text", L.small)
            pad = 4 * s
            bw, bh = lab.w + 2 * pad, lab.h + pad
            if side in "lr":
                bx = 2 * s if side == "l" else W - bw - 2 * s
                by = 2 * s
            else:
                bx = (W - bw) / 2
                by = 2 * s if side == "t" else H - bh - 2 * s
            self._rounded(ctx, bx, by, bx + bw, by + bh, bh / 2)
            ctx.set_source_rgba(*col["accent"], 0.30)
            ctx.fill()
            self._label(ctx, lab, bx + bw / 2, by + bh / 2, col["fg"])


# ------------------------------------------------------------------ server


def _emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def _version_warning():
    """mathtext learned \\text in matplotlib 3.8; text labels need it."""
    version = tuple(int(x) for x in re.findall(r"\d+", matplotlib.__version__)[:2])
    if version < (3, 8):
        return f"matplotlib {matplotlib.__version__} is too old for text labels: 3.8 or newer is needed"


def serve():
    t0 = time.perf_counter()
    r = Renderer()
    r.warmup()
    ready = {"ready": True, "ms": round((time.perf_counter() - t0) * 1000)}
    warning = _version_warning()
    if warning:
        ready["warning"] = warning
    _emit(ready)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        rid = None
        try:
            req = json.loads(line)
            rid = req.get("id")
            resp = r.export(req) if req.get("cmd") == "export" else r.render(req)
        except Exception as e:
            resp = {"error": f"{type(e).__name__}: {e}", "trace": traceback.format_exc(limit=4)}
        resp["id"] = rid
        _emit(resp)


def main(argv):
    if len(argv) >= 3 and argv[1] == "--once":
        with open(argv[2]) as f:
            req = json.load(f)
        r = Renderer()
        print(json.dumps(r.export(req) if req.get("cmd") == "export" else r.render(req)))
        return
    serve()


if __name__ == "__main__":
    main(sys.argv)
