#!/usr/bin/env python3
"""Generates PNG fixtures and expected png-diffchain outputs (reference model).

The reference model mirrors the tool semantics exactly:
  * canonical promotion to lossless RGBA (16-bit values), per PNG scaling
    rules: v * 65535 / (2^depth - 1), palettes expanded, tRNS applied;
  * a pixel is changed when any RGBA channel differs;
  * images of different sizes are compared over the top-left-aligned
    overlap; child pixels outside the overlap count as changed;
  * causal greedy chain with earliest-parent tie-break;
  * summary.diff includes the root's pixels.

Everything is deterministic (fixed seeds), so expected outputs are stable.
"""

import json
import os
import random
import shlex
import shutil
import struct
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
PNG_DIR = os.path.join(HERE, "png")
EXP_DIR = os.path.join(HERE, "expected")

SIG = b"\x89PNG\r\n\x1a\n"
ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def pack_bits(values, depth):
    acc = 0
    nbits = 0
    out = bytearray()
    for v in values:
        acc = (acc << depth) | v
        nbits += depth
        while nbits >= 8:
            nbits -= 8
            out.append((acc >> nbits) & 0xFF)
        acc &= (1 << (nbits + depth + 8)) - 1  # keep it small
    if nbits:
        out.append((acc << (8 - nbits)) & 0xFF)
    return bytes(out)


def row_bytes(values, depth):
    if depth == 8:
        return bytes(values)
    if depth == 16:
        return b"".join(struct.pack(">H", v) for v in values)
    return pack_bits(values, depth)


