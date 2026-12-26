#!/usr/bin/env python3
"""
Deterministic canonical 37x44 modular chibi parts builder for WatchWatch.

Design invariants (for both random generation AND future custom character creator):
  - Canonical shared grid: w=37, h=44, eyeCenterX=18, eyeCenterY=22, chinY=30, crownY=7
  - Hard binary alpha (0 or 255 only), 1px `#1a1626` outlines
  - Semantic tokens so palettes swap cleanly per slot without altering outlines/glasses:
      O = outline (#1a1626)
      h/H/l = hair dark / mid / highlight
      s/S = skin shadow / base
      c/C/k = outfit shadow / base / highlight
      w = inner shirt / crisp cream collar
      a/A/b = accent/accessory dark / mid / highlight
      p = soft blush pink (#e59a94)
      d = eye pupil / line dark (#1a1626)
      e = eye highlight / bandaid pad (#f8f3eb)
      f = freckle / bandaid warm tone (#b98368)
      r = eyewear rim dark (#3a3140)
      g = eyewear glint (#c8d6e8)
  - Strict glasses interior clearance: left x=12..16 y=20..24, right x=20..24 y=20..24 (5x5).
  - Exports: Assets/ChibiSprites/modular_parts.json
  - Optional preview contact sheet: --preview .test-artifacts/previews/modular_parts_sheet.png
"""
import argparse
import json
import pathlib
from PIL import Image, ImageDraw

W, H = 37, 44
CX = 18  # Exact bilateral center column (0..36)
EYE_LX, EYE_RX, EYE_Y = 14, 22, 22
CHIN_Y, CROWN_Y = 30, 7

OUTLINE_HEX = "#1a1626"
FIXED_TOKENS = {
    "O": "#1a1626",
    "w": "#efe9df",
    "p": "#e69d96",
    "d": "#1a1626",
    "e": "#f8f4ee",
    "f": "#b6836a",
    "r": "#3a303f",
    "g": "#d4e2f0",
}

PALETTES = {
    "hair": [
        {"id": "chestnut", "label": "栗棕", "dark": "#4e2c31", "mid": "#8b5247", "hi": "#ad6e5d"},
        {"id": "plum",     "label": "梅紫", "dark": "#402638", "mid": "#6d425a", "hi": "#8d5c76"},
        {"id": "charcoal", "label": "炭黑", "dark": "#282636", "mid": "#454258", "hi": "#605d76"},
        {"id": "milktea",  "label": "奶茶", "dark": "#5c4237", "mid": "#96715b", "hi": "#b89378"},
        {"id": "slate",    "label": "雾蓝", "dark": "#2f3d56", "mid": "#4d6386", "hi": "#6d84a8"},
        {"id": "sakura",   "label": "樱粉", "dark": "#683c4b", "mid": "#a66477", "hi": "#c98799"},
        {"id": "olive",    "label": "苔绿", "dark": "#333f36", "mid": "#546858", "hi": "#728a74"},
        {"id": "silver",   "label": "银灰", "dark": "#4d5060", "mid": "#80859a", "hi": "#adb2c6"},
    ],
    "outfit": [
        {"id": "mint",     "label": "薄荷", "dark": "#68826a", "mid": "#9eb59c", "hi": "#c0d4bc"},
        {"id": "slate",    "label": "灰蓝", "dark": "#4c5c75", "mid": "#788ba6", "hi": "#9eb0c8"},
        {"id": "apricot",  "label": "暖杏", "dark": "#a6664c", "mid": "#df9b7a", "hi": "#f2bc9e"},
        {"id": "lilac",    "label": "丁香", "dark": "#62547c", "mid": "#988ab4", "hi": "#b8acd0"},
        {"id": "oat",      "label": "燕麦", "dark": "#8c8276", "mid": "#c6bdb0", "hi": "#e0d8cc"},
        {"id": "sage",     "label": "青灰", "dark": "#4c6e6a", "mid": "#7aa09a", "hi": "#9ec2bc"},
        {"id": "burgundy", "label": "酒红", "dark": "#562d3c", "mid": "#86465c", "hi": "#aa687e"},
        {"id": "mustard",  "label": "芥黄", "dark": "#8a6d38", "mid": "#c49d56", "hi": "#e0bc78"},
    ],
    "accent": [
        {"id": "charcoal", "label": "炭灰", "dark": "#302b3c", "mid": "#4c465e", "hi": "#706884"},
        {"id": "cream",    "label": "奶白", "dark": "#968c82", "mid": "#c6beb4", "hi": "#e8e0d6"},
        {"id": "sakura",   "label": "莓粉", "dark": "#6e3e50", "mid": "#a46278", "hi": "#d092a6"},
        {"id": "denim",    "label": "丹宁", "dark": "#344864", "mid": "#546f92", "hi": "#7fa0c4"},
        {"id": "mint",     "label": "松绿", "dark": "#36584e", "mid": "#568274", "hi": "#84b2a2"},
        {"id": "amber",    "label": "琥珀", "dark": "#825228", "mid": "#bc7c3e", "hi": "#e0a668"},
    ],
    "skin": [
        {"id": "peach", "label": "粉桃", "shadow": "#e4b69d", "base": "#fcd8bf"},
        {"id": "cream", "label": "瓷白", "shadow": "#dec4b0", "base": "#f8e3d2"},
        {"id": "wheat", "label": "暖麦", "shadow": "#cea07c", "base": "#ecc2a0"},
        {"id": "honey", "label": "蜜糖", "shadow": "#b68664", "base": "#d8aa86"},
    ],
}


def blank():
    return [["." for _ in range(W)] for _ in range(H)]


def put(grid, x, y, ch):
    if 0 <= x < W and 0 <= y < H:
        grid[y][x] = ch


def fill_rect(grid, x0, y0, x1, y1, ch):
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            put(grid, x, y, ch)


def fill_ellipse(grid, cx, cy, rx, ry, ch):
    for y in range(H):
        for x in range(W):
            dx = (x - cx) / rx
            dy = (y - cy) / ry
            if dx * dx + dy * dy <= 1.0:
                grid[y][x] = ch


def mirror_h(grid):
    for y in range(H):
        for x in range(CX):
            mx = 2 * CX - x
            if 0 <= mx < W:
                if grid[y][x] != "." and grid[y][mx] == ".":
                    grid[y][mx] = grid[y][x]
                elif grid[y][mx] != "." and grid[y][x] == ".":
                    grid[y][x] = grid[y][mx]


