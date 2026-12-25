#!/usr/bin/env bash
set -euo pipefail

# WatchWatch deterministic G1 hard gate (applied from Jacobin v0.5).
# Checks: Release unit/privacy/benchmark tests, server build, zero-reinit E2E,
# Watch zero-secrets static scan, real TLS cert pinning E2E, and optional Xcode build.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WITH_XCODE=0
if [[ "${1:-}" == "--with-xcode" ]]; then
  WITH_XCODE=1
fi

cd "$REPO_ROOT"

echo "=== [1/5] Swift Release tests (protocol, privacy, TLS isolation, v0 vs v1 bench) ==="
swift test -c release

echo "=== [2/5] Release server build ==="
swift build -c release --product watchwatch-server

echo "=== [3/5] Watch zero-secrets static scan + zero-reinit E2E ==="
python3 scripts/test-zero-reinit.py

echo "=== [4/5] Swift 6 @MainActor background-callback isolation scan (RelayService.swift) ==="
python3 - <<'PY'
import pathlib, re
src = pathlib.Path("WatchWatchApp/iOS/RelayService.swift").read_text(encoding="utf-8")
lines = src.splitlines()
patterns = [
    "sec_protocol_options_set_verify_block",
    "browseResultsChangedHandler =",
    "pathUpdateHandler =",
    "viabilityUpdateHandler =",
    "betterPathUpdateHandler =",
    ".stateUpdateHandler =",
    ".receive(",
]
current_func = None
brace_depth = 0
func_depth = None
violations = []
for idx, line in enumerate(lines, 1):
    stripped = line.strip()
    if stripped.startswith("//"):
        continue
    if re.search(r"\bfunc\s+\w+", stripped):
        is_nonisolated = "nonisolated" in stripped
        current_func = (idx, stripped, is_nonisolated)
        func_depth = brace_depth
    for pat in patterns:
        if pat in stripped and not pat.endswith("Handler ="):
            if not current_func or not current_func[2]:
                violations.append(f"L{idx}: '{pat}' outside nonisolated func (in: {current_func})")
        elif pat.endswith("Handler =") and "= nil" not in stripped and pat in stripped:
            if not current_func or not current_func[2]:
                violations.append(f"L{idx}: '{pat}' outside nonisolated func (in: {current_func})")
    brace_depth += line.count("{") - line.count("}")
    if func_depth is not None and brace_depth <= func_depth:
        current_func = None
        func_depth = None
if violations:
    raise SystemExit("FAIL: Swift 6 @MainActor isolation hazard:\n  " + "\n  ".join(violations))
print("PASS: All NWProtocolTLS/NWBrowser/NWConnection callbacks in RelayService.swift are inside nonisolated funcs.")
PY

echo "=== [5/5] Real self-signed LAN TLS certificate pinning E2E ==="
python3 scripts/test-tls-pin.py

if [[ "$WITH_XCODE" -eq 1 ]]; then
  echo "=== [Xcode] Simulator build (WatchWatchiOS + embedded WatchWatchWatch) ==="
  xcodebuild -project WatchWatch.xcodeproj -scheme WatchWatchiOS -configuration Debug \
    -destination 'id=3CABF7B9-634F-480C-B390-CD0C5FA73ED9' \
    -derivedDataPath .build/xcode-dd build
fi

echo "WATCHWATCH_G1=PASS"