def write_png(path, img):
    """img: fixture object with png_params()."""
    w, h, color_type, bit_depth, palette, trns, interlace = img.png_params()
    ihdr = struct.pack(">IIBBBBB", w, h, bit_depth, color_type, 0, 0, 1 if interlace else 0)
    parts = [SIG, chunk(b"IHDR", ihdr)]
    if palette is not None:
        parts.append(chunk(b"PLTE", b"".join(bytes(c[:3]) for c in palette)))
    if trns is not None:
        parts.append(chunk(b"tRNS", trns))
    channels = CHANNELS[color_type]
    raw = bytearray()
    if not interlace:
        for y in range(h):
            vals = []
            for x in range(w):
                vals.extend(img.samples(x, y))
            raw.append(0)
            raw += row_bytes(vals, bit_depth)
    else:
        for (x0, y0, dx, dy) in ADAM7:
            pw = (w - x0 + dx - 1) // dx if w > x0 else 0
            ph = (h - y0 + dy - 1) // dy if h > y0 else 0
            if pw == 0 or ph == 0:
                continue
            for ry in range(ph):
                y = y0 + ry * dy
                vals = []
                for rx in range(pw):
                    x = x0 + rx * dx
                    vals.extend(img.samples(x, y))
                raw.append(0)
                raw += row_bytes(vals, bit_depth)
    parts.append(chunk(b"IDAT", zlib.compress(bytes(raw), 9)))
    parts.append(chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(b"".join(parts))


# ---------------------------------------------------------------------------
# Fixture types: samples() for PNG writing, canon() for the reference model.
# canon() returns an (r, g, b, a) tuple of 16-bit values.
# ---------------------------------------------------------------------------

class Fixture:
    interlace = False

    def __init__(self, name, w, h):
        self.name = name
        self.w = w
        self.h = h

    def pixels(self):
        return self.w * self.h

    def fmt_desc(self):
        raise NotImplementedError

    def format_id(self):
        """(color_type_key, depth, has_trns) for format-equality checks."""
        raise NotImplementedError


class RGB8(Fixture):
    def __init__(self, name, w, h, grid, trns_color=None, interlace=False):
        super().__init__(name, w, h)
        self.grid = grid
        self.trns_color = trns_color
        self.interlace = interlace

    def png_params(self):
        trns = None
        if self.trns_color is not None:
            r, g, b = self.trns_color
            trns = struct.pack(">HHH", r, g, b)
        return (self.w, self.h, 2, 8, None, trns, self.interlace)

    def samples(self, x, y):
        return self.grid[y][x]

    def canon(self, x, y):
        r, g, b = self.grid[y][x]
        a = 0 if self.trns_color is not None and (r, g, b) == self.trns_color else 65535
        return (r * 257, g * 257, b * 257, a)

    def fmt_desc(self):
        return "RGB8" + ("+tRNS" if self.trns_color is not None else "")

    def format_id(self):
        return ("truecolor", 8)


class RGBA8(Fixture):
    def __init__(self, name, w, h, grid, interlace=False):
        super().__init__(name, w, h)
        self.grid = grid

    def png_params(self):
        return (self.w, self.h, 6, 8, None, None, False)

    def samples(self, x, y):
        return self.grid[y][x]

    def canon(self, x, y):
        r, g, b, a = self.grid[y][x]
        return (r * 257, g * 257, b * 257, a * 257)

    def fmt_desc(self):
        return "RGBA8"

    def format_id(self):
        return ("truecolor_alpha", 8)


class RGB16(Fixture):
    def __init__(self, name, w, h, grid):
        super().__init__(name, w, h)
        self.grid = grid

    def png_params(self):
        return (self.w, self.h, 2, 16, None, None, False)

    def samples(self, x, y):
        return self.grid[y][x]

    def canon(self, x, y):
        r, g, b = self.grid[y][x]
        return (r, g, b, 65535)

    def fmt_desc(self):
        return "RGB16"

    def format_id(self):
        return ("truecolor", 16)


class RGBA16(Fixture):
    def __init__(self, name, w, h, grid):
        super().__init__(name, w, h)
        self.grid = grid

    def png_params(self):
        return (self.w, self.h, 6, 16, None, None, False)

    def samples(self, x, y):
        return self.grid[y][x]

    def canon(self, x, y):
        return self.grid[y][x]

    def fmt_desc(self):
        return "RGBA16"

    def format_id(self):
        return ("truecolor_alpha", 16)


class Gray(Fixture):
    def __init__(self, name, w, h, grid, depth, trns_value=None):
        super().__init__(name, w, h)
        self.grid = grid
        self.depth = depth
        self.trns_value = trns_value

    def png_params(self):
        trns = None
        if self.trns_value is not None:
            trns = struct.pack(">H", self.trns_value)
        return (self.w, self.h, 0, self.depth, None, trns, False)

    def samples(self, x, y):
        return (self.grid[y][x],)

    def canon(self, x, y):
        v = self.grid[y][x]
        maxv = (1 << self.depth) - 1
        k = v * 65535 // maxv
        a = 0 if self.trns_value is not None and v == self.trns_value else 65535
        return (k, k, k, a)

    def fmt_desc(self):
        return "grayscale{d}".format(d=self.depth) + ("+tRNS" if self.trns_value is not None else "")

    def format_id(self):
        return ("grayscale", self.depth)


class GrayAlpha8(Fixture):
    def __init__(self, name, w, h, grid):
        super().__init__(name, w, h)
        self.grid = grid

    def png_params(self):
        return (self.w, self.h, 4, 8, None, None, False)

    def samples(self, x, y):
        return self.grid[y][x]

    def canon(self, x, y):
        g, a = self.grid[y][x]
        return (g * 257, g * 257, g * 257, a * 257)

    def fmt_desc(self):
        return "grayscale-alpha8"

    def format_id(self):
        return ("grayscale_alpha", 8)


class Gray16(Fixture):
    def __init__(self, name, w, h, grid):
        super().__init__(name, w, h)
        self.grid = grid

    def png_params(self):
        return (self.w, self.h, 0, 16, None, None, False)

    def samples(self, x, y):
        return (self.grid[y][x],)

    def canon(self, x, y):
        g = self.grid[y][x]
        return (g, g, g, 65535)

    def fmt_desc(self):
        return "grayscale16"

    def format_id(self):
        return ("grayscale", 16)


class Indexed(Fixture):
    def __init__(self, name, w, h, palette, idx_grid, depth, alpha=None):
        super().__init__(name, w, h)
        self.palette = palette  # list of (r, g, b) or (r, g, b, a)
        self.idx_grid = idx_grid
        self.depth = depth
        self.alpha = alpha  # list of alpha values (tRNS) or None

    def png_params(self):
        trns = bytes(self.alpha) if self.alpha is not None else None
        return (self.w, self.h, 3, self.depth, self.palette, trns, False)

    def samples(self, x, y):
        return (self.idx_grid[y][x],)

    def canon(self, x, y):
        e = self.palette[self.idx_grid[y][x]]
        a = self.alpha[self.idx_grid[y][x]] if self.alpha is not None else 255
        return (e[0] * 257, e[1] * 257, e[2] * 257, a * 257)

    def fmt_desc(self):
        return "indexed{d}".format(d=self.depth) + ("+tRNS" if self.alpha is not None else "")

    def format_id(self):
        return ("indexed", self.depth)


# ---------------------------------------------------------------------------
# Reference model
# ---------------------------------------------------------------------------

def ref_diff(parent, child):
    ow = min(parent.w, child.w)
    oh = min(parent.h, child.h)
    changed = 0
    for y in range(oh):
        for x in range(ow):
            if parent.canon(x, y) != child.canon(x, y):
                changed += 1
    return changed + child.pixels() - ow * oh


def ref_chain(images):
    """Returns (parents, diffs) with earliest-parent tie-break."""
    parents = [0] * len(images)
    diffs = [0] * len(images)
    for i in range(1, len(images)):
        best_j = 0
        best_d = None
        for j in range(i):
            d = ref_diff(images[j], images[i])
            if best_d is None or d < best_d:
                best_d = d
                best_j = j
        parents[i] = best_j
        diffs[i] = best_d
    return parents, diffs


def join_desc(a, b):
    def has_color(f):
        return f.format_id()[0] in ("truecolor", "truecolor_alpha", "indexed")

    def has_alpha(f):
        ct = f.format_id()[0]
        if ct in ("grayscale_alpha", "truecolor_alpha"):
            return True
        return getattr(f, "trns_color", None) is not None or getattr(f, "alpha", None) is not None or getattr(f, "trns_value", None) is not None

    depth = max(a.format_id()[1], b.format_id()[1])
    if has_color(a) or has_color(b):
        kind = "RGBA" if (has_alpha(a) or has_alpha(b)) else "RGB"
    else:
        kind = "grayscale-alpha" if (has_alpha(a) or has_alpha(b)) else "grayscale"
    return "{kind}{depth}".format(kind=kind, depth=depth)


def ref_warnings(images, parents, diffs, dup_paths=(), single=False):
    out = []
    for p in dup_paths:
        out.append("duplicate path '{p}' ignored (first occurrence kept)".format(p=p))
    if single:
        out.append("only one input file; the chain is trivial (root stored raw)")
    for i in range(1, len(images)):
        child = images[i]
        par = images[parents[i]]
        if (child.w, child.h) != (par.w, par.h):
            ow, oh = min(child.w, par.w), min(child.h, par.h)
            outside = child.pixels() - ow * oh
            out.append(
                "{n}: size {w}x{h} differs from parent {pn} ({pw}x{ph}); "
                "compared top-left-aligned overlap {ow}x{oh} "
                "({out} out-of-overlap pixels counted as changed)".format(
                    n=child.name, w=child.w, h=child.h, pn=par.name, pw=par.w, ph=par.h,
                    ow=ow, oh=oh, out=outside))
        if child.format_id() != par.format_id():
            out.append(
                "{n}: pixel format {f} differs from parent {pn} ({pf}); "
                "both promoted to {j} for comparison".format(
                    n=child.name, f=child.fmt_desc(), pn=par.name, pf=par.fmt_desc(),
                    j=join_desc(child, par)))
        if diffs[i] == child.pixels():
            out.append(
                "{n}: best diff ({d} pixels) equals its full pixel count; "
                "the diff chain saves nothing for this file".format(n=child.name, d=diffs[i]))
    return out


def build_expected(args, images_by_arg, dup_paths=(), single=False):
    images = [images_by_arg[a] for a in args]
    # de-duplicate args the same way the tool does
    uniq_args = []
    for a in args:
        if a not in uniq_args:
            uniq_args.append(a)
    images = [images_by_arg[a] for a in uniq_args]
    parents, diffs = ref_chain(images)
    raw = sum(im.pixels() for im in images)
    stored = images[0].pixels() + sum(diffs[1:])
    graph = {}
    for i, im in enumerate(images):
        graph[im.name] = None if i == 0 else [images[parents[i]].name, diffs[i]]
    return {
        "graph": graph,
        "summary": {"raw": raw, "diff": stored, "ratio_exact": stored / raw},
        "warnings": ref_warnings(images, parents, diffs, dup_paths, single),
    }


# ---------------------------------------------------------------------------
# Fixture construction
# ---------------------------------------------------------------------------

def main():
    os.makedirs(PNG_DIR, exist_ok=True)
    os.makedirs(EXP_DIR, exist_ok=True)

    # ---------------- series A: homogeneous RGB8 64x48 ---------------------
    W, H = 64, 48
    rnd = random.Random(1001)
    a1 = [[(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256)) for _ in range(W)] for _ in range(H)]
    all_pos = [(x, y) for y in range(H) for x in range(W)]

    def bump(c, k=77):
        return ((c[0] + k) % 256, (c[1] + 33) % 256, (c[2] + 51) % 256)

    a2_pos = rnd.sample(all_pos, 10)
    rest = [p for p in all_pos if p not in set(a2_pos)]
    a3_pos = rnd.sample(rest, 200)
    rest3 = [p for p in all_pos if p not in set(a3_pos) and p not in set(a2_pos)]
    a5_fresh = rnd.sample(rest3, 50)

    def clone(g):
        return [row[:] for row in g]

    g2 = clone(a1)
    for (x, y) in a2_pos:
        g2[y][x] = bump(a1[y][x])
    g3 = clone(a1)
    for (x, y) in a3_pos:
        g3[y][x] = bump(a1[y][x])
    g4 = clone(g3)
    a4_pos = rnd.sample(a3_pos, 7)
    for (x, y) in a4_pos:
        g4[y][x] = bump(g3[y][x], 11)
    g5 = clone(a1)
    a5_a3 = rnd.sample(a3_pos, 60)
    for (x, y) in a5_a3:
        g5[y][x] = g3[y][x]
    for (x, y) in a2_pos:
        g5[y][x] = g2[y][x]
    for (x, y) in a5_fresh:
        g5[y][x] = bump(a1[y][x], 5)
    g6 = clone(a1)
    g7 = [[(255 - c[0], 255 - c[1], 255 - c[2]) for c in row] for row in a1]

    A = [
        RGB8("png/A1.png", W, H, a1),
        RGB8("png/A2.png", W, H, g2),
        RGB8("png/A3.png", W, H, g3),
        RGB8("png/A4.png", W, H, g4),
        RGB8("png/A5.png", W, H, g5),
        RGB8("png/A6.png", W, H, g6),
        RGB8("png/A7.png", W, H, g7),
    ]

    # ---------------- series B: mixed formats, base 50x40 ------------------
    W2, H2 = 50, 40
    colors = [((16 * i + 1) % 256, (16 * i + 2) % 256, (16 * i + 3) % 256) for i in range(16)]
    rnd2 = random.Random(3003)
    b1_idx = [[rnd2.randrange(16) for _ in range(W2)] for _ in range(H2)]
    b1 = [[colors[b1_idx[y][x]] for x in range(W2)] for y in range(H2)]

    B = []
    B.append(RGB8("png/B1.png", W2, H2, b1))
    b2 = [[b1[y][x] + (255,) for x in range(W2)] for y in range(H2)]
    B.append(RGBA8("png/B2.png", W2, H2, b2))
    b3 = [[b1[y][x][0] for x in range(W2)] for y in range(H2)]
    B.append(Gray("png/B3.png", W2, H2, b3, 8))
    B.append(Indexed("png/B4.png", W2, H2, colors, b1_idx, 8))
    b5 = [[b3[y][x] * 257 for x in range(W2)] for y in range(H2)]
    B.append(Gray16("png/B5.png", W2, H2, b5))
    b6 = [row[:] for row in b5]
    for (x, y) in [(0, 0), (7, 3), (25, 39)]:
        b6[y][x] += 1
    B.append(Gray16("png/B6.png", W2, H2, b6))
    W7, H7 = 60, 50
    b7 = [[b1[y][x] if (x < W2 and y < H2) else colors[rnd2.randrange(16)] for x in range(W7)] for y in range(H7)]
    B.append(RGB8("png/B7.png", W7, H7, b7))
    W8, H8 = 30, 20
    b8 = [[b1[y][x] for x in range(W8)] for y in range(H8)]
    B.append(RGB8("png/B8.png", W8, H8, b8))
    b9 = [[b1[y][x] + (255,) for x in range(W2)] for y in range(H2)]
    B.append(RGBA8("png/B9.png", W2, H2, b9))
    b10 = [[(x + y) % 2 for x in range(W2)] for y in range(H2)]
    B.append(Gray("png/B10.png", W2, H2, b10, 1))
    B.append(RGB8("png/B11.png", W2, H2, b1, interlace=True))
    B.append(RGB8("png/B12.png", W2, H2, b1, trns_color=colors[0]))
    b13 = [[(b8[y][x][0] * 257, b8[y][x][1] * 257, b8[y][x][2] * 257, 65535) for x in range(W8)] for y in range(H8)]
    B.append(RGBA16("png/B13.png", W8, H8, b13))
    b14 = [[(b3[y][x], 255) for x in range(W2)] for y in range(H2)]
    B.append(GrayAlpha8("png/B14.png", W2, H2, b14))
    B.append(Indexed("png/B15.png", W2, H2, colors, b1_idx, 8,
                     alpha=[0 if i == 1 else 255 for i in range(16)]))
    rnd3 = random.Random(4004)
    b16_idx = [[rnd3.randrange(4) for _ in range(W2)] for _ in range(H2)]
    B.append(Indexed("png/B16.png", W2, H2, colors[0:4], b16_idx, 2))

    # ---------------- write PNGs -------------------------------------------
    for im in A + B:
        write_png(os.path.join(HERE, im.name), im)

    # ---------------- edge-case files --------------------------------------
    shutil.copyfile(os.path.join(HERE, "png/A1.png"), os.path.join(HERE, "png/single.png"))
    shutil.copyfile(os.path.join(HERE, "png/A2.png"), os.path.join(HERE, 'png/q"uote \\ and ünïcode.png'))
    with open(os.path.join(HERE, "png/B1.png"), "rb") as f:
        b1_bytes = f.read()
    with open(os.path.join(HERE, "png/truncated.png"), "wb") as f:
        f.write(b1_bytes[:100])
    with open(os.path.join(HERE, "png/empty.png"), "wb") as f:
        f.write(b"")
    with open(os.path.join(HERE, "png/not_png.bin"), "wb") as f:
        f.write(b"this is definitely not a png file\n")

    # ---------------- reference sanity anchors -----------------------------
    def d(parent, child):  # mirror of the tool: diff of child against parent
        return ref_diff(parent, child)

    assert d(A[1], A[0]) == 10
    assert d(A[2], A[0]) == 200
    assert d(A[3], A[2]) == 7
    assert d(A[5], A[0]) == 0
    assert d(A[6], A[0]) == 3072
    assert d(B[1], B[0]) == 0
    assert d(B[3], B[0]) == 0
    assert d(B[4], B[2]) == 0
    assert d(B[5], B[4]) == 3
    assert d(B[5], B[2]) == 3
    assert d(B[0], B[6]) == 1000  # B7 (60x50) against B1 (50x40): overlap identical + 1000 new
    assert d(B[0], B[7]) == 0     # B8 (30x20 crop) against B1
    assert d(B[10], B[0]) == 0
    assert d(B[7], B[12]) == 0
    assert d(B[2], B[13]) == 0
    assert d(B[0], B[2]) == 2000
    assert d(B[0], B[9]) == 2000
    print("reference anchors OK")

    # ---------------- expected outputs --------------------------------------
    images_by_arg = {}
    for im in A + B:
        images_by_arg[im.name] = im
    single_im = RGB8("png/single.png", W, H, a1)
    images_by_arg["png/single.png"] = single_im
    weird_im = RGB8('png/q"uote \\ and ünïcode.png', W, H, g2)
    images_by_arg['png/q"uote \\ and ünïcode.png'] = weird_im

    scenarios = {
        "seriesA": ["png/A%d.png" % i for i in range(1, 8)],
        "seriesA_strict": ["png/A%d.png" % i for i in range(1, 8)],
        "seriesB": ["png/B%d.png" % i for i in range(1, 17)],
        "single": ["png/single.png"],
        "dup": ["png/A1.png", "png/A2.png", "png/A1.png"],
        "weird": ["png/A1.png", 'png/q"uote \\ and ünïcode.png'],
    }

    for name, args in scenarios.items():
        dup_paths = [p for i, p in enumerate(args) if p in args[:i]]
        exp = build_expected(args, images_by_arg, dup_paths=dup_paths, single=(name == "single"))
        with open(os.path.join(EXP_DIR, name + ".json"), "w") as f:
            json.dump(exp, f, indent=2, ensure_ascii=False)
        os.makedirs(os.path.join(HERE, "args"), exist_ok=True)
        with open(os.path.join(HERE, "args", name + ".args"), "w") as f:
            f.write(" ".join(shlex.quote(a) for a in args) + "\n")
        print("wrote expected/%s.json  (raw=%d diff=%d warnings=%d)"
              % (name, exp["summary"]["raw"], exp["summary"]["diff"], len(exp["warnings"])))

    print("done")


if __name__ == "__main__":
    main()