def add_outline(grid, outline_ch="O", skip_tokens=()):
    src = [row[:] for row in grid]
    for y in range(H):
        for x in range(W):
            if src[y][x] != ".":
                continue
            hit = False
            for dx, dy in ((-1, 0), (1, 0), (0, -1), (0, 1)):
                nx, ny = x + dx, y + dy
                if 0 <= nx < W and 0 <= ny < H:
                    t = src[ny][nx]
                    if t != "." and t not in skip_tokens and t != outline_ch:
                        hit = True
                        break
            if hit:
                grid[y][x] = outline_ch


def trim_grid(grid):
    ys = [y for y in range(H) if any(c != "." for c in grid[y])]
    if not ys:
        return 0, 0, []
    xs = [x for x in range(W) if any(grid[y][x] != "." for y in ys)]
    x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
    return x0, y0, ["".join(grid[y][x0:x1 + 1]) for y in range(y0, y1 + 1)]


def part(pid, label, slot, z_index, grid, tags=None, conflicts=None, forces_eye=None, weight=1):
    x, y, rows = trim_grid(grid)
    return {
        "id": pid,
        "label": label,
        "slot": slot,
        "zIndex": z_index,
        "tags": tags or [],
        "conflictsWithTags": conflicts or [],
        "forcesEyeStyle": forces_eye,
        "weight": weight,
        "x": x,
        "y": y,
        "rows": rows,
    }


def make_body_base():
    g = blank()
    # Smooth chibi head dome (top hidden under frontHair, rounded cheeks & chin at y=30)
    fill_ellipse(g, CX, 20.5, 8.6, 8.8, "S")
    # Crisp bottom jaw shaping matching chinY=30
    for y in range(26, 30):
        half = {26: 7, 27: 7, 28: 6, 29: 4}[y]
        for x in range(CX - 9, CX + 10):
            if abs(x - CX) > half:
                g[y][x] = "."
            else:
                g[y][x] = "S"
    # Soft forehead shadow row under bangs (y=17..18)
    for x in range(CX - 7, CX + 8):
        if g[18][x] == "S" and abs(x - CX) <= 6:
            g[18][x] = "s"
        if g[17][x] == "S":
            g[17][x] = "s"
    # Subtle side-cheek hair shadow
    for y in range(19, 24):
        put(g, CX - 8, y, "s")
        put(g, CX + 8, y, "s")
    # Cozy neck with crisp under-chin shadow
    fill_rect(g, CX - 2, 29, CX + 2, 32, "s")
    fill_rect(g, CX - 1, 31, CX + 1, 32, "S")
    for x in range(CX - 2, CX + 3):
        put(g, x, 31, "s")
    add_outline(g, "O")
    return g


def make_outfit_base(style):
    """Canonical torso y=31..42 with cozy rounded hands resting along bottom edge."""
    g = blank()
    # Base torso trapezoid / rounded shoulders
    spans = {
        32: 5,
        33: 7,
        34: 8,
        35: 8,
        36: 9,
        37: 9,
        38: 9,
        39: 10,
        40: 10,
        41: 9,
    }
    for y, half in spans.items():
        for x in range(CX - half, CX + half + 1):
            col = "C"
            if abs(x - CX) >= half - 1 or y == 41:
                col = "c"
            elif abs(x - CX) <= half - 4 and y in (34, 35):
                col = "k"
            put(g, x, y, col)

    # Neck collar opening
    fill_rect(g, CX - 2, 31, CX + 2, 32, "w")

    if style == "crew_sweater":
        # Ribbed collar trim + cute vertical knit fold shadows + bright center weave
        for x in range(CX - 3, CX + 4):
            put(g, x, 32, "c")
        put(g, CX - 4, 33, "k")
        put(g, CX + 4, 33, "k")
        for x in range(CX - 2, CX + 3):
            put(g, x, 33, "c")
        for y in range(36, 42):
            put(g, CX - 5, y, "c")
            put(g, CX + 5, y, "c")
        for x in range(CX - 3, CX + 4, 2):
            put(g, x, 41, "C")

    elif style == "hoodie":
        # Cozy puffed hood collar + pale drawstrings
        for x in range(CX - 5, CX + 6):
            put(g, x, 32, "C")
        for x in range(CX - 4, CX + 5):
            put(g, x, 33, "c")
        for x in range(CX - 2, CX + 3):
            put(g, x, 32, "c")
        put(g, CX - 2, 33, "w")
        put(g, CX + 2, 33, "w")
        put(g, CX - 2, 34, "w")
        put(g, CX + 2, 34, "w")
        put(g, CX - 2, 35, "w")
        put(g, CX + 2, 35, "w")
        put(g, CX - 2, 36, "k")
        put(g, CX + 2, 36, "k")
        # Front pocket curve
        for x in range(CX - 4, CX + 5):
            put(g, x, 39, "c")
        for x in range(CX - 3, CX + 4):
            put(g, x, 40, "C")

    elif style == "cardigan":
        # Open knit cardigan over cream inner shirt + tiny accent buttons
        for y in range(32, 42):
            put(g, CX - 1, y, "w")
            put(g, CX, y, "w")
            put(g, CX + 1, y, "w")
        put(g, CX, 35, "A")
        put(g, CX, 38, "A")
        for y in range(33, 42):
            put(g, CX - 2, y, "c")
            put(g, CX + 2, y, "c")

    elif style == "sailor":
        # Crisp sailor collar + accent ribbon bow!
        for x in range(CX - 6, CX + 7):
            if abs(x - CX) >= 2:
                put(g, x, 33, "w")
        for x in range(CX - 5, CX + 6):
            if abs(x - CX) >= 3:
                put(g, x, 34, "w")
        for x in range(CX - 4, CX + 5):
            put(g, x, 35, "w")
        for x in range(CX - 3, CX + 4):
            put(g, x, 36, "C")
        # Ribbon tie
        put(g, CX - 2, 34, "A")
        put(g, CX - 1, 34, "b")
        put(g, CX, 34, "a")
        put(g, CX + 1, 34, "b")
        put(g, CX + 2, 34, "A")
        put(g, CX - 1, 35, "A")
        put(g, CX, 35, "a")
        put(g, CX + 1, 35, "A")
        put(g, CX - 1, 36, "A")
        put(g, CX + 1, 36, "A")

    elif style == "scarf_knit":
        # Thick wrapped knit scarf using accent tokens (`a/A/b`) + hanging tail!
        for y in (32, 33, 34):
            for x in range(CX - 7, CX + 8):
                col = "A"
                if y == 32:
                    col = "b" if (x % 2 == 0) else "A"
                elif y == 34:
                    col = "a"
                put(g, x, y, col)
        # Hanging scarf end on viewer's right
        for y in range(35, 39):
            put(g, CX + 3, y, "A")
            put(g, CX + 4, y, "b" if y % 2 == 1 else "A")
            put(g, CX + 5, y, "a")
        for x in (CX + 3, CX + 4, CX + 5):
            put(g, x, 39, "a")

    elif style == "vest":
        # Preppy white shirt collar + sleeves + colored knit vest center!
        for y in range(32, 39):
            for x in range(CX - 8, CX - 5):
                if g[y][x] != ".":
                    put(g, x, y, "w")
            for x in range(CX + 6, CX + 9):
                if g[y][x] != ".":
                    put(g, x, y, "w")
        # V-neck shirt opening
        for x in range(CX - 2, CX + 3):
            put(g, x, 32, "w")
        for x in range(CX - 1, CX + 2):
            put(g, x, 33, "w")
        put(g, CX, 34, "w")
        put(g, CX, 33, "A")
        put(g, CX, 34, "a")
        for x in range(CX - 4, CX + 5):
            put(g, x, 40, "k")

    # Cute resting hands at bottom-left / bottom-right (symmetric!)
    for side in (-1, 1):
        hx0 = CX - 8 if side == -1 else CX + 5
        hx1 = CX - 5 if side == -1 else CX + 8
        for y in (39, 40, 41):
            for x in range(hx0, hx1 + 1):
                if (y == 39 and x in (hx0, hx1)):
                    continue
                put(g, x, y, "S")
        # Inner hand separation lines against torso
        inner = hx1 + 1 if side == -1 else hx0 - 1
        put(g, inner, 39, "O")
        put(g, inner, 40, "O")
        put(g, inner, 41, "O")
        # Wrist cuff top line
        for x in range(hx0, hx1 + 1):
            if y := 38:
                put(g, x, y, "c")
        # Tiny skin bottom highlight
        for x in range(hx0 + 1, hx1):
            put(g, x, 41, "s")

    # Inner elbow crease dots
    put(g, CX - 6, 36, "c")
    put(g, CX + 6, 36, "c")
    add_outline(g, "O")
    # Clean neck top so head chin overlaps seamlessly without thick double border
    for x in range(CX - 2, CX + 3):
        if g[31][x] == "O":
            g[31][x] = "s"
    return g


