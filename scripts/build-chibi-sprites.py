#!/usr/bin/env python3
"""
Deterministic pixel-sprite builder enforcing docs/art-rubric.md §2.1:
  - Native logical-grid sampling (NO cross-grid undersampling / pitch crushing)
  - NO coarse dark-pixel inflation threshold (preserves crisp 1px eyes & glasses)
  - Hard binary alpha (0 or 255 only; semi_alpha == 0)
  - Flat palette capped at <= 12 colors per character
  - Single clean base sprite + explicit symmetrical eye coordinates
    (code switches WORKING / WAITING / IDLE states with zero frame jitter)

Exports:
  - Base pack (public repo, original characters only): Assets/ChibiSprites/characters.json
  - Optional local DLC pack (gitignored): Assets/ChibiDLC/dafeiyu.json
"""
import argparse
import json
import pathlib
import sys
from collections import Counter
from PIL import Image, ImageDraw

OUTLINE_HEX = "#1a1626"
OUTLINE_RGB = (26, 22, 38)


def find_bands(arr, thr=5):
    out, start = [], None
    for i, v in enumerate(arr):
        if v > thr and start is None:
            start = i
        elif v <= thr and start is not None:
            out.append((start, i - 1))
            start = None
    if start is not None:
        out.append((start, len(arr) - 1))
    return out


def native_pitch_and_offset(px, x0, y0, x1, y1, p_lo=9.5, p_hi=12.5):
    ex = [0.0] * (x1 - x0)
    ey = [0.0] * (y1 - y0)
    for y in range(y0, y1):
        for x in range(x0, x1):
            a, b, c = px[x, y], px[x + 1, y], px[x, y + 1]
            if a[3] > 64 or b[3] > 64:
                ex[x - x0] += abs(a[0] - b[0]) + abs(a[1] - b[1]) + abs(a[2] - b[2]) + abs(a[3] - b[3])
            if a[3] > 64 or c[3] > 64:
                ey[y - y0] += abs(a[0] - c[0]) + abs(a[1] - c[1]) + abs(a[2] - c[2]) + abs(a[3] - c[3])

    def best_off(arr, p):
        best = (-1.0, 0.0)
        n = len(arr)
        for j in range(36):
            off = p * j / 36.0
            s, cnt, k = 0.0, 0, 0
            while True:
                pos = int(round(off + k * p))
                if pos >= n - 1:
                    break
                s += arr[pos]
                cnt += 1
                k += 1
            if cnt > 0 and s / cnt > best[0]:
                best = (s / cnt, off)
        return best

    best_p = (-1.0, 10.6, 0.0, 0.0)
    for i in range(61):
        p = p_lo + (p_hi - p_lo) * i / 60.0
        sx, ox = best_off(ex, p)
        sy, oy = best_off(ey, p)
        if sx + sy > best_p[0]:
            best_p = (sx + sy, p, ox, oy)
    return best_p[1], best_p[2], best_p[3]


def sample_native(im, bbox, pitch, ox, oy):
    px = im.load()
    x0, y0, x1, y1 = bbox
    cols = []
    k = -1
    while True:
        cx = x0 + ox + k * pitch
        if cx > x1 + pitch * 0.5:
            break
        if cx + pitch > x0:
            cols.append((cx, cx + pitch))
        k += 1
    rows = []
    k = -1
    while True:
        cy = y0 + oy + k * pitch
        if cy > y1 + pitch * 0.5:
            break
        if cy + pitch > y0:
            rows.append((cy, cy + pitch))
        k += 1

    grid = []
    for ry0, ry1 in rows:
        row = []
        for rx0, rx1 in cols:
            cx = (rx0 + rx1) * 0.5
            cy = (ry0 + ry1) * 0.5
            hw = max(1.0, pitch * 0.22)
            hh = max(1.0, pitch * 0.22)
            ix0 = max(0, int(round(cx - hw)))
            ix1 = min(im.width, int(round(cx + hw)) + 1)
            iy0 = max(0, int(round(cy - hh)))
            iy1 = min(im.height, int(round(cy + hh)) + 1)
            opaque, total = 0, 0
            vals = []
            for y in range(iy0, max(iy0 + 1, iy1)):
                for x in range(ix0, max(ix0 + 1, ix1)):
                    r, g, b, a = px[x, y]
                    total += 1
                    if a >= 140:
                        opaque += 1
                        vals.append((r, g, b))
            if total > 0 and opaque * 2 >= total and vals:
                rs = sorted(v[0] for v in vals)
                gs = sorted(v[1] for v in vals)
                bs = sorted(v[2] for v in vals)
                m = len(rs) // 2
                col = (rs[m], gs[m], bs[m])
                lum = 0.299 * col[0] + 0.587 * col[1] + 0.114 * col[2]
                row.append((*OUTLINE_RGB, 255) if lum < 44 else (*col, 255))
            else:
                row.append((0, 0, 0, 0))
        grid.append(row)

    h, w = len(grid), len(grid[0])
    mx0, mx1, my0, my1 = w, -1, h, -1
    for y in range(h):
        for x in range(w):
            if grid[y][x][3] == 255:
                mx0 = min(mx0, x)
                mx1 = max(mx1, x)
                my0 = min(my0, y)
                my1 = max(my1, y)
    return [r[mx0:mx1 + 1] for r in grid[my0:my1 + 1]]


