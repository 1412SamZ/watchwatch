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
  09_lounge_list.png 09b_lounge_office.png \
  10a_hud_live.png 10b_hud_syncing.png 10c_hud_stale.png 10d_hud_offline.png 11_sync_settings.png 12_stats_age.png \
  matrix_office_dlc.png matrix_coverflow.png matrix_dlc_menu.png matrix_lounge.png matrix_sync_hud.png; do
  rm -f "$OUT_DIR/$f"
done

# Preflight Pillow + compose-matrix.py + required DLC showcase asset so CAP never silently fails after 8 captures.
APP_FRAMEWORK_DIR="${APP_FRAMEWORK_DIR:-$REPO_ROOT/../app-delivery-framework-skill}"
COMPOSE_MATRIX="$APP_FRAMEWORK_DIR/scripts/compose-matrix.py"
if [[ ! -f "$COMPOSE_MATRIX" ]]; then
  echo "FAIL: compose-matrix.py not found at $COMPOSE_MATRIX (set APP_FRAMEWORK_DIR)" >&2
  exit 1
fi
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
capture_one "09_lounge_list"           -wwLoungeDemo  -wwTab lounge  -wwOfficeMode loungeEnabled -wwIdleMins 30 -wwDLCMode deepseek -wwDLCUnmatched 0
capture_one "09b_lounge_office"        -wwLoungeDemo  -wwTab office  -wwOfficeMode loungeEnabled -wwIdleMins 30 -wwDLCMode deepseek -wwDLCUnmatched 0
capture_one "10a_hud_live"             -wwDemoSnapshot -wwDLCMode deepseek -wwDLCUnmatched 0 -wwHudState live
capture_one "10b_hud_syncing"          -wwDemoSnapshot -wwDLCMode deepseek -wwDLCUnmatched 0 -wwHudState syncing
capture_one "10c_hud_stale"            -wwDemoSnapshot -wwDLCMode deepseek -wwDLCUnmatched 0 -wwHudState stale   -wwHudAge 9s
capture_one "10d_hud_offline"          -wwDemoSnapshot -wwDLCMode deepseek -wwDLCUnmatched 0 -wwHudState offline -wwHudAge 24s
capture_one "11_sync_settings"         -wwDemoSnapshot -wwTab sync
capture_one "12_stats_age"             -wwDemoSnapshot -wwTab stats -wwScrollStatsSummary

# Delegate blank checks, pairwise pixel-diff assertions, and labeled matrix composition
# to the shared app-delivery-framework-skill compose-matrix.py script.
SPEC_DIR="$(mktemp -d)"
trap 'rm -rf "$SPEC_DIR"' EXIT

python3 - "$OUT_DIR" "$SPEC_DIR" <<'PY'
import json, pathlib, sys

out = pathlib.Path(sys.argv[1])
spec_dir = pathlib.Path(sys.argv[2])

def write_spec(filename, payload):
    (spec_dir / filename).write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")

office_body = [0, 80, 416, 440]
menu_body = [0, 120, 416, 460]
cf_body = [60, 70, 356, 460]
cf_shots = ["05_cf_deepseek.png", "06_cf_gemini.png", "07_cf_mistral_wait.png", "08_cf_doubao_idle.png"]

write_spec("office_dlc.json", {
    "title": "WatchWatch P3 CAP · Office & DLC Menu Matrix",
    "out": str(out / "matrix_office_dlc.png"),
    "cols": 2,
    "min_stddev": 8.0,
    "items": [
        {"label": "01 · DeepSeek ON (exact)",    "path": str(out / "01_office_deepseek_match.png")},
        {"label": "02 · DLC OFF (pure base)",    "path": str(out / "02_office_none.png")},
        {"label": "03 · DS+Mistral (unmatched)", "path": str(out / "03_office_unmatched_pool.png")},
        {"label": "04 · DLC Toggle Menu",        "path": str(out / "04_dlc_menu.png")},
    ],
    "distinct": [
        {"a": "01_office_deepseek_match.png", "b": "02_office_none.png",           "box": office_body, "min_diff": 0.8},
        {"a": "01_office_deepseek_match.png", "b": "03_office_unmatched_pool.png", "box": office_body, "min_diff": 0.8},
        {"a": "02_office_none.png",           "b": "03_office_unmatched_pool.png", "box": office_body, "min_diff": 0.8},
    ],
})