def make_back_hair(style):
    g = blank()
    if style == "none":
        return g

    if style == "bob":
        # Rounded cozy bob flaring gently behind cheeks and jaw
        fill_ellipse(g, CX, 22, 12.2, 10.6, "h")
        for y in range(13, 30):
            for x in range(W):
                if g[y][x] == "h" and abs(x - CX) <= 10 and y >= 24:
                    g[y][x] = "H"
        for y in range(15, 31):
            for x in range(W):
                if g[y][x] != "." and abs(x - CX) >= 9 and y >= 27:
                    g[y][x] = "H"
        # Cut flat curved bottom edge at y=31
        for y in range(32, H):
            for x in range(W):
                g[y][x] = "."
        add_outline(g, "O")

    elif style == "long":
        # Flowing back hair reaching down behind torso
        for y in range(14, 41):
            if y < 22:
                half = 12
            elif y < 32:
                half = 13
            elif y < 37:
                half = 13
            else:
                half = 12 - (y - 37)
            for x in range(CX - half, CX + half + 1):
                col = "h"
                if abs(x - CX) >= half - 1 or y >= 38:
                    col = "h"
                elif y in (20, 21, 22, 23, 24, 25):
                    col = "H"
                elif abs(x - CX) in (10, 11) and y < 35:
                    col = "H"
                put(g, x, y, col)
        # Hair strand notch at bottom
        for x in (CX - 10, CX - 4, CX, CX + 4, CX + 10):
            put(g, x, 40, ".")
        add_outline(g, "O")

    elif style == "twintails":
        # Cute symmetric side tails with accent hair ties (`A/b`)!
        for side in (-1, 1):
            tx = CX + side * 12
            # Small tie knot at temple height
            for dy in (-1, 0, 1):
                for dx in (-1, 0):
                    put(g, tx - side + dx, 18 + dy, "A" if dy != -1 else "b")
            # Bouncy flaring tail body
            tail_rows = {
                16: (1, 3), 17: (1, 4), 18: (1, 4), 19: (1, 5),
                20: (1, 5), 21: (1, 5), 22: (2, 6), 23: (2, 6),
                24: (2, 6), 25: (2, 6), 26: (3, 6), 27: (3, 6),
                28: (3, 6), 29: (4, 6), 30: (4, 6), 31: (4, 5),
                32: (4, 5),
            }
            for y, (d0, d1) in tail_rows.items():
                for d in range(d0, d1 + 1):
                    x = CX + side * (10 + d)
                    col = "H"
                    if d == d1 or y >= 30:
                        col = "h"
                    elif d == d0 + 1 and 18 <= y <= 23:
                        col = "l"
                    put(g, x, y, col)
        # Hair base fill behind jaw so tails connect solidly to head
        fill_ellipse(g, CX, 20, 10.6, 8.2, "h")
        add_outline(g, "O")

    elif style == "side_tail":
        # Back silhouette + cozy low side ponytail sweeping off viewer's right
        fill_ellipse(g, CX, 21, 10.8, 8.8, "h")
        # Accent scrunchie tie on right side
        for dy in (0, 1, 2):
            put(g, CX + 11, 21 + dy, "A" if dy != 0 else "b")
        tail_rows = {
            21: (12, 14), 22: (12, 15), 23: (12, 16),
            24: (13, 16), 25: (13, 16), 26: (13, 16),
            27: (13, 16), 28: (13, 16), 29: (14, 16),
            30: (14, 16), 31: (14, 15), 32: (15, 15),
        }
        for y, (d0, d1) in tail_rows.items():
            for d in range(d0, d1 + 1):
                col = "H" if (d < d1 and y < 29) else "h"
                if d == d0 + 1 and 23 <= y <= 26:
                    col = "l"
                put(g, CX + d, y, col)
        add_outline(g, "O")

    elif style == "twin_buns":
        # Rounded odango buns high on left/right + accent wraps!
        fill_ellipse(g, CX, 19, 10.6, 8.0, "h")
        for side in (-1, 1):
            bx = CX + side * 12
            by = 11
            fill_ellipse(g, bx, by, 3.6, 3.4, "H")
            put(g, bx - side, by - 1, "l")
            put(g, bx, by - 1, "l")
            put(g, bx + side * 2, by + 2, "h")
            # Accent ribbon wrap at base of bun
            put(g, bx - side * 2, by + 2, "A")
            put(g, bx - side, by + 3, "b")
            put(g, bx - side * 2, by + 3, "A")
        add_outline(g, "O")

    return g


