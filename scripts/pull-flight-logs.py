#!/usr/bin/env python3
"""Pull zero-secret flight logs from iPhone & Watch via devicectl and merge with Mac logs by ts_ms."""
from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys
from collections import Counter
from datetime import datetime

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / ".test-artifacts" / "flight-logs"
END_ORDER = {"mac_sim": 0, "mac_srv": 1, "ios": 2, "watch": 3}


def pull_device_log(udid: str, bundle_id: str, dest: pathlib.Path, label: str) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "xcrun", "devicectl", "device", "copy", "from",
        "--device", udid,
        "--domain-type", "appDataContainer",
        "--domain-identifier", bundle_id,
        "--source", "Documents/flight-log.jsonl",
        "--destination", str(dest),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode == 0 and dest.exists():
        print(f"PULL OK  {label}: {dest.stat().st_size}B -> {dest}")
        return True
    raw_err = (res.stderr or res.stdout).strip()
    err_lines = [l.strip() for l in raw_err.splitlines() if l.strip() and l.strip() not in (")", "-", "----------------------------------------")]
    print(f"PULL WARN {label}: {err_lines[0] if err_lines else 'no file'}")
    return False


def load_jsonl(path: pathlib.Path) -> list[dict]:
    if not path.exists():
        return []
    out = []
    for raw in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            obj = json.loads(raw)
            if "ts_ms" in obj and "end" in obj and "ev" in obj:
                out.append(obj)
        except Exception:
            continue
    return out


def format_row(rec: dict, base_ts: int) -> str:
    ts = int(rec["ts_ms"])
    stamp = datetime.fromtimestamp(ts / 1000).strftime("%H:%M:%S.%f")[:-3]
    delta = ts - base_ts
    parts = []
    for k in ("sid", "req", "seq", "hb", "scan_ok", "bg", "bg_rem", "reason", "extra"):
        if k in rec and rec[k] is not None:
            parts.append(f"{k}={rec[k]}")
    return f"{stamp} | +{delta:7d}ms | {rec['end']:7s} | {rec['ev']:14s} | {' '.join(parts)}"


def main() -> int:
    ap = argparse.ArgumentParser(description="Pull and time-align WatchWatch 3-end flight logs")
    ap.add_argument("--pull", action="store_true", help="Pull Documents/flight-log.jsonl from physical devices")
    ap.add_argument("--iphone-udid", default=None)
    ap.add_argument("--watch-udid", default=None)
    ap.add_argument("--ios-bundle", default="com.systemsolutions.watchwatch")
    ap.add_argument("--watch-bundle", default="com.systemsolutions.watchwatch.watchkitapp")
    ap.add_argument("--since-sec", type=int, default=0, help="Keep only last N seconds")
    ap.add_argument("--tail", type=int, default=120, help="Print last N merged rows")
    ap.add_argument("--out", type=pathlib.Path, default=REPO_ROOT / ".test-artifacts" / "flight-merged.txt")
    args = ap.parse_args()

    ios_log = OUT_DIR / "ios-flight.jsonl"
    watch_log = OUT_DIR / "watch-flight.jsonl"
    if args.pull:
        if args.iphone_udid:
            pull_device_log(args.iphone_udid, args.ios_bundle, ios_log, "ios")
        if args.watch_udid:
            pull_device_log(args.watch_udid, args.watch_bundle, watch_log, "watch")

    sources = [
        REPO_ROOT / ".test-artifacts" / "flight-mac-sim.jsonl",
        REPO_ROOT / ".test-artifacts" / "flight-mac-srv.jsonl",
        ios_log,
        watch_log,
    ]
    rows: list[dict] = []
    for p in sources:
        rows.extend(load_jsonl(p))
    if args.since_sec > 0 and rows:
        cutoff = max(int(r["ts_ms"]) for r in rows) - args.since_sec * 1000
        rows = [r for r in rows if int(r["ts_ms"]) >= cutoff]
    rows.sort(key=lambda r: (int(r["ts_ms"]), END_ORDER.get(str(r["end"]), 9)))

    if not rows:
        print("NO_FLIGHT_EVENTS")
        return 0

    base_ts = int(rows[0]["ts_ms"])
    end_counts = Counter(r["end"] for r in rows)
    ev_counts = Counter(f"{r['end']}:{r['ev']}" for r in rows)
    summary_lines = [
        f"MERGED_TOTAL={len(rows)} by_end={dict(end_counts)}",
        f"WATCHDOGS={ev_counts.get('watch:watchdog', 0)} IOS_DROPS={ev_counts.get('ios:active_drop', 0)} SCAN_FALSE={sum(1 for r in rows if r.get('scan_ok') is False)} HUD_CHANGES={ev_counts.get('watch:hud_change', 0)}",
    ]
    formatted = [format_row(r, base_ts) for r in rows]
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(summary_lines + [""] + formatted) + "\n", encoding="utf-8")

    for line in summary_lines:
        print(line)
    print(f"SAVED={args.out}")
    print("--- TIMELINE ---")
    for line in formatted[-args.tail:]:
        print(line)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
