"""Renderer tests. Run: python3 tests/test_render.py"""

import json
import os
import subprocess
import sys
import tempfile
import time

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "python", "circuit_render.py")
sys.path.insert(0, os.path.join(HERE, "..", "python"))

import cairo  # noqa: E402
import circuit_render as cr  # noqa: E402
from PIL import Image  # noqa: E402

TMP = tempfile.mkdtemp(prefix="quantikz-preview-test-")
results = []


def test(fn):
    try:
        fn()
        results.append((fn.__name__, None))
    except Exception as e:  # report and carry on
        results.append((fn.__name__, e))
    return fn


def circuit(rows, nodes, **extra):
    c = {
        "nrows": len(rows),
        "ncols": max(r["len"] for r in rows),
        "rows": rows,
        "nodes": nodes,
        "vlines": [],
        "hlines": [],
        "bundles": [],
        "slices": [],
        "groups": [],
        "marks": [],
    }
    c.update(extra)
    return c


def bell():
    return circuit(
        [{"len": 4, "segs": ["", "q", "q", "q"]}, {"len": 4, "segs": ["", "q", "q", "q"]}],
        [
            {"id": 1, "r": 1, "c": 1, "k": "lstick", "label": r"$\ket{0}$", "mode": "text"},
            {"id": 2, "r": 1, "c": 2, "k": "gate", "label": "H", "mode": "math"},
            {"id": 3, "r": 1, "c": 3, "k": "ctrl"},
            {"id": 4, "r": 1, "c": 4, "k": "meter", "label": ""},
            {"id": 5, "r": 2, "c": 1, "k": "lstick", "label": r"$\ket{0}$", "mode": "text"},
            {"id": 6, "r": 2, "c": 3, "k": "targ"},
            {"id": 7, "r": 2, "c": 4, "k": "meter", "label": ""},
        ],
        vlines=[{"r": 1, "c": 3, "to": 2, "t": "q"}],
    )


def wide(cols=60, rows=8):
    nodes, nid = [], 0
    for r in range(1, rows + 1):
        nid += 1
        nodes.append({"id": nid, "r": r, "c": 1, "k": "lstick", "label": f"$q_{r}$", "mode": "text"})
        for c in range(2, cols + 1):
            if (r + c) % 3 == 0:
                nid += 1
                nodes.append({"id": nid, "r": r, "c": c, "k": "gate", "label": r"R_z(\theta)", "mode": "math"})
    return circuit([{"len": cols, "segs": [""] + ["q"] * (cols - 1)} for _ in range(rows)], nodes)


R = cr.Renderer()


def req(c, **opts):
    o = {"scale": 1.3, "max_w": 1600, "max_h": 600, "out": os.path.join(TMP, "out.png")}
    o.update(opts)
    return {"circuit": c, "opts": o}


@test
def label_rewrites():
    assert cr.prepare(r"\ket{0}", "text") == r"$|0\rangle$", cr.prepare(r"\ket{0}", "text")
    assert cr.prepare("ancilla $q_0$", "text") == r"$\text{ancilla }q_0$", cr.prepare("ancilla $q_0$", "text")
    assert cr.prepare(r"\tfrac{\pi}{2}", "math") == r"$\frac{\pi}{2}$"
    assert cr.prepare(r"R_z(\theta)", "math") == r"$R_z(\theta)$"
    assert cr.prepare("", "math") == ""


@test
def labels_mathtext_cannot_do_fall_back():
    lab = R.labels.get(r"\notacommand{x}", "math", 15)
    assert not lab.ok and lab.error, "expected a failure report"
    assert lab.w > 0, "expected a plain-text fallback image"
    good = R.labels.get(r"\sqrt{X}^\dagger", "math", 15)
    assert good.ok and good.w > 0


@test
def renders_bell():
    out = R.render(req(bell()))
    assert os.path.getsize(out["path"]) > 0
    img = Image.open(out["path"])
    assert img.size == (out["w"], out["h"]), (img.size, out)
    assert img.mode == "RGBA"
    alpha = np.asarray(img)[..., 3]
    assert (alpha == 0).mean() > 0.5, "background should be transparent"
    assert out["bad"] == []