def make_front_hair(style):
    """Unified rounded hair crown (y=7..17) + unique bangs (y<=18 over face!) + cheek-hugging side locks."""
    g = blank()
    # Canonical rounder dome covering top of head cleanly (tapered crown corners, no mushroom ledge)
    dome_spans = {
        6: 4,
        7: 7,
        8: 9,
        9: 10,
        10: 10,
        11: 11,
        12: 11,
        13: 11,
        14: 11,
        15: 11,
        16: 11,
        17: 10,
    }
    for y, half in dome_spans.items():
        for x in range(CX - half, CX + half + 1):
            col = "H"
            if y in (7, 8) or abs(x - CX) >= half - 1:
                col = "H"
            if y in (11, 12) and 3 <= abs(x - CX) <= 7:
                col = "l"
            if y >= 15 and abs(x - CX) >= half - 2:
                col = "h"
            put(g, x, y, col)

    # Clear subtle crown-bottom area so bangs carve crisp shapes over forehead skin (`y=15..18`)
    for y in range(15, 19):
        for x in range(CX - 7, CX + 8):
            g[y][x] = "."

    # Side cheek-framing locks (always clear of eye interior `x=12..16`, `20..24`!)
    def side_locks(lock_bottom=25, thick=2):
        for side in (-1, 1):
            for y in range(14, lock_bottom + 1):
                for dx in range(thick):
                    x = CX + side * (9 + dx)
                    col = "h" if (dx == thick - 1 or y >= lock_bottom - 1) else "H"
                    if y in (18, 19) and dx == 0:
                        col = "l"
                    put(g, x, y, col)
            # Small outer ear-cover puff
            for y in range(15, 22):
                put(g, CX + side * 11, y, "h")

    if style == "straight_bangs":
        for x in range(CX - 8, CX + 9):
            put(g, x, 15, "H")
            put(g, x, 16, "H")
            if x not in (CX - 4, CX + 4):
                put(g, x, 17, "h" if abs(x - CX) in (7, 8) else "H")
            if abs(x - CX) in (0, 2, 5, 6, 7):
                put(g, x, 18, "h")
        side_locks(26, thick=2)

    elif style == "center_part":
        # Airy M-shaped part revealing cute forehead triangle in the center
        for x in range(CX - 8, CX + 9):
            ax = abs(x - CX)
            if ax >= 1:
                put(g, x, 15, "H")
            if ax >= 2:
                put(g, x, 16, "H")
            if ax >= 3:
                put(g, x, 17, "H" if ax < 7 else "h")
            if ax >= 5:
                put(g, x, 18, "h")
        # Delicate center wisp
        put(g, CX, 15, "H")
        put(g, CX, 16, "h")
        side_locks(27, thick=2)

    elif style == "side_sweep":
        # Diagonal sweeping bangs across forehead (stays <= y=18!)
        for x in range(CX - 8, CX + 9):
            put(g, x, 15, "H")
            rel = x - (CX - 8)  # 0..16
            if rel <= 10 or rel >= 14:
                put(g, x, 16, "H")
            if rel <= 7 or rel >= 15:
                put(g, x, 17, "H" if rel < 6 else "h")
            if rel <= 4:
                put(g, x, 18, "h")
        put(g, CX + 7, 17, "h")
        put(g, CX + 8, 18, "h")
        side_locks(25, thick=2)

    elif style == "fluffy_short":
        # Choppy boyish/short bangs + flicked outer tips
        for x in range(CX - 8, CX + 9):
            put(g, x, 15, "H")
            if x not in (CX - 3, CX + 1, CX + 5):
                put(g, x, 16, "H")
            if abs(x - CX) in (7, 6, 4, 2, 0):
                put(g, x, 17, "h" if abs(x - CX) > 5 else "H")
            if abs(x - CX) in (7, 0):
                put(g, x, 18, "h")
        side_locks(23, thick=2)
        # Cute little side tuft flicks
        put(g, CX - 12, 20, "H")
        put(g, CX + 12, 20, "H")
        put(g, CX - 12, 21, "h")
        put(g, CX + 12, 21, "h")

    elif style == "hime_cut":
        # Straight bangs + sculpted princess cheek locks (softly tapered outer edge so no blocky helmet look)
        for x in range(CX - 8, CX + 9):
            put(g, x, 15, "H")
            put(g, x, 16, "H")
            put(g, x, 17, "H")
            if abs(x - CX) in (7, 8):
                put(g, x, 18, "h")
        for side in (-1, 1):
            for y in range(14, 29):
                if y <= 24:
                    put(g, CX + side * 9, y, "H")
                    put(g, CX + side * 10, y, "h" if y >= 22 else "H")
                    put(g, CX + side * 11, y, "h")
                elif y <= 27:
                    put(g, CX + side * 9, y, "H")
                    put(g, CX + side * 10, y, "h")
                else:
                    put(g, CX + side * 9, y, "h")
            # Crisp inner cheek highlight strand
            for y in (19, 20, 21):
                put(g, CX + side * 9, y, "l")
            # Soft shoulder-tip tail at y=28..29
            put(g, CX + side * 8, 28, "h")

    elif style == "curly_puff":
        # Fluffy rounded wavy cloud bangs
        for x in range(CX - 8, CX + 9):
            put(g, x, 15, "H")
            put(g, x, 16, "H")
            if (x - CX) % 4 != 0:
                put(g, x, 17, "H")
            if abs(x - CX) in (7, 3, 2):
                put(g, x, 18, "h")
        side_locks(26, thick=2)
        # Outer fluffy wave bumps
        for side in (-1, 1):
            for y in (13, 14, 17, 18, 22, 23):
                put(g, CX + side * 12, y, "H" if y < 20 else "h")

    # Crisp dark strand shading on crown dome
    put(g, CX - 6, 10, "h")
    put(g, CX + 6, 10, "h")
    put(g, CX - 2, 13, "h")
    put(g, CX + 3, 13, "h")

    add_outline(g, "O")
    return g


