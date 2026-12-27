#!/usr/bin/env python3
"""Compose crisp 1024x1024 RGB pixel-office App Icons (no alpha) for iOS & watchOS from repo sprites."""
from __future__ import annotations

import json
import pathlib
from PIL import Image

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def hex_to_rgba(h: str) -> tuple[int, int, int, int]:
    if h == "transparent":
        return (0, 0, 0, 0)
    h = h.lstrip("#")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16), 255)


def blit_sprite(canvas: Image.Image, rows: list[str], palette: dict[str, str], dx: int, dy: int, scale: int = 1) -> None:
    px = canvas.load()
    w, h = canvas.size
    rgba_pal = {k: hex_to_rgba(v) for k, v in palette.items()}
    for y, row in enumerate(rows):
        for x, ch in enumerate(row):
            col = rgba_pal.get(ch)
            if not col or col[3] == 0:
                continue
            for sy in range(scale):
                for sx in range(scale):
                    tx = dx + x * scale + sx
                    ty = dy + y * scale + sy
                    if 0 <= tx < w and 0 <= ty < h:
                        px[tx, ty] = col


def make_sprite_image(rows: list[str], palette: dict[str, str]) -> Image.Image:
    h = len(rows)
    w = max((len(r) for r in rows), default=1)
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    blit_sprite(img, rows, palette, 0, 0)
    return img


