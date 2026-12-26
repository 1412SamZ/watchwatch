#!/usr/bin/env bash
set -euo pipefail

# WatchWatch deterministic UI screenshot matrix gate (P3 CAP — 0 AI tokens).
# Installs built Simulator apps, captures fixed Watch UI states, rejects splash/black frames,
# and builds two 2x2 review matrices for independent visual blind review (CR).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

OUT_DIR="${WW_UI_OUT_DIR:-$REPO_ROOT/.test-artifacts/ui-matrix}"
APP_IOS=".build/xcode-dd/Build/Products/Debug-iphonesimulator/WatchWatchiOS.app"
APP_WATCH="$APP_IOS/Watch/WatchWatchWatch.app"
WATCH_BUNDLE="com.local.watchwatch.watchkitapp"
IOS_BUNDLE="com.local.watchwatch"
MIN_BYTES="${WW_MIN_SHOT_BYTES:-30000}"

if [[ ! -d "$APP_WATCH" ]]; then
  echo "FAIL: Missing built Watch app at $APP_WATCH (run ./scripts/check-watchwatch.sh --with-xcode first)" >&2
  exit 1
fi

WATCH_UDID="${WW_WATCH_UDID:-$(xcrun simctl list devices booted | python3 -c 'import re,sys; print(next((m.group(1) for l in sys.stdin if "Apple Watch" in l for m in [re.search(r"([0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})", l)] if m), ""))')}"
IOS_UDID="${WW_IOS_UDID:-$(xcrun simctl list devices booted | python3 -c 'import re,sys; print(next((m.group(1) for l in sys.stdin if "iPhone" in l for m in [re.search(r"([0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})", l)] if m), ""))')}"
if [[ -z "$WATCH_UDID" ]]; then
  echo "FAIL: No booted Apple Watch Simulator found." >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
# Delete ONLY known files emitted by this script (never wipe unrelated PNGs in WW_UI_OUT_DIR).
for f in \
  01_office_deepseek_match.png 02_office_none.png 03_office_unmatched_pool.png 04_dlc_menu.png \
  04b_dlc_menu_scrolled.png \
  05_cf_deepseek.png 06_cf_gemini.png 07_cf_mistral_wait.png 08_cf_doubao_idle.png \
  matrix_office_dlc.png matrix_coverflow.png matrix_dlc_menu.png; do
  rm -f "$OUT_DIR/$f"
done

# Preflight Pillow + required DLC showcase asset so CAP never silently fails after 8 captures.
if ! python3 -c "import PIL" >/dev/null 2>&1; then
  echo "FAIL: python3 Pillow (PIL) is required to build screenshot matrices" >&2
  exit 1
fi

INDEX_LINES="$(python3 - "$APP_WATCH/ai_girls_showcase.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
if not p.is_file():
    raise SystemExit(f"FAIL: missing bundled DLC showcase pack: {p}")
data = json.loads(p.read_text(encoding="utf-8"))
all_chars = data.get("characters", [])
dlc_chars = [c for c in all_chars if c.get("isDLC")]
if len(dlc_chars) < 16:
    raise SystemExit(f"FAIL: expected >=16 DLC characters in {p}, found {len(dlc_chars)}")
ids = [c.get("id") for c in all_chars]
for req in ("deepseek", "gemini", "mistral", "doubao"):
    if req not in ids:
        raise SystemExit(f"FAIL: missing required DLC id '{req}' in {p} (found={ids})")
    print(f"{req}={ids.index(req)}")
PY
)"
idx_for() {
  local key="$1"
  echo "$INDEX_LINES" | awk -F= -v k="$key" '$1 == k { print $2; exit }'
}
IDX_DEEPSEEK="$(idx_for deepseek)"
IDX_GEMINI="$(idx_for gemini)"
IDX_MISTRAL="$(idx_for mistral)"
IDX_DOUBAO="$(idx_for doubao)"
echo "PREFLIGHT OK: Pillow + 16 DLC characters verified (indices: deepseek=$IDX_DEEPSEEK gemini=$IDX_GEMINI mistral=$IDX_MISTRAL doubao=$IDX_DOUBAO)"