def make_blush(style):
    g = blank()
    if style == "none":
        return g
    if style == "soft_blush":
        # Cozy 2x1 blush marks sitting right under outer eye corners (inside face skin!)
        put(g, 11, 24, "p")
        put(g, 12, 24, "p")
        put(g, 24, 24, "p")
        put(g, 25, 24, "p")
    elif style == "freckles":
        for x, y in ((11, 24), (12, 25), (13, 24), (23, 24), (24, 25), (25, 24)):
            put(g, x, y, "f")
    elif style == "bandaid":
        # Cute mini plaster on right cheek (1px highlight center)
        for x in (23, 24, 25):
            put(g, x, 24, "e" if x == 24 else "f")
            put(g, x, 25, "f")
    return g


def make_eyewear(style):
    """Strict 5x5 transparent interior per lens: left x=12..16 y=20..24, right x=20..24 y=20..24."""
    g = blank()
    if style == "none":
        return g

    if style == "round_glasses":
        for lx0 in (11, 19):
            lx1 = lx0 + 6
            for x in range(lx0 + 1, lx1):
                put(g, x, 19, "r")
                put(g, x, 25, "r")
            for y in range(20, 25):
                put(g, lx0, y, "r")
                put(g, lx1, y, "r")
            # Tiny 1px diagonal glint inside upper-left corner (keeps eye clear!)
            put(g, lx0 + 1, 20, "g")
        # Bridge & temples
        put(g, CX, 21, "r")
        put(g, 10, 21, "r")
        put(g, 26, 21, "r")

    elif style == "half_rim":
        # Intellectual dark brow-bar glasses with crisp bottom wire
        for lx0 in (11, 19):
            lx1 = lx0 + 6
            for x in range(lx0, lx1 + 1):
                put(g, x, 19, "O")
            for y in range(20, 25):
                put(g, lx0, y, "r")
                put(g, lx1, y, "r")
            for x in range(lx0 + 1, lx1):
                put(g, x, 25, "a")
            put(g, lx0 + 1, 20, "g")
        put(g, CX, 20, "O")
        put(g, 10, 20, "O")
        put(g, 26, 20, "O")

    return g


def make_hair_accessory(style):
    g = blank()
    if style == "none":
        return g

    if style == "ahoge":
        # Bouncy signature curved hair cowlick atop crown (y=1..7, matches hair palette!)
        pts = [
            (CX, 7, "H"), (CX, 6, "H"), (CX - 1, 5, "H"),
            (CX - 1, 4, "H"), (CX, 3, "H"), (CX + 1, 2, "l"),
            (CX + 2, 2, "l"), (CX + 3, 2, "H"), (CX + 4, 3, "h"),
            (CX + 3, 3, "H"), (CX + 1, 3, "H"), (CX, 4, "l"),
        ]
        for x, y, c in pts:
            put(g, x, y, c)
        add_outline(g, "O")

    elif style == "hairpin":
        # Two cute angled accent barrettes on viewer's left bangs
        put(g, 12, 13, "b"); put(g, 13, 13, "A"); put(g, 14, 14, "A"); put(g, 15, 14, "a")
        put(g, 11, 15, "b"); put(g, 12, 15, "A"); put(g, 13, 16, "a")
        add_outline(g, "O")

    elif style == "ribbon":
        # Cute bow clip perched inside upper-right hair dome (clears headphone slider arms!)
        bx, by = 24, 13
        put(g, bx - 2, by - 1, "b"); put(g, bx - 1, by, "A")
        put(g, bx - 2, by, "A");     put(g, bx - 2, by + 1, "a")
        put(g, bx, by, "b");         put(g, bx, by + 1, "a")
        put(g, bx + 1, by, "A");     put(g, bx + 2, by - 1, "b")
        put(g, bx + 2, by, "A");     put(g, bx + 2, by + 1, "a")
        put(g, bx - 1, by + 2, "a"); put(g, bx + 1, by + 2, "a")
        add_outline(g, "O")

    elif style == "cat_ears":
        # Fluffy rounded cat ears matching hair color + soft blush pink inner ear!
        for side in (-1, 1):
            ex = CX + side * 7
            # Outer triangle ear
            ear_pts = [
                (ex, 4, "l"),
                (ex - side, 5, "H"), (ex, 5, "H"), (ex + side, 5, "H"),
                (ex - side * 2, 6, "H"), (ex - side, 6, "p"), (ex, 6, "p"), (ex + side, 6, "H"),
                (ex - side * 2, 7, "H"), (ex - side, 7, "p"), (ex, 7, "p"), (ex + side, 7, "H"), (ex + side * 2, 7, "h"),
                (ex - side * 2, 8, "h"), (ex - side, 8, "H"), (ex, 8, "H"), (ex + side, 8, "H"), (ex + side * 2, 8, "h"),
            ]
            for x, y, c in ear_pts:
                put(g, x, y, c)
        add_outline(g, "O")

    return g