write_spec("coverflow.json", {
    "title": "WatchWatch P3 CAP · Cover Flow Figurine Matrix",
    "out": str(out / "matrix_coverflow.png"),
    "cols": 2,
    "min_stddev": 8.0,
    "items": [
        {"label": "05 · CF 01 DeepSeek (work)", "path": str(out / "05_cf_deepseek.png")},
        {"label": "06 · CF 05 Gemini (work)",   "path": str(out / "06_cf_gemini.png")},
        {"label": "07 · CF 12 Mistral (wait)",  "path": str(out / "07_cf_mistral_wait.png")},
        {"label": "08 · CF 16 Doubao (idle)",   "path": str(out / "08_cf_doubao_idle.png")},
    ],
    "distinct": [
        {"a": cf_shots[i], "b": cf_shots[j], "box": cf_body, "min_diff": 5.0}
        for i in range(len(cf_shots))
        for j in range(i + 1, len(cf_shots))
    ],
})

write_spec("dlc_menu.json", {
    "title": "WatchWatch P3 CAP · DLC Rules & Toggles Pair",
    "out": str(out / "matrix_dlc_menu.png"),
    "cols": 2,
    "min_stddev": 8.0,
    "items": [
        {"label": "04a · DLC Rules (Top)",        "path": str(out / "04_dlc_menu.png")},
        {"label": "04b · DLC Toggles (Scrolled)", "path": str(out / "04b_dlc_menu_scrolled.png")},
    ],
    "distinct": [
        {"a": "04_dlc_menu.png", "b": "04b_dlc_menu_scrolled.png", "box": menu_body, "min_diff": 2.0},
    ],
})

write_spec("lounge.json", {
    "title": "WatchWatch P3 CAP · Off-Duty Lounge & Filtered Office",
    "out": str(out / "matrix_lounge.png"),
    "cols": 2,
    "min_stddev": 8.0,
    "items": [
        {"label": "09 · Lounge List (3 resting)", "path": str(out / "09_lounge_list.png")},
        {"label": "09b · Office (3 active desks)", "path": str(out / "09b_lounge_office.png")},
    ],
    "distinct": [
        {"a": "09_lounge_list.png", "b": "09b_lounge_office.png", "box": office_body, "min_diff": 5.0},
    ],
})

hud_bar = [40, 452, 376, 496]
write_spec("sync_hud.json", {
    "title": "WatchWatch P3 CAP · 4-State Connection HUD & Sync Menu",
    "out": str(out / "matrix_sync_hud.png"),
    "cols": 3,
    "min_stddev": 8.0,
    "items": [
        {"label": "10a · HUD Live",            "path": str(out / "10a_hud_live.png")},
        {"label": "10b · HUD Syncing",         "path": str(out / "10b_hud_syncing.png")},
        {"label": "10c · HUD Stale (9s)",      "path": str(out / "10c_hud_stale.png")},
        {"label": "10d · HUD Offline (24s)",   "path": str(out / "10d_hud_offline.png")},
        {"label": "11 · Sync Settings (3)",    "path": str(out / "11_sync_settings.png")},
        {"label": "12 · Stats Age Rows",       "path": str(out / "12_stats_age.png")},
    ],
    "distinct": [
        {"a": "10a_hud_live.png",    "b": "10b_hud_syncing.png", "box": hud_bar, "min_diff": 0.4},
        {"a": "10c_hud_stale.png",   "b": "10d_hud_offline.png", "box": hud_bar, "min_diff": 0.4},
        {"a": "10a_hud_live.png",    "b": "10c_hud_stale.png",   "box": hud_bar, "min_diff": 0.8},
        {"a": "10a_hud_live.png",    "b": "11_sync_settings.png","box": office_body, "min_diff": 5.0},
    ],
})
PY

python3 "$COMPOSE_MATRIX" --spec "$SPEC_DIR/office_dlc.json"
python3 "$COMPOSE_MATRIX" --spec "$SPEC_DIR/coverflow.json"
python3 "$COMPOSE_MATRIX" --spec "$SPEC_DIR/dlc_menu.json"
python3 "$COMPOSE_MATRIX" --spec "$SPEC_DIR/lounge.json"
python3 "$COMPOSE_MATRIX" --spec "$SPEC_DIR/sync_hud.json"

echo "WATCHWATCH_CAP=PASS out=$OUT_DIR"