if [[ -n "$IOS_UDID" && -d "$APP_IOS" ]]; then
  xcrun simctl install "$IOS_UDID" "$APP_IOS"
fi
xcrun simctl install "$WATCH_UDID" "$APP_WATCH"

capture_one() {
  local name="$1"
  shift
  local target="$OUT_DIR/${name}.png"
  local attempt=1
  while [[ $attempt -le 2 ]]; do
    xcrun simctl terminate "$WATCH_UDID" "$WATCH_BUNDLE" 2>/dev/null || true
    xcrun simctl launch "$WATCH_UDID" "$WATCH_BUNDLE" "$@" >/dev/null
    sleep $((attempt == 1 ? 3 : 5))
    xcrun simctl io "$WATCH_UDID" screenshot "$target" >/dev/null 2>&1
    local sz
    sz=$(wc -c < "$target" | tr -d ' ')
    if [[ "$sz" -ge "$MIN_BYTES" ]]; then
      echo "CAP OK  $name (${sz}B, attempt $attempt)"
      return 0
    fi
    echo "CAP RETRY $name too small (${sz}B < ${MIN_BYTES}B, likely splash/blank)"
    attempt=$((attempt + 1))
  done
  echo "FAIL: $name remained under ${MIN_BYTES}B after 2 attempts" >&2
  return 1
}

capture_one "01_office_deepseek_match" -wwDemoSnapshot -wwDLCMode deepseek         -wwDLCUnmatched 0
capture_one "02_office_none"           -wwDemoSnapshot -wwDLCMode none             -wwDLCUnmatched 0
capture_one "03_office_unmatched_pool" -wwDemoSnapshot -wwDLCMode deepseek,mistral -wwDLCUnmatched 1
capture_one "04_dlc_menu"              -wwTab dlc      -wwDLCMode deepseek         -wwDLCUnmatched 1
capture_one "04b_dlc_menu_scrolled"    -wwTab dlc      -wwDLCMode deepseek         -wwDLCUnmatched 1 -wwScrollDLCList
capture_one "05_cf_deepseek"           -wwTab coverflow -wwCoverIndex "$IDX_DEEPSEEK" -wwCoverState working
capture_one "06_cf_gemini"             -wwTab coverflow -wwCoverIndex "$IDX_GEMINI"   -wwCoverState working
capture_one "07_cf_mistral_wait"       -wwTab coverflow -wwCoverIndex "$IDX_MISTRAL"  -wwCoverState waiting
capture_one "08_cf_doubao_idle"        -wwTab coverflow -wwCoverIndex "$IDX_DOUBAO"   -wwCoverState idle

python3 - "$OUT_DIR" <<'PY'
import pathlib, sys
from PIL import Image, ImageChops, ImageDraw, ImageFont, ImageStat

out = pathlib.Path(sys.argv[1])

def load_font(sz):
    for fp in ["/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/STHeiti Medium.ttc"]:
        try:
            return ImageFont.truetype(fp, sz)
        except Exception:
            pass
    return ImageFont.load_default()

def check_nonblank(path):
    im = Image.open(path).convert("RGB")
    st = ImageStat.Stat(im)
    avg_std = sum(st.stddev) / 3.0
    if avg_std < 8.0:
        raise SystemExit(f"FAIL: {path.name} looks blank/solid (avg_stddev={avg_std:.2f})")
    return im

def assert_distinct(name_a, name_b, box=None, min_diff=0.8):
    a = Image.open(out / name_a).convert("RGB")
    b = Image.open(out / name_b).convert("RGB")
    if box:
        a = a.crop(box)
        b = b.crop(box)
    diff = ImageChops.difference(a, b)
    mean_diff = sum(ImageStat.Stat(diff).mean) / 3.0
    if mean_diff < min_diff:
        raise SystemExit(f"FAIL: {name_a} and {name_b} appear visually identical (mean_diff={mean_diff:.3f} < {min_diff})")
    print(f"DIFF OK {name_a} vs {name_b} (mean_diff={mean_diff:.2f})")