def make_headgear(style):
    g = blank()
    if style == "none":
        return g

    if style == "beanie":
        # Cozy ribbed knit beanie perched smoothly over upper hair dome (y=2..14)
        hat_spans = {
            2: 3, 3: 6, 4: 8, 5: 9, 6: 10, 7: 11, 8: 11, 9: 11,
            10: 12, 11: 12, 12: 12, 13: 12,
        }
        for y, half in hat_spans.items():
            for x in range(CX - half, CX + half + 1):
                if y >= 10:
                    # Folded ribbed cuff
                    if y == 10:
                        col = "b" if (x % 2 == 0) else "A"
                    elif y == 13:
                        col = "a"
                    else:
                        col = "a" if (x % 2 == 1) else "A"
                else:
                    col = "A"
                    if y in (3, 4) and -4 <= x - CX <= 4:
                        col = "b"
                    elif abs(x - CX) >= half - 1:
                        col = "a"
                    elif (x - CX) % 3 == 0:
                        col = "a"
                put(g, x, y, col)
        add_outline(g, "O")

    elif style == "beret":
        # Snug tilted artist beret sitting naturally onto hair crown (zero floating gap!)
        fill_ellipse(g, CX + 1, 9.0, 12.2, 4.4, "A")
        for y in range(4, 14):
            for x in range(W):
                if g[y][x] == "A":
                    if y <= 7 and x >= CX - 4 and x <= CX + 6:
                        g[y][x] = "b"
                    elif y >= 11:
                        g[y][x] = "a"
        # Tiny stem knob perched on top
        put(g, CX + 2, 3, "a")
        put(g, CX + 2, 4, "a")
        put(g, CX + 1, 4, "A")
        # Snug curved headband rim hugging y=12..13
        for x in range(CX - 9, CX + 10):
            put(g, x, 12, "a")
        add_outline(g, "O")

    elif style in ("studio_phones", "cat_phones"):
        # Over-ear arched headband spanning crown + thick cushioned ear cups over ears!
        for x in range(CX - 10, CX + 11):
            ax = abs(x - CX)
            if ax <= 5:
                y = 5
            elif ax <= 8:
                y = 6
            elif ax <= 10:
                y = 8
            else:
                y = 10
            put(g, x, y, "b" if ax <= 4 else "A")
            put(g, x, y + 1, "a")
        # Side slider arms
        for side in (-1, 1):
            for y in range(9, 18):
                put(g, CX + side * 11, y, "A" if y < 14 else "a")
                if y >= 13:
                    put(g, CX + side * 12, y, "a")
            # Plush oval ear cups covering y=18..25
            for y in range(18, 26):
                outer_d = 12 if y in (19, 20, 21, 22, 23, 24) else 11
                inner_d = 10
                for d in range(inner_d, outer_d + 1):
                    x = CX + side * d
                    col = "A"
                    if y in (18, 25):
                        col = "a"
                    elif d == outer_d and y in (20, 21, 22, 23):
                        col = "b"
                    elif d == inner_d:
                        col = "a"
                    put(g, x, y, col)
            if style == "cat_phones":
                # Sleek triangular cat-ear attachments on top of headband!
                ex = CX + side * 6
                put(g, ex, 2, "b")
                put(g, ex - side, 3, "A"); put(g, ex, 3, "p"); put(g, ex + side, 3, "A")
                put(g, ex - side * 2, 4, "A"); put(g, ex - side, 4, "p"); put(g, ex, 4, "p"); put(g, ex + side, 4, "A")
                put(g, ex - side * 2, 5, "a"); put(g, ex - side, 5, "A"); put(g, ex, 5, "A"); put(g, ex + side, 5, "a")
        add_outline(g, "O")

    return g


def build_bundle():
    parts = {
        "backHair": [
            part("none",      "短发无后发", "backHair", 10, make_back_hair("none"), weight=2),
            part("bob",       "齐肩波波",   "backHair", 10, make_back_hair("bob"), weight=2),
            part("long",      "及腰长发",   "backHair", 10, make_back_hair("long"), weight=2),
            part("twintails", "双马尾",     "backHair", 10, make_back_hair("twintails"), weight=2),
            part("side_tail", "侧低马尾",   "backHair", 10, make_back_hair("side_tail"), weight=2),
            part("twin_buns", "双丸子头",   "backHair", 10, make_back_hair("twin_buns"), weight=2),
        ],
        "body": [
            part("round", "圆脸基础", "body", 20, make_body_base(), weight=1),
        ],
        "outfit": [
            part("crew_sweater", "圆领毛衣", "outfit", 30, make_outfit_base("crew_sweater"), weight=2),
            part("hoodie",       "连帽卫衣", "outfit", 30, make_outfit_base("hoodie"), weight=2),
            part("cardigan",     "针织开衫", "outfit", 30, make_outfit_base("cardigan"), weight=2),
            part("sailor",       "水手领结", "outfit", 30, make_outfit_base("sailor"), weight=2),
            part("scarf_knit",   "围巾毛衣", "outfit", 30, make_outfit_base("scarf_knit"), weight=2),
            part("vest",         "学院背心", "outfit", 30, make_outfit_base("vest"), weight=2),
        ],
        "blush": [
            part("none",       "无",     "blush", 40, make_blush("none"), weight=2),
            part("soft_blush", "淡粉腮红", "blush", 40, make_blush("soft_blush"), weight=2),
            part("freckles",   "小雀斑",  "blush", 40, make_blush("freckles"), weight=1),
            part("bandaid",    "脸颊创可贴", "blush", 40, make_blush("bandaid"), weight=1),
        ],
        "frontHair": [
            part("straight_bangs", "齐刘海",   "frontHair", 60, make_front_hair("straight_bangs"), weight=2),
            part("center_part",    "中分刘海", "frontHair", 60, make_front_hair("center_part"), weight=2),
            part("side_sweep",     "斜刘海",   "frontHair", 60, make_front_hair("side_sweep"), weight=2),
            part("fluffy_short",   "蓬松短碎", "frontHair", 60, make_front_hair("fluffy_short"), weight=2),
            part("hime_cut",       "公主切",   "frontHair", 60, make_front_hair("hime_cut"), weight=2),
            part("curly_puff",     "微卷蓬松", "frontHair", 60, make_front_hair("curly_puff"), weight=2),
        ],
        "eyewear": [
            part("none",          "无眼镜",   "eyewear", 70, make_eyewear("none"), weight=4),
            part("round_glasses", "圆框眼镜", "eyewear", 70, make_eyewear("round_glasses"), tags=["glasses"], forces_eye="dot", weight=2),
            part("half_rim",      "半框眼镜", "eyewear", 70, make_eyewear("half_rim"), tags=["glasses"], forces_eye="dot", weight=2),
        ],
        "hairAccessory": [
            part("none",     "无",     "hairAccessory", 80, make_hair_accessory("none"), weight=3),
            part("ahoge",    "呆毛",   "hairAccessory", 80, make_hair_accessory("ahoge"), tags=["crownHairAcc"], weight=2),
            part("hairpin",  "一字发卡", "hairAccessory", 80, make_hair_accessory("hairpin"), tags=["frontHairAcc"], weight=2),
            part("ribbon",   "侧蝴蝶结", "hairAccessory", 80, make_hair_accessory("ribbon"), tags=["frontHairAcc"], weight=2),
            part("cat_ears", "猫耳发饰", "hairAccessory", 80, make_hair_accessory("cat_ears"), tags=["crownHairAcc"], weight=2),
        ],
        "headgear": [
            part("none",          "无",       "headgear", 90, make_headgear("none"), weight=3),
            part("beanie",        "针织冷帽", "headgear", 90, make_headgear("beanie"), tags=["fullHat"], conflicts=["crownHairAcc", "frontHairAcc"], weight=2),
            part("beret",         "贝雷帽",   "headgear", 90, make_headgear("beret"), tags=["fullHat"], conflicts=["crownHairAcc", "frontHairAcc"], weight=2),
            part("studio_phones", "监听耳机", "headgear", 90, make_headgear("studio_phones"), tags=["headphones"], conflicts=["crownHairAcc"], weight=2),
            part("cat_phones",    "猫耳耳机", "headgear", 90, make_headgear("cat_phones"), tags=["headphones", "crownHeadgear"], conflicts=["crownHairAcc"], weight=2),
        ],
    }

    # Automated hard gates on glasses clearance & valid tokens
    allowed_tokens = set(FIXED_TOKENS.keys()) | {"h", "H", "l", "s", "S", "c", "C", "k", "a", "A", "b", "."}
    for slot_name, items in parts.items():
        for it in items:
            if not it["rows"]:
                continue
            row_len = len(it["rows"][0])
            for r in it["rows"]:
                assert len(r) == row_len, f"{slot_name}/{it['id']} non-rectangular row"
                bad = set(r) - allowed_tokens
                assert not bad, f"{slot_name}/{it['id']} invalid tokens: {bad}"
            if slot_name == "eyewear" and it["id"] != "none":
                # Verify strict 5x5 transparent lens interiors for BOTH lenses
                for (x0, x1) in ((12, 16), (20, 24)):
                    for y in range(20, 25):
                        for x in range(x0, x1 + 1):
                            rx, ry = x - it["x"], y - it["y"]
                            ch = it["rows"][ry][rx] if (0 <= ry < len(it["rows"]) and 0 <= rx < row_len) else "."
                            assert ch in (".", "g"), f"{it['id']} blocks lens interior at ({x},{y})={ch}"
                # Verify dot eyes in working/waiting/idle stay clear of frame & glint
                for ex, ey in ((14, 20), (14, 21), (14, 22), (14, 23), (22, 20), (22, 21), (22, 22), (22, 23),
                               (13, 22), (15, 22), (21, 22), (23, 22)):
                    rx, ry = ex - it["x"], ey - it["y"]
                    ch = it["rows"][ry][rx] if (0 <= ry < len(it["rows"]) and 0 <= rx < row_len) else "."
                    assert ch == ".", f"{it['id']} collides with eye at ({ex},{ey})={ch}"

    return {
        "schemaVersion": 1,
        "packName": "watchwatch-modular-chibi",
        "license": "Original (WatchWatch)",
        "canvas": {
            "w": W,
            "h": H,
            "eyeCenterX": CX,
            "eyeCenterY": EYE_Y,
            "chinY": CHIN_Y,
            "crownY": CROWN_Y,
            "eyeLeftX": EYE_LX,
            "eyeRightX": EYE_RX,
        },
        "fixedTokens": FIXED_TOKENS,
        "palettes": PALETTES,
        "eyeStyles": ["dot", "round", "sleepy", "smile", "determined"],
        "parts": parts,
    }