def compose_icon_canvas() -> Image.Image:
    # 64x64 logical pixels -> exact 16x nearest-neighbor scale = 1024x1024 (zero blur, zero alpha!).
    W, H = 64, 64
    canvas = Image.new("RGBA", (W, H), (0x12, 0x13, 0x26, 255))
    px = canvas.load()

    # Twilight sky gradient (rows 0..23) + subtle dark tiled office floor (rows 24..63)
    for y in range(H):
        if y < 23:
            t = y / 22.0
            r = int(0x10 + t * (0x24 - 0x10))
            g = int(0x12 + t * (0x22 - 0x12))
            b = int(0x28 + t * (0x46 - 0x28))
            for x in range(W):
                px[x, y] = (r, g, b, 255)
        elif y == 23:
            for x in range(W):
                px[x, y] = (0x36, 0x3b, 0x5c, 255)
        else:
            for x in range(W):
                grid = (x % 8 == 0) or ((y - 24) % 8 == 0)
                if grid:
                    px[x, y] = (0x18, 0x1b, 0x31, 255)
                else:
                    px[x, y] = (0x1f, 0x23, 0x3d, 255)

    # Pixel city skyline silhouettes behind window line
    buildings = [
        (0, 10, 8, (0x18, 0x1a, 0x34, 255)),
        (7, 6, 10, (0x14, 0x16, 0x2e, 255)),
        (16, 12, 8, (0x1a, 0x1d, 0x38, 255)),
        (23, 8, 9, (0x15, 0x18, 0x30, 255)),
        (33, 11, 10, (0x19, 0x1c, 0x36, 255)),
        (42, 7, 11, (0x14, 0x17, 0x2e, 255)),
        (52, 9, 12, (0x18, 0x1b, 0x34, 255)),
    ]
    for bx, by, bw, bc in buildings:
        for y in range(by, 23):
            for x in range(bx, min(W, bx + bw)):
                px[x, y] = bc

    # Warm & cool city window lights + tiny stars
    lit_windows = [
        (3, 13, (0xfc, 0xd3, 0x4d)), (5, 16, (0x7e, 0xd4, 0xe2)),
        (10, 9, (0xfa, 0xcc, 0x15)), (13, 12, (0x93, 0xc5, 0xfd)),
        (10, 17, (0xf9, 0xa8, 0xd4)), (19, 15, (0xfd, 0xe6, 0x8a)),
        (26, 11, (0x7e, 0xd4, 0xe2)), (29, 15, (0xfc, 0xd3, 0x4d)),
        (36, 14, (0xa7, 0x8b, 0xfa)), (39, 18, (0xfd, 0xba, 0x74)),
        (45, 10, (0xfc, 0xd3, 0x4d)), (49, 13, (0x7e, 0xd4, 0xe2)),
        (46, 17, (0x6e, 0xe7, 0xb7)), (55, 12, (0xfd, 0xe6, 0x8a)),
        (59, 16, (0x93, 0xc5, 0xfd)),
        # Stars
        (4, 3, (0xc7, 0xd2, 0xfe)), (21, 4, (0xfe, 0xf3, 0xc7)),
        (34, 2, (0xc7, 0xd2, 0xfe)), (51, 3, (0xe0, 0xe7, 0xff)),
        (60, 5, (0xfd, 0xe6, 0x8a)),
    ]
    for wx, wy, (rr, gg, bb) in lit_windows:
        px[wx, wy] = (rr, gg, bb, 255)

    # Soft warm monitor/halo glow behind hero character so it reads cleanly even inside round watch crop
    cx, cy = 32, 31
    for y in range(10, 56):
        for x in range(8, 56):
            dist2 = (x - cx) ** 2 + (y - cy) ** 2
            if dist2 < 22 ** 2:
                strength = (1.0 - (dist2 ** 0.5) / 22.0) ** 1.8 * 0.28
                br, bg, bb, _ = px[x, y]
                nr = min(255, int(br + (0x63 - br) * strength + 42 * strength))
                ng = min(255, int(bg + (0xe6 - bg) * strength + 18 * strength))
                nb = min(255, int(bb + (0xd2 - bb) * strength + 10 * strength))
                px[x, y] = (nr, ng, nb, 255)

    sprites_data = json.loads((REPO_ROOT / "Assets" / "PixtuoidSprites" / "sprites.json").read_text("utf-8"))
    sp_pal = sprites_data["palette"]
    sp_map = sprites_data["sprites"]

    # Desk back (monitor sits behind front lip) — frames[0] is a dict {"w","h","rows"}
    desk_rows = sp_map["desk@4x"]["frames"][0]["rows"]
    desk_front_rows = sp_map["desk_front@4x"]["frames"][0]["rows"]
    desk_img = make_sprite_image(desk_rows, sp_pal)
    desk_front_img = make_sprite_image(desk_front_rows, sp_pal)

    # Iconic chibi (deepseek blue maid silhouette pops beautifully against deep indigo!)
    dlc_data = json.loads((REPO_ROOT / "Assets" / "ChibiDLC" / "ai_girls_showcase.json").read_text("utf-8"))
    chibi = next(c for c in dlc_data["characters"] if c["id"] == "deepseek")
    chibi_img = make_sprite_image(list(chibi["rows"]), dict(chibi["palette"]))
    cpx = chibi_img.load()
    for ex, ey in chibi.get("workingEyes", []):
        if 0 <= ex < chibi_img.width and 0 <= ey < chibi_img.height:
            cpx[ex, ey] = (0x1a, 0x1a, 0x2e, 255)

    # Place chibi high enough so eyes sit cleanly above the monitor lip;
    # desk fits comfortably inside watchOS circular safe area.
    desk_x, desk_y = 4, 34
    chibi_x = 32 - chibi_img.width // 2
    chibi_y = 2

    canvas.alpha_composite(desk_img, (desk_x, desk_y))
    canvas.alpha_composite(chibi_img, (chibi_x, chibi_y))
    canvas.alpha_composite(desk_front_img, (desk_x, desk_y))

    # Bright emerald live status bar painted directly ON the monitor back panel
    for x in range(23, 41):
        px[x, desk_y + 4] = (0x34, 0xd3, 0x99, 255)
        px[x, desk_y + 5] = (0x10, 0xb9, 0x81, 255)

    # Crisp yellow alert bubble at top-right of character (safely inside circular watchOS mask)
    bubble_rows = [
        ".YYYYY.",
        "YYYKYYY",
        "YYYKYYY",
        "YYYKYYY",
        "YYYYYYY",
        "YYYKYYY",
        ".YYYYY.",
        "..YY...",
        "..Y....",
    ]
    bpal = {".": "transparent", "Y": "#ffd646", "K": "#1a1a2e"}
    blit_sprite(canvas, bubble_rows, bpal, 45, 11)

    # Tiny cozy ginger cat perched cleanly inside bottom-right safe area
    cat_rows = sp_map["cat_sit_0@4x"]["frames"][0]["rows"]
    cat_img = make_sprite_image(cat_rows, sp_pal)
    cat_crop = cat_img.crop(cat_img.getbbox()) if cat_img.getbbox() else cat_img
    canvas.alpha_composite(cat_crop, (58 - cat_crop.width, 61 - cat_crop.height))

    # Flatten onto solid RGB 1024x1024 PNG (strictly NO alpha channel for App Store Connect!)
    big = canvas.resize((1024, 1024), Image.Resampling.NEAREST)
    rgb = Image.new("RGB", (1024, 1024), (0x12, 0x13, 0x26))
    rgb.paste(big, mask=big.split()[3])
    return rgb


def write_iconset(target_dir: pathlib.Path, img: Image.Image, platform: str) -> None:
    iconset = target_dir / "Assets.xcassets" / "AppIcon.appiconset"
    iconset.mkdir(parents=True, exist_ok=True)
    img.save(iconset / "AppIcon-1024.png", format="PNG", optimize=True)
    (target_dir / "Assets.xcassets" / "Contents.json").write_text(
        json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n",
        encoding="utf-8",
    )
    contents = {
        "images": [
            {
                "filename": "AppIcon-1024.png",
                "idiom": "universal",
                "platform": platform,
                "size": "1024x1024",
            }
        ],
        "info": {"author": "xcode", "version": 1},
    }
    (iconset / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    icon = compose_icon_canvas()
    assert icon.mode == "RGB" and icon.size == (1024, 1024)
    write_iconset(REPO_ROOT / "WatchWatchApp" / "iOS", icon, "ios")
    write_iconset(REPO_ROOT / "WatchWatchApp" / "Watch", icon, "watchos")
    print("ICONS_BUILT=OK mode=RGB size=1024x1024 (ios + watchos)")


if __name__ == "__main__":
    main()
