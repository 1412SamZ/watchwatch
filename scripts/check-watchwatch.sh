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

echo "=== [2/5] Release server binary check (already built by swift test -c release) ==="
if [[ ! -x .build/release/watchwatch-server ]]; then
  swift build -c release --product watchwatch-server
else
  echo "SKIP redundant build: .build/release/watchwatch-server exists (built in step [1/5])."
fi

echo "=== [3/5] Watch zero-secrets static scan + zero-reinit E2E ==="
python3 scripts/test-zero-reinit.py

echo "=== [4/5] Swift 6 @MainActor background-callback isolation scan (RelayService + WatchSessionReceiver) ==="
python3 - <<'PY'
import pathlib, re
patterns = [
    "sec_protocol_options_set_verify_block",
    "browseResultsChangedHandler =",
    "pathUpdateHandler =",
    "viabilityUpdateHandler =",
    "betterPathUpdateHandler =",
    ".stateUpdateHandler =",
    ".receive(minimumIncompleteLength:",
    "session.sendMessage(",
    "UIApplication.shared.beginBackgroundTask(",
]
violations = []
for rel in ("WatchWatchApp/iOS/RelayService.swift", "WatchWatchApp/Watch/WatchSessionReceiver.swift"):
    src = pathlib.Path(rel).read_text(encoding="utf-8")
    current_func = None
    pending_func = None
    brace_depth = 0
    func_depth = None
    for idx, line in enumerate(src.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
        if re.search(r"\bfunc\s+\w+", stripped):
            is_nonisolated = "nonisolated" in stripped
            if "{" in stripped:
                current_func = (idx, stripped, is_nonisolated)
                func_depth = brace_depth
                pending_func = None
            else:
                pending_func = (idx, stripped, is_nonisolated)
        elif pending_func is not None and "{" in stripped:
            current_func = pending_func
            func_depth = brace_depth
            pending_func = None
        for pat in patterns:
            if pat in stripped:
                if pat.endswith("Handler =") and "= nil" in stripped:
                    continue
                if not current_func or not current_func[2]:
                    violations.append(f"{rel}:L{idx}: '{pat}' outside nonisolated func (in: {current_func})")
        brace_depth += line.count("{") - line.count("}")
        if func_depth is not None and brace_depth <= func_depth:
            current_func = None
            func_depth = None
if violations:
    raise SystemExit("FAIL: Swift 6 @MainActor isolation hazard:\n  " + "\n  ".join(violations))
print("PASS: All NW*/WCSession.sendMessage/beginBackgroundTask callbacks in RelayService + WatchSessionReceiver are inside nonisolated funcs.")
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