def d2(a, b):
    return (a[0] - b[0]) ** 2 + (a[1] - b[1]) ** 2 + (a[2] - b[2]) ** 2


def quantize_flat(grid, max_colors=10, min_dist=13):
    out = [list(r) for r in grid]
    h, w = len(out), len(out[0])
    coords, non_out = [], []
    for y in range(h):
        for x in range(w):
            c = out[y][x]
            if c[3] == 255 and c[:3] != OUTLINE_RGB:
                coords.append((x, y))
                non_out.append(c[:3])
    budget = max_colors - 1
    strip = Image.new("RGB", (len(non_out), 1))
    strip.putdata(non_out)
    q = strip.quantize(colors=budget, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
    mapped = list(q.convert("RGB").get_flattened_data())
    buckets = {}
    for orig, mp in zip(non_out, mapped):
        buckets.setdefault(mp, []).append(orig)
    centers = {}
    for mp, vals in buckets.items():
        rs = sorted(v[0] for v in vals)
        gs = sorted(v[1] for v in vals)
        bs = sorted(v[2] for v in vals)
        m = len(vals) // 2
        centers[mp] = (rs[m], gs[m], bs[m])
    kept = []
    for mp, vals in sorted(buckets.items(), key=lambda kv: -len(kv[1])):
        mc = centers[mp]
        if all(d2(mc, k) > min_dist * min_dist for k in kept):
            kept.append(mc)
    for (x, y), orig in zip(coords, non_out):
        out[y][x] = (*min(kept, key=lambda k: d2(orig, k)), 255)
    # Remove isolated 1px orphan specks
    for y in range(h):
        for x in range(w):
            if out[y][x][3] == 255:
                nbrs = sum(
                    1 for dy, dx in [(-1, 0), (1, 0), (0, -1), (0, 1)]
                    if 0 <= y + dy < h and 0 <= x + dx < w and out[y + dy][x + dx][3] == 255
                )
                if nbrs == 0:
                    out[y][x] = (0, 0, 0, 0)
    return out


def skin_color_at(grid, x0, y0, x1, y1):
    cnt = Counter()
    for y in range(max(0, y0), min(len(grid), y1 + 1)):
        for x in range(max(0, x0), min(len(grid[0]), x1 + 1)):
            c = grid[y][x]
            if c[3] == 255 and c[0] > 215 and c[1] > 165 and c[0] > c[2]:
                cnt[c[:3]] += 1
    if not cnt:
        raise ValueError("Could not detect skin color in face region")
    return cnt.most_common(1)[0][0]


def rgb_hex(rgb):
    return f"#{rgb[0]:02x}{rgb[1]:02x}{rgb[2]:02x}"


# Explicitly verified eye specs per character (rows verified against ASCII probe!)
# Format:
#   clear_box: (x0, y0, x1, y1) wiped to flat skin color before stamping crisp eyes
#   working_px: exact [[x, y], ...] coordinates stamped in #1a1626
#   waiting_px: exact [[x, y], ...] coordinates (shifted 1px up for attentive gaze)
#   idle_px:    exact [[x, y], ...] coordinates (clean horizontal closed dashes `- -`)
#   chin_y:     bottom edge of chin (used for vertical desk alignment)
#   crown_y:    top of main hair silhouette (excluding thin ahoge/bun for consistent eye height)
EYE_SPECS = {
    "ahoge": {
        # rows 24-26, left eye x=14, right eye x=22 (stray gray col 13 wiped cleanly!)
        "clear_box": (12, 23, 24, 27),
        "force_skin_px": [[13, 24], [13, 25], [13, 26]],
        "working_px": [[14, 24], [14, 25], [14, 26], [22, 24], [22, 25], [22, 26]],
        "waiting_px": [[14, 23], [14, 24], [14, 25], [22, 23], [22, 24], [22, 25]],
        "idle_px":    [[13, 26], [14, 26], [15, 26], [21, 26], [22, 26], [23, 26]],
        "eye_cx": 18, "eye_cy": 25, "chin_y": 33, "crown_y": 9,
        "provider_hint": ["ag"],
    },
    "twin": {
        # rows 19-22, left eye x=15, right eye x=23 (clean stray green/gray dots at x=14,22!)
        "clear_box": (13, 19, 25, 23),
        "force_skin_px": [[14, 20], [14, 21], [14, 22], [22, 20], [22, 21], [22, 22]],
        "working_px": [[15, 20], [15, 21], [15, 22], [23, 20], [23, 21], [23, 22]],
        "waiting_px": [[15, 19], [15, 20], [15, 21], [23, 19], [23, 20], [23, 21]],
        "idle_px":    [[14, 22], [15, 22], [16, 22], [22, 22], [23, 22], [24, 22]],
        "eye_cx": 19, "eye_cy": 21, "chin_y": 29, "crown_y": 4,
        "provider_hint": ["ag"],
    },
    "glasses": {
        # Symmetric crisp 1px rounded frames reconstructed cleanly around x=10 & x=20!
        "clear_box": (6, 23, 24, 29),
        "frame_px": (
            # Top horizontal bars (y=23)
            [[x, 23] for x in range(7, 13)] + [[x, 23] for x in range(18, 24)]
            # Bottom horizontal bars (y=29)
            + [[x, 29] for x in range(7, 13)] + [[x, 29] for x in range(18, 24)]
            # Side vertical bars (y=24..28)
            + [[6, y] for y in range(24, 29)] + [[13, y] for y in range(24, 29)]
            + [[17, y] for y in range(24, 29)] + [[24, y] for y in range(24, 29)]
            # Bridge (y=25)
            + [[14, 25], [15, 25], [16, 25]]
        ),
        "working_px": [[10, 25], [10, 26], [10, 27], [20, 25], [20, 26], [20, 27]],
        "waiting_px": [[10, 24], [10, 25], [10, 26], [20, 24], [20, 25], [20, 26]],
        "idle_px":    [[9, 27], [10, 27], [11, 27], [19, 27], [20, 27], [21, 27]],
        "eye_cx": 15, "eye_cy": 26, "chin_y": 34, "crown_y": 7,
        "provider_hint": ["cx"],
    },
    "cat": {
        # Native cat eyes are ALREADY clean at x=14 and x=23, rows 22..25 -> tighten to crisp 1x3!
        "clear_box": (12, 22, 25, 26),
        "working_px": [[14, 22], [14, 23], [14, 24], [22, 22], [22, 23], [22, 24]],
        "waiting_px": [[14, 21], [14, 22], [14, 23], [22, 21], [22, 22], [22, 23]],
        "idle_px":    [[13, 24], [14, 24], [15, 24], [21, 24], [22, 24], [23, 24]],
        "eye_cx": 18, "eye_cy": 23, "chin_y": 32, "crown_y": 6,
        "provider_hint": ["ag"],
    },
    "hairpin": {
        # Stray gray col 15 beside left eye wiped cleanly; symmetric x=14 & x=22!
        "clear_box": (12, 18, 24, 21),
        "working_px": [[14, 18], [14, 19], [14, 20], [22, 18], [22, 19], [22, 20]],
        "waiting_px": [[14, 17], [14, 18], [14, 19], [22, 17], [22, 18], [22, 19]],
        "idle_px":    [[13, 20], [14, 20], [15, 20], [21, 20], [22, 20], [23, 20]],
        "eye_cx": 18, "eye_cy": 19, "chin_y": 27, "crown_y": 2,
        "provider_hint": ["cx"],
    },
    "beanie": {
        # Clean stray brown dots at x=12,21; symmetric eyes x=11 & x=21!
        "clear_box": (10, 22, 23, 25),
        "force_skin_px": [[11, 21], [11, 22], [11, 23], [11, 24], [12, 22], [12, 23], [12, 24], [20, 22], [20, 23], [20, 24], [21, 21], [21, 22], [21, 23], [21, 24]],
        "working_px": [[12, 22], [12, 23], [12, 24], [20, 22], [20, 23], [20, 24]],
        "waiting_px": [[12, 21], [12, 22], [12, 23], [20, 21], [20, 22], [20, 23]],
        "idle_px":    [[11, 24], [12, 24], [13, 24], [19, 24], [20, 24], [21, 24]],
        "eye_cx": 16, "eye_cy": 23, "chin_y": 31, "crown_y": 4,
        "provider_hint": ["cc"],
    },
    "dafeiyu": {
        # Native eyes ALREADY perfect at x=17 and x=25, rows 27..29!
        "clear_box": (15, 26, 27, 30),
        "working_px": [[17, 27], [17, 28], [17, 29], [25, 27], [25, 28], [25, 29]],
        "waiting_px": [[17, 26], [17, 27], [17, 28], [25, 26], [25, 27], [25, 28]],
        "idle_px":    [[16, 29], [17, 29], [18, 29], [24, 29], [25, 29], [26, 29]],
        "eye_cx": 21, "eye_cy": 28, "chin_y": 35, "crown_y": 7,
        "provider_hint": ["ds", "deepseek"],
        "match_keywords": ["deepseek", "dafeiyu", "大肥鱼", "whale"],
        "is_dlc": True,
    },
}


def patch_base_sprite(grid, spec, name):
    """Wipe eye zone cleanly to flat skin color and lock crisp symmetrical glasses frame (if any)."""
    out = [list(r) for r in grid]
    h, w = len(out), len(out[0])
    x0, y0, x1, y1 = spec["clear_box"]
    skin = skin_color_at(out, x0, y0, x1, y1)

    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            if 0 <= y < h and 0 <= x < w:
                # Only overwrite face interior (do not punch holes into hair bangs touching top corner!)
                if name == "glasses":
                    out[y][x] = (*skin, 255)
                else:
                    # Preserve solid bangs ONLY at top row if surrounded by dark/hair above
                    c = out[y][x]
                    is_hair = (c[3] == 255 and c[:3] != OUTLINE_RGB and c[:3] != skin)
                    if not is_hair:
                        out[y][x] = (*skin, 255)

    # Explicitly wipe any stray AI fringe dots adjacent to eyes (symmetric 1px-clean guarantee)
    for fx, fy in spec.get("force_skin_px", []):
        if 0 <= fy < h and 0 <= fx < w:
            out[fy][fx] = (*skin, 255)

    # Extra clean pass on exact eye pixels to guarantee skin beneath waiting/working/idle
    for key in ("working_px", "waiting_px", "idle_px"):
        for ex, ey in spec[key]:
            if 0 <= ey < h and 0 <= ex < w:
                out[ey][ex] = (*skin, 255)

    # Lift dark navy slightly on dafeiyu DLC so whale tail reads cleanly on dark OLED floor
    if name == "dafeiyu":
        for y in range(h):
            for x in range(w):
                c = out[y][x]
                if c[3] == 255 and c[:3] != OUTLINE_RGB:
                    r, g, b = c[:3]
                    if b > r + 10 and r < 72 and g < 72 and b < 115:
                        out[y][x] = (min(255, r + 18), min(255, g + 24), min(255, b + 36), 255)

    # Stamp crisp symmetric glasses frame AFTER clearing face
    if "frame_px" in spec:
        for fx, fy in spec["frame_px"]:
            if 0 <= fy < h and 0 <= fx < w:
                out[fy][fx] = (*OUTLINE_RGB, 255)

    return out


def encode_character(name, base_grid, spec):
    """Encode a single clean base sprite + explicit eye overlay coordinates + hard QA checks."""
    h, w = len(base_grid), len(base_grid[0])
    semi = sum(1 for r in base_grid for c in r if 0 < c[3] < 255)
    assert semi == 0, f"FAIL {name}: semi_alpha={semi} > 0"

    colors = sorted({c[:3] for r in base_grid for c in r if c[3] == 255})
    assert len(colors) <= 12, f"FAIL {name}: colors={len(colors)} > 12"

    # Symmetry check on eye coordinates
    for st_key in ("working_px", "waiting_px", "idle_px"):
        pts = spec[st_key]
        xs = [p[0] for p in pts]
        cx = spec["eye_cx"]
        assert abs(((min(xs) + max(xs)) / 2.0) - cx) <= 0.5, f"FAIL {name} {st_key}: asymmetric eyes around cx={cx}: {pts}"

    # Verify eyes sit cleanly within bounds & don't overlap glasses frame
    frame_set = {tuple(p) for p in spec.get("frame_px", [])}
    for st_key in ("working_px", "waiting_px", "idle_px"):
        for ex, ey in spec[st_key]:
            assert 0 <= ex < w and 0 <= ey < h, f"FAIL {name} {st_key}: eye OOB ({ex},{ey})"
            assert (ex, ey) not in frame_set, f"FAIL {name} {st_key}: eye hits glasses frame ({ex},{ey})"

    # Compact indexed palette mapping
    alpha_tokens = "ABCDEFGHIJKL"
    pal_map = {OUTLINE_RGB: "O"}
    palette_hex = {"O": OUTLINE_HEX}
    idx = 0
    for col in colors:
        if col not in pal_map:
            tok = alpha_tokens[idx]
            idx += 1
            pal_map[col] = tok
            palette_hex[tok] = rgb_hex(col)

    rows = [
        "".join("." if c[3] == 0 else pal_map[c[:3]] for c in row)
        for row in base_grid
    ]

    return {
        "id": name,
        "w": w,
        "h": h,
        "eyeCenterX": spec["eye_cx"],
        "eyeCenterY": spec["eye_cy"],
        "chinY": spec["chin_y"],
        "crownY": spec["crown_y"],
        "isDLC": bool(spec.get("is_dlc", False)),
        "providerHints": spec.get("provider_hint", []),
        "matchKeywords": spec.get("match_keywords", []),
        "palette": palette_hex,
        "eyeToken": "O",
        "workingEyes": spec["working_px"],
        "waitingEyes": spec["waiting_px"],
        "idleEyes": spec["idle_px"],
        "rows": rows,
    }, len(colors)


def render_state_img(char_entry, state, dim_idle=False):
    w, h = char_entry["w"], char_entry["h"]
    pal = {k: tuple(int(v[i:i + 2], 16) for i in (1, 3, 5)) for k, v in char_entry["palette"].items()}
    im = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    px = im.load()
    for y, row in enumerate(char_entry["rows"]):
        for x, ch in enumerate(row):
            if ch != ".":
                px[x, y] = (*pal[ch], 255)
    eye_col = (*pal[char_entry["eyeToken"]], 255)
    key = {"working": "workingEyes", "waiting": "waitingEyes", "idle": "idleEyes"}[state]
    for ex, ey in char_entry[key]:
        px[ex, ey] = eye_col
    if dim_idle and state == "idle":
        for y in range(h):
            for x in range(w):
                r, g, b, a = px[x, y]
                if a == 255:
                    px[x, y] = (
                        int(round(r * 0.72 + 30 * 0.28)),
                        int(round(g * 0.72 + 32 * 0.28)),
                        int(round(b * 0.72 + 48 * 0.28)),
                        255,
                    )
    return im


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--b-src", required=True)
    ap.add_argument("--dfy-src", help="Optional local DLC sheet (gitignored Assets/ChibiDLC/)")
    ap.add_argument("--repo-root", default=str(pathlib.Path(__file__).resolve().parent.parent))
    ap.add_argument("--preview-out")
    args = ap.parse_args()

    repo = pathlib.Path(args.repo_root)
    b_im = Image.open(args.b_src).convert("RGBA")
    b_boxes = [
        ("ahoge",   (40, 16, 444, 542), 9),
        ("twin",    (518, 16, 924, 542), 9),
        ("glasses", (1022, 16, 1362, 542), 9),
        ("cat",     (42, 575, 444, 1066), 9),
        ("hairpin", (501, 575, 927, 1066), 9),
        ("beanie",  (1014, 575, 1376, 1066), 11),
    ]

    base_chars = []
    all_entries = []
    for name, box, budget in b_boxes:
        crop = b_im.crop((box[0], box[1], box[2] + 1, box[3] + 1))
        bb_l = crop.split()[3].point(lambda a: 255 if a > 128 else 0).getbbox()
        bb = (box[0] + bb_l[0], box[1] + bb_l[1], box[0] + bb_l[2], box[1] + bb_l[3])
        p, ox, oy = native_pitch_and_offset(b_im.load(), *bb, 9.8, 11.4)
        raw = sample_native(b_im, bb, p, ox, oy)
        q = quantize_flat(raw, max_colors=budget, min_dist=13)
        patched = patch_base_sprite(q, EYE_SPECS[name], name)
        entry, nc = encode_character(name, patched, EYE_SPECS[name])
        base_chars.append(entry)
        all_entries.append(entry)
        print(f"PASS base  {name:8s} {entry['w']}x{entry['h']} colors={nc:2d} semi=0 pitch={p:.2f}")

    base_out = repo / "Assets" / "ChibiSprites" / "characters.json"
    base_out.parent.mkdir(parents=True, exist_ok=True)
    base_out.write_text(
        json.dumps({"schemaVersion": 1, "packName": "watchwatch-chibi-base", "license": "Original (WatchWatch)", "characters": base_chars}, indent=2),
        encoding="utf-8",
    )
    print(f"WROTE {base_out} ({len(base_chars)} characters)")

    if args.dfy_src:
        dfy_im = Image.open(args.dfy_src).convert("RGBA")
        dw, dh = dfy_im.size
        dpx = dfy_im.load()
        cb = find_bands([sum(1 for y in range(dh) if dpx[x, y][3] > 128) for x in range(dw)], 5)
        c0 = cb[0]
        crop = dfy_im.crop((c0[0], 0, c0[1] + 1, dh))
        bb_l = crop.split()[3].point(lambda a: 255 if a > 128 else 0).getbbox()
        bb = (c0[0] + bb_l[0], bb_l[1], c0[0] + bb_l[2], bb_l[3])
        p, ox, oy = native_pitch_and_offset(dpx, *bb, 10.5, 13.5)
        raw = sample_native(dfy_im, bb, p, ox, oy)
        q = quantize_flat(raw, max_colors=11, min_dist=12)
        patched = patch_base_sprite(q, EYE_SPECS["dafeiyu"], "dafeiyu")
        entry, nc = encode_character("dafeiyu", patched, EYE_SPECS["dafeiyu"])
        all_entries.append(entry)
        print(f"PASS dlc   dafeiyu  {entry['w']}x{entry['h']} colors={nc:2d} semi=0 pitch={p:.2f}")

        dlc_out = repo / "Assets" / "ChibiDLC" / "dafeiyu.json"
        dlc_out.parent.mkdir(parents=True, exist_ok=True)
        dlc_out.write_text(
            json.dumps({"schemaVersion": 1, "packName": "dlc-dafeiyu", "license": "Local Personal DLC (NOT for public/commercial redistribution)", "characters": [entry]}, indent=2),
            encoding="utf-8",
        )
        print(f"WROTE {dlc_out} (1 DLC character, gitignored)")

    if args.preview_out:
        SC = 5
        cw, ch = 48 * SC, 54 * SC
        sheet = Image.new("RGBA", (cw * 3, ch * len(all_entries)), (26, 22, 38, 255))
        draw = ImageDraw.Draw(sheet)
        for ri, entry in enumerate(all_entries):
            for ci, st in enumerate(("working", "waiting", "idle")):
                im_s = render_state_img(entry, st, dim_idle=True)
                big = im_s.resize((im_s.width * SC, im_s.height * SC), Image.Resampling.NEAREST)
                cx = ci * cw + cw // 2
                by = (ri + 1) * ch - 14
                ox = int(round(entry["eyeCenterX"] * SC))
                sheet.alpha_composite(big, (cx - ox, by - big.height))
                if ri == 0:
                    draw.text((ci * cw + 10, 6), st.upper(), fill=(220, 215, 235))
            tag = f"{entry['id']} ({'DLC' if entry['isDLC'] else 'BASE'}, {entry['w']}x{entry['h']}, {len(entry['palette'])}c)"
            draw.text((8, ri * ch + 6), tag, fill=(185, 210, 235) if entry["isDLC"] else (195, 190, 215))
        sheet.convert("RGB").save(args.preview_out)
        print(f"WROTE QA preview {args.preview_out}")


if __name__ == "__main__":
    main()