def hex_rgba(h):
    h = h.lstrip("#")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16), 255)


def render_recipe(bundle, recipe, eye_state="working"):
    tok = {k: hex_rgba(v) for k, v in bundle["fixedTokens"].items()}
    hp = next(p for p in bundle["palettes"]["hair"] if p["id"] == recipe["hairPaletteId"])
    op = next(p for p in bundle["palettes"]["outfit"] if p["id"] == recipe["outfitPaletteId"])
    ap = next(p for p in bundle["palettes"]["accent"] if p["id"] == recipe["accentPaletteId"])
    sp = next(p for p in bundle["palettes"]["skin"] if p["id"] == recipe["skinPaletteId"])
    tok.update({
        "h": hex_rgba(hp["dark"]), "H": hex_rgba(hp["mid"]), "l": hex_rgba(hp["hi"]),
        "c": hex_rgba(op["dark"]), "C": hex_rgba(op["mid"]), "k": hex_rgba(op["hi"]),
        "a": hex_rgba(ap["dark"]), "A": hex_rgba(ap["mid"]), "b": hex_rgba(ap["hi"]),
        "s": hex_rgba(sp["shadow"]), "S": hex_rgba(sp["base"]),
    })

    img = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    px = img.load()

    def blit_part(slot, pid):
        item = next(x for x in bundle["parts"][slot] if x["id"] == pid)
        for dy, row in enumerate(item["rows"]):
            for dx, ch in enumerate(row):
                if ch != ".":
                    px[item["x"] + dx, item["y"] + dy] = tok[ch]

    blit_part("backHair", recipe["backHairId"])
    blit_part("body", "round")
    blit_part("outfit", recipe["outfitId"])
    blit_part("blush", recipe["blushId"])

    # Eyes (y=20..24 strictly clear of glasses)
    ey = EYE_Y + (-1 if eye_state == "waiting" else 0)
    eye_col = tok["d"]
    hi_col = tok["e"]
    style = recipe["eyeStyle"]
    if eye_state == "idle":
        for lx in (EYE_LX - 1, EYE_LX, EYE_LX + 1, EYE_RX - 1, EYE_RX, EYE_RX + 1):
            px[lx, EYE_Y] = eye_col
    elif style == "dot":
        for dy in (-1, 0, 1):
            px[EYE_LX, ey + dy] = eye_col
            px[EYE_RX, ey + dy] = eye_col
    elif style == "round":
        for bx in (EYE_LX, EYE_RX - 1):
            for dy in (-1, 0, 1):
                px[bx, ey + dy] = eye_col
                px[bx + 1, ey + dy] = eye_col
            px[bx, ey - 1] = hi_col
    elif style == "sleepy":
        for bx in (EYE_LX, EYE_RX):
            px[bx - 1, ey] = eye_col; px[bx, ey] = eye_col; px[bx + 1, ey] = eye_col
            px[bx, ey + 1] = eye_col
    elif style == "smile":
        for bx in (EYE_LX, EYE_RX):
            px[bx - 1, ey + 1] = eye_col; px[bx, ey] = eye_col; px[bx + 1, ey + 1] = eye_col
    elif style == "determined":
        # Crisp focused 2x3 eyes with solid upper inward-angled brow bar (zero zig-zag gaps!)
        for bx in (EYE_LX, EYE_RX - 1):
            px[bx, ey] = eye_col; px[bx + 1, ey] = eye_col
            px[bx, ey + 1] = eye_col; px[bx + 1, ey + 1] = eye_col
        # Clean compact inner eye brow strokes directly above eyes
        px[EYE_LX - 1, ey - 1] = eye_col; px[EYE_LX, ey - 1] = eye_col; px[EYE_LX + 1, ey - 1] = eye_col
        px[EYE_RX - 1, ey - 1] = eye_col; px[EYE_RX, ey - 1] = eye_col; px[EYE_RX + 1, ey - 1] = eye_col
        px[EYE_LX, ey] = hi_col
        px[EYE_RX, ey] = hi_col

    blit_part("frontHair", recipe["frontHairId"])
    blit_part("eyewear", recipe["eyewearId"])
    blit_part("hairAccessory", recipe["hairAccessoryId"])
    blit_part("headgear", recipe["headgearId"])
    return img