# Reject silent fixture/scroll failures where distinct requested states produce identical frames.
office_body = (0, 80, 416, 440)
menu_body = (0, 120, 416, 460)
assert_distinct("01_office_deepseek_match.png", "02_office_none.png", office_body)
assert_distinct("01_office_deepseek_match.png", "03_office_unmatched_pool.png", office_body)
assert_distinct("02_office_none.png", "03_office_unmatched_pool.png", office_body)
assert_distinct("04_dlc_menu.png", "04b_dlc_menu_scrolled.png", menu_body, min_diff=2.0)

cf_body = (60, 70, 356, 460)
cf_shots = ["05_cf_deepseek.png", "06_cf_gemini.png", "07_cf_mistral_wait.png", "08_cf_doubao_idle.png"]
for i in range(len(cf_shots)):
    for j in range(i + 1, len(cf_shots)):
        assert_distinct(cf_shots[i], cf_shots[j], cf_body, min_diff=5.0)

def make_grid(items, dst_name, title):
    ims = [(lbl, check_nonblank(out / fn)) for lbl, fn in items]
    tw = max(im.width for _, im in ims)
    th = max(im.height for _, im in ims)
    pad, hdr, cap_h = 16, 44, 28
    canvas = Image.new("RGB", (tw * 2 + pad * 3, hdr + (th + cap_h) * 2 + pad * 3), (12, 10, 18))
    dr = ImageDraw.Draw(canvas)
    ft = load_font(20)
    fl = load_font(15)
    dr.text((pad, 12), title, font=ft, fill=(235, 232, 246))
    for i, (lbl, im) in enumerate(ims):
        r, c = i // 2, i % 2
        x = pad + c * (tw + pad)
        y = hdr + pad + r * (th + cap_h + pad)
        canvas.paste(im, (x, y))
        dr.text((x + 4, y + th + 6), lbl, font=fl, fill=(195, 192, 214))
    dst = out / dst_name
    canvas.save(dst)
    print(f"MATRIX OK {dst} ({canvas.size[0]}x{canvas.size[1]})")

make_grid([
    ("01 · DeepSeek ON (exact)",      "01_office_deepseek_match.png"),
    ("02 · DLC OFF (pure base)",      "02_office_none.png"),
    ("03 · DS+Mistral (unmatched)",   "03_office_unmatched_pool.png"),
    ("04 · DLC Toggle Menu",          "04_dlc_menu.png"),
], "matrix_office_dlc.png", "WatchWatch P3 CAP · Office & DLC Menu Matrix")

make_grid([
    ("05 · CF 01 DeepSeek (work)", "05_cf_deepseek.png"),
    ("06 · CF 05 Gemini (work)",   "06_cf_gemini.png"),
    ("07 · CF 12 Mistral (wait)",  "07_cf_mistral_wait.png"),
    ("08 · CF 16 Doubao (idle)",   "08_cf_doubao_idle.png"),
], "matrix_coverflow.png", "WatchWatch P3 CAP · Cover Flow Figurine Matrix")

def make_pair(items, dst_name, title):
    ims = [(lbl, check_nonblank(out / fn)) for lbl, fn in items]
    tw = max(im.width for _, im in ims)
    th = max(im.height for _, im in ims)
    pad, hdr, cap_h = 16, 44, 28
    canvas = Image.new("RGB", (tw * 2 + pad * 3, hdr + th + cap_h + pad * 2), (12, 10, 18))
    dr = ImageDraw.Draw(canvas)
    ft = load_font(20)
    fl = load_font(15)
    dr.text((pad, 12), title, font=ft, fill=(235, 232, 246))
    for i, (lbl, im) in enumerate(ims):
        x = pad + i * (tw + pad)
        y = hdr + pad
        canvas.paste(im, (x, y))
        dr.text((x + 4, y + th + 6), lbl, font=fl, fill=(195, 192, 214))
    dst = out / dst_name
    canvas.save(dst)
    print(f"MATRIX OK {dst} ({canvas.size[0]}x{canvas.size[1]})")

make_pair([
    ("04a · DLC Rules (Top)",         "04_dlc_menu.png"),
    ("04b · DLC Toggles (Scrolled)",  "04b_dlc_menu_scrolled.png"),
], "matrix_dlc_menu.png", "WatchWatch P3 CAP · DLC Rules & Toggles Pair")
PY

echo "WATCHWATCH_CAP=PASS out=$OUT_DIR"