@test
def png_writer_matches_cairo():
    surf = cairo.ImageSurface(cairo.FORMAT_ARGB32, 333, 101)
    ctx = cairo.Context(surf)
    L = R.layout(bell(), 1.3)
    R.draw(ctx, L, bell(), {k: (0.8, 0.6, 0.4) for k in ("fg", "err", "warn", "accent", "muted")}, 1, 2)
    a_path, b_path = os.path.join(TMP, "a.png"), os.path.join(TMP, "b.png")
    cr.write_png(surf, a_path)
    surf.write_to_png(b_path)
    a = np.asarray(Image.open(a_path).convert("RGBA")).astype(int)
    b = np.asarray(Image.open(b_path).convert("RGBA")).astype(int)
    assert a.shape == b.shape and np.abs(a - b).max() == 0, np.abs(a - b).max()


@test
def long_circuit_is_cropped_around_the_cursor():
    out = R.render(req(wide(), max_w=900, focus=[4, 40]))
    assert out["w"] <= 900, out["w"]
    left, right = out["hidden"][0], out["hidden"][1]
    assert left > 0 and right > 0, out["hidden"]
    assert abs(out["scale"] - 1.3) < 1e-9, "a circuit that cannot fit is not shrunk"


@test
def short_overflow_is_shrunk_to_fit():
    c = wide(cols=12, rows=2)
    full = R.render(req(c))["w"]
    out = R.render(req(c, max_w=int(full * 0.85)))
    assert out["hidden"] == [0, 0, 0, 0] and out["scale"] < 1.3, out


@test
def padded_to_whole_cells():
    out = R.render(req(bell(), cell=[9.6, 21.0]))
    cols = out["w"] / 9.6
    rows = out["h"] / 21.0
    assert abs(cols - round(cols)) < 0.11 and abs(rows - round(rows)) < 0.05, (out["w"], out["h"])
    # the size in cells, which the float and kitty's placement use as is
    assert out["cols"] == round(cols) and out["rows"] == round(rows), (out["cols"], out["rows"], cols, rows)
    assert out["w"] == int(out["cols"] * 9.6) and out["h"] == int(out["rows"] * 21.0), out


@test
def timing():
    c = wide()
    R.render(req(c, max_w=1900, focus=[2, 5]))
    ts = []
    for _ in range(5):
        t = time.perf_counter()
        R.render(req(c, max_w=1900, focus=[2, 5]))
        ts.append(1000 * (time.perf_counter() - t))
    small = []
    for _ in range(5):
        t = time.perf_counter()
        R.render(req(bell(), focus=[1, 2]))
        small.append(1000 * (time.perf_counter() - t))
    print(f"   redraw: Bell {sorted(small)[2]:.1f} ms, 8x60 {sorted(ts)[2]:.1f} ms")
    if not os.environ.get("CI"):  # CI machines are too slow and noisy to time
        assert sorted(small)[2] < 30 and sorted(ts)[2] < 150


@test
def server_protocol():
    p = subprocess.Popen(
        [sys.executable, SCRIPT], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    try:
        ready = json.loads(p.stdout.readline())
        assert ready.get("ready") is True, ready
        p.stdin.write("this is not json\n")
        p.stdin.flush()
        bad = json.loads(p.stdout.readline())
        assert "error" in bad, bad
        r = req(bell())
        r["id"] = 42
        p.stdin.write(json.dumps(r) + "\n")
        p.stdin.flush()
        ok = json.loads(p.stdout.readline())
        assert ok["id"] == 42 and "path" in ok, ok
    finally:
        p.stdin.close()
        p.wait(timeout=10)
    assert p.returncode == 0, p.stderr.read()


failed = [(n, e) for n, e in results if e]
for name, err in results:
    print(("ok   " if err is None else "FAIL ") + name + ("" if err is None else f": {err!r}"))
print(f"{len(results) - len(failed)}/{len(results)} tests passed")
sys.exit(1 if failed else 0)