def export_preview(bundle, out_path):
    scale = 4
    cols, rows_n = 6, 3
    pad = 10
    cell_w, cell_h = W * scale + pad * 2, H * scale + pad * 2 + 16
    sheet = Image.new("RGBA", (cols * cell_w, rows_n * cell_h), (20, 18, 30, 255))
    draw = ImageDraw.Draw(sheet)

    combos = [
        ("twintails", "sailor",       "soft_blush", "dot",        "straight_bangs", "round_glasses", "none",     "none",          "sakura",   "slate",    "sakura",   "peach", "working"),
        ("bob",       "hoodie",       "none",       "round",      "center_part",    "none",          "none",     "studio_phones", "chestnut", "mint",     "charcoal", "cream", "working"),
        ("long",      "scarf_knit",   "freckles",   "sleepy",     "hime_cut",       "none",          "none",     "beanie",        "charcoal", "oat",      "amber",    "wheat", "idle"),
        ("twin_buns", "cardigan",     "bandaid",    "smile",      "curly_puff",     "none",          "hairpin",  "none",          "milktea",  "apricot",  "mint",     "peach", "working"),
        ("side_tail", "vest",         "soft_blush", "dot",        "side_sweep",     "half_rim",      "none",     "beret",         "plum",     "sage",     "cream",    "cream", "waiting"),
        ("none",      "crew_sweater", "none",       "determined", "fluffy_short",   "none",          "none",     "cat_phones",    "silver",   "burgundy", "denim",    "honey", "working"),
        ("twintails", "scarf_knit",   "soft_blush", "dot",        "hime_cut",       "round_glasses", "none",     "beret",         "olive",    "mustard",  "cream",    "peach", "working"),
        ("long",      "vest",         "none",       "round",      "straight_bangs", "none",          "cat_ears", "none",          "slate",    "lilac",    "sakura",   "cream", "working"),
        ("bob",       "sailor",       "soft_blush", "smile",      "side_sweep",     "none",          "ribbon",   "none",          "milktea",  "oat",      "denim",    "peach", "working"),
        ("none",      "hoodie",       "bandaid",    "dot",        "fluffy_short",   "half_rim",      "ahoge",    "none",          "charcoal", "apricot",  "mint",     "wheat", "waiting"),
        ("side_tail", "cardigan",     "freckles",   "round",      "center_part",    "none",          "none",     "beanie",        "chestnut", "slate",    "sakura",   "peach", "working"),
        ("twin_buns", "crew_sweater", "none",       "dot",        "curly_puff",     "round_glasses", "ribbon",   "studio_phones", "plum",     "mint",     "amber",    "cream", "working"),
        ("long",      "hoodie",       "soft_blush", "determined", "side_sweep",     "none",          "none",     "cat_phones",    "sakura",   "slate",    "cream",    "peach", "working"),
        ("bob",       "scarf_knit",   "none",       "sleepy",     "straight_bangs", "none",          "hairpin",  "none",          "silver",   "burgundy", "amber",    "honey", "idle"),
        ("twintails", "vest",         "soft_blush", "round",      "fluffy_short",   "none",          "cat_ears", "none",          "chestnut", "oat",      "mint",     "cream", "working"),
        ("none",      "sailor",       "freckles",   "dot",        "hime_cut",       "round_glasses", "hairpin",  "none",          "slate",    "apricot",  "sakura",   "wheat", "working"),
        ("side_tail", "crew_sweater", "none",       "smile",      "curly_puff",     "none",          "none",     "beanie",        "olive",    "lilac",    "amber",    "peach", "working"),
        ("twin_buns", "hoodie",       "soft_blush", "determined", "center_part",    "none",          "none",     "studio_phones", "milktea",  "sage",     "denim",    "cream", "working"),
    ]
    for idx, c in enumerate(combos):
        recipe = {
            "backHairId": c[0], "outfitId": c[1], "blushId": c[2], "eyeStyle": c[3],
            "frontHairId": c[4], "eyewearId": c[5], "hairAccessoryId": c[6], "headgearId": c[7],
            "hairPaletteId": c[8], "outfitPaletteId": c[9], "accentPaletteId": c[10], "skinPaletteId": c[11],
        }
        sprite = render_recipe(bundle, recipe, eye_state=c[12]).resize((W * scale, H * scale), Image.Resampling.NEAREST)
        cx_i, ry_i = idx % cols, idx // cols
        px0, py0 = cx_i * cell_w + pad, ry_i * cell_h + pad
        # Subtle card backdrop matching Watch dark office desk contrast
        draw.rectangle([px0 - 4, py0 - 4, px0 + W * scale + 3, py0 + H * scale + 3], fill=(38, 34, 52, 255), outline=(64, 58, 86, 255))
        sheet.alpha_composite(sprite, (px0, py0))
        draw.text((px0, py0 + H * scale + 2), f"{c[0][:4]}/{c[4][:4]}/{c[7][:4]}", fill=(200, 198, 220, 255))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out_path)
    print(f"PREVIEW SAVED: {out_path}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="Assets/ChibiSprites/modular_parts.json")
    parser.add_argument("--preview", default="")
    args = parser.parse_args()

    bundle = build_bundle()
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(bundle, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    counts = {k: len(v) for k, v in bundle["parts"].items()}
    print(f"BUILT {out} ({out.stat().st_size} bytes): {counts}")

    if args.preview:
        export_preview(bundle, pathlib.Path(args.preview))


if __name__ == "__main__":
    main()
