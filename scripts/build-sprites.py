#!/usr/bin/env python3
"""
Extract selected MIT-licensed Pixtuoid @4x .sprite assets and pack.toml
palette/ramps into a compact self-contained JSON bundle for watchOS CoreGraphics.

Usage:
  python3 scripts/build-sprites.py <path-to-pixtuoid-sprites-default> [output-dir]
"""
import json
import pathlib
import re
import shutil
import sys

REQUIRED_SPRITES = [
    "desk@4x",
    "desk_front@4x",
    "desk_chair@4x",
    "desk_cup@4x",
    "typing_0@4x",
    "typing_1@4x",
    "seated@4x",
    "seated_sleeping@4x",
    "seated_sleeping_alt@4x",
    "cat_sit_0@4x",
    "cat_sit_1@4x",
    "cat_sleep_0@4x",
    "cat_sleep_1@4x",
    "plant@4x",
    "plant_tall@4x",
    "plant_flower@4x",
    "bookshelf@4x",
    "water_cooler@4x",
    "wall_clock@4x",
    "filing_cabinet@4x",
    "token_sheet@4x",
    "token_tower@4x",
    "exit_sign@4x",
]

HAIRSTYLES = [
    "bun",
    "crop",
    "curls",
    "long",
    "messy",
    "mop",
    "ponytail",
    "shaggy",
    "side_part",
]


def parse_pack_toml(text: str):
    palette = {}
    ramps = {}
    section = None
    for raw in text.splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped.startswith("[") and "]" in stripped:
            section = stripped[1:stripped.index("]")].strip()
            continue
        if section == "palette":
            m = re.match(r'^"(.+?)"\s*=\s*"([^"]+)"', stripped)
            if m:
                palette[m.group(1)] = m.group(2)
        elif section == "ramps":
            m = re.match(
                r'^"(.+?)"\s*=\s*\{\s*of\s*=\s*"(.+?)"\s*,\s*level\s*=\s*(-?\d+)\s*\}',
                stripped,
            )
            if m:
                ramps[m.group(1)] = {"of": m.group(2), "level": int(m.group(3))}
    return palette, ramps


def parse_sprite(path: pathlib.Path):
    frames = []
    current_rows = None
    current_marks = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("@frame"):
            if current_rows is not None:
                frames.append({"rows": current_rows, "marks": current_marks})
            current_rows = []
            current_marks = {}
            continue
        if line.startswith("@mark"):
            parts = line.split()
            if len(parts) == 4:
                current_marks[parts[1]] = [int(parts[2]), int(parts[3])]
            continue
        if current_rows is None:
            raise ValueError(f"Data before @frame in {path}")
        tokens = line.split()
        current_rows.append("".join(tokens))
    if current_rows is not None:
        frames.append({"rows": current_rows, "marks": current_marks})
    if not frames:
        raise ValueError(f"No frames in {path}")

    out_frames = []
    for f in frames:
        fh = len(f["rows"])
        fw = len(f["rows"][0]) if fh else 0
        if any(len(r) != fw for r in f["rows"]):
            raise ValueError(f"Inconsistent row width in {path}")
        out_frames.append({"w": fw, "h": fh, "rows": f["rows"], "marks": f["marks"]})
    return {"w": out_frames[0]["w"], "h": out_frames[0]["h"], "frames": out_frames}


def main():
    if len(sys.argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        sys.exit(2)

    src_dir = pathlib.Path(sys.argv[1]).resolve()
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    out_dir = pathlib.Path(sys.argv[2]).resolve() if len(sys.argv) >= 3 else repo_root / "Assets" / "PixtuoidSprites"
    out_dir.mkdir(parents=True, exist_ok=True)

    pack_path = src_dir / "pack.toml"
    if not pack_path.is_file():
        raise SystemExit(f"ERROR: pack.toml not found at {pack_path}")

    palette, ramps = parse_pack_toml(pack_path.read_text(encoding="utf-8"))

    names = list(REQUIRED_SPRITES)
    for hair in HAIRSTYLES:
        names.append(f"hair_{hair}_front_behind@4x")
        names.append(f"hair_{hair}_front_over@4x")

    sprites = {}
    used_tokens = set()
    for name in names:
        p = src_dir / f"{name}.sprite"
        if not p.is_file():
            raise SystemExit(f"ERROR: Missing required sprite {p}")
        data = parse_sprite(p)
        sprites[name] = data
        for f in data["frames"]:
            for row in f["rows"]:
                used_tokens.update(row)

    # Keep only palette & ramp keys actually referenced by exported sprites (plus recolor base keys)
    needed_keys = set(used_tokens)
    for k in list(used_tokens):
        if k in ramps:
            needed_keys.add(ramps[k]["of"])
    needed_keys.update(["H", "S", "B", "P", "κ", "."])

    filtered_palette = {k: v for k, v in palette.items() if k in needed_keys}
    filtered_ramps = {k: v for k, v in ramps.items() if k in used_tokens}

    missing_keys = sorted(k for k in used_tokens if k not in filtered_palette and k not in filtered_ramps)
    if missing_keys:
        raise SystemExit(f"ERROR: Undefined palette/ramp tokens: {missing_keys}")

    bundle = {
        "source": "pixtuoid/pixtuoid (MIT, Copyright (c) 2026 Ivan Wang)",
        "version": 1,
        "palette": filtered_palette,
        "ramps": filtered_ramps,
        "hairstyles": HAIRSTYLES,
        "sprites": sprites,
    }

    out_json = out_dir / "sprites.json"
    out_json.write_text(json.dumps(bundle, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")

    # Copy MIT LICENSE alongside sprites
    license_candidate = src_dir.parents[3] / "LICENSE"
    if license_candidate.is_file():
        shutil.copy2(license_candidate, out_dir / "LICENSE-pixtuoid-MIT")

    size_kb = out_json.stat().st_size / 1024.0
    print(f"Exported {len(sprites)} sprites ({len(filtered_palette)} palette keys, {len(filtered_ramps)} ramps) -> {out_json} ({size_kb:.1f} KB)")


if __name__ == "__main__":
    main()
