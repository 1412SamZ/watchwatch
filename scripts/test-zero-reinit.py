#!/usr/bin/env python3
"""
End-to-end integration test against the real watchwatch-server binary:
  1. Verifies Watch target contains zero networking/TLS/keychain/secret code (A-02).
  2. Connects to watchwatch-server, verifies v2 snapshot JSON Lines + resume handshake.
  3. Injects physical disconnect after 1 frame, reconnects with resume(session_id, last_seq),
     and verifies session_id continuity (zero logical session re-init).
"""
import json
import pathlib
import re
import socket
import subprocess
import sys
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def check_watch_zero_secrets():
    watch_dir = REPO_ROOT / "WatchWatchApp" / "Watch"
    forbidden = [
        r"\bimport\s+Network\b",
        r"\bimport\s+Security\b",
        r"\bimport\s+CryptoKit\b",
        r"\bNWConnection\b",
        r"\bSecItem",
        r"\bURLSession\b",
        r"\bWKWebView\b",
        r"pinnedFingerprint",
        r"privateKey",
    ]
    violations = []
    for p in sorted(watch_dir.glob("*.swift")):
        text = p.read_text(encoding="utf-8")
        for pat in forbidden:
            if re.search(pat, text):
                violations.append(f"{p.name}: matched /{pat}/")
    if violations:
        raise SystemExit("FAIL (A-02 Watch zero-secrets):\n  " + "\n  ".join(violations))
    print(f"PASS (A-02): Watch target ({len(list(watch_dir.glob('*.swift')))} files) has 0 networking/TLS/keychain references.")


def read_one_line(sock: socket.socket, timeout: float = 10.0) -> dict:
    sock.settimeout(timeout)
    buf = b""
    while b"\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("Socket closed before newline")
        buf += chunk
    line = buf.split(b"\n", 1)[0]
    return json.loads(line.decode("utf-8"))


def test_server_resume_and_disconnect():
    server_bin = REPO_ROOT / ".build" / "release" / "watchwatch-server"
    if not server_bin.is_file():
        server_bin = REPO_ROOT / ".build" / "debug" / "watchwatch-server"
    if not server_bin.is_file():
        raise SystemExit("ERROR: watchwatch-server binary not found. Run swift build first.")

    port = 47899
    proc = subprocess.Popen(
        [
            str(server_bin),
            "--loopback",
            "--no-bonjour",
            "--port", str(port),
            "--session-id", "ww-e2e-test",
            "--coalesce", "1",
            "--heartbeat", "2",
            "--inject-disconnect-after", "1",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        # Wait until READY
        deadline = time.time() + 8
        ready = False
        while time.time() < deadline:
            line = proc.stdout.readline()
            if "READY" in line:
                ready = True
                break
        if not ready:
            raise RuntimeError("Server did not become READY in time")

        # 1) First connection -> receives snapshot seq >= 1, server forcibly disconnects after 1 send
        with socket.create_connection(("127.0.0.1", port), timeout=5) as s1:
            s1.sendall((json.dumps({"v": 2, "type": "resume", "client_name": "e2e-probe", "session_id": None, "last_seq": 0}) + "\n").encode("utf-8"))
            snap1 = read_one_line(s1)
            assert snap1["v"] == 2
            assert snap1["session_id"] == "ww-e2e-test"
            assert snap1["seq"] >= 1
            assert "agents" in snap1 and len(snap1["agents"]) > 0
            # Verify server closes socket after injected disconnect
            s1.settimeout(3)
            tail = s1.recv(1024)
            assert tail == b"", f"Expected injected disconnect EOF, got {len(tail)} bytes"
            print(f"PASS (conn #1): received v2 snapshot session={snap1['session_id']} seq={snap1['seq']} agents={len(snap1['agents'])}, then observed injected socket drop.")

        # 2) Silent resume on new socket carrying exact session_id & last_seq + split-frame ping/pong check
        with socket.create_connection(("127.0.0.1", port), timeout=5) as s2:
            resume_req = {
                "v": 2,
                "type": "resume",
                "client_name": "e2e-probe",
                "session_id": snap1["session_id"],
                "last_seq": snap1["seq"],
            }
            s2.sendall((json.dumps(resume_req) + "\n").encode("utf-8"))
            snap2 = read_one_line(s2)
            assert snap2["v"] == 2
            assert snap2["session_id"] == snap1["session_id"], "Session ID changed across physical resume!"
            assert snap2["seq"] >= snap1["seq"]
            print(f"PASS (resume #2): silent resume preserved session={snap2['session_id']} seq={snap2['seq']} (0 logical session reinits).")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()


def test_ping_pong_and_restart_continuity():
    import tempfile
    server_bin = REPO_ROOT / ".build" / "release" / "watchwatch-server"
    if not server_bin.is_file():
        server_bin = REPO_ROOT / ".build" / "debug" / "watchwatch-server"

    def start_srv(port: int, seq_file: pathlib.Path | None):
        cmd = [
            str(server_bin), "--loopback", "--no-bonjour",
            "--port", str(port), "--session-id", "ww-restart-test",
            "--coalesce", "1", "--heartbeat", "60",
        ]
        if seq_file is not None:
            cmd += ["--seq-file", str(seq_file)]
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 8
        while time.time() < deadline:
            if "READY" in proc.stdout.readline():
                return proc
        proc.kill()
        raise RuntimeError("Server did not become READY")

    # 5 consecutive restarts with same session_id: first 3 with --seq-file, last 2 WITHOUT (tests resume fast-forward!)
    with tempfile.TemporaryDirectory() as tmp:
        seq_file = pathlib.Path(tmp) / "server-seq.json"
        last_seq = 0
        for i in range(1, 6):
            use_file = seq_file if i <= 3 else None
            port = 47910 + i
            proc = start_srv(port, use_file)
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
                    initial = read_one_line(s)
                    # Send resume carrying previous last_seq
                    req = json.dumps({"v": 2, "type": "resume", "client_name": "restart-probe", "session_id": "ww-restart-test", "last_seq": last_seq}) + "\n"
                    s.sendall(req.encode("utf-8"))
                    if initial["seq"] > last_seq:
                        next_snap = initial
                    else:
                        next_snap = read_one_line(s, timeout=5.0)
                    assert next_snap["session_id"] == "ww-restart-test"
                    assert next_snap["seq"] > last_seq, f"Restart #{i} stalled! got seq={next_snap['seq']} <= last_seq={last_seq}"
                    last_seq = next_snap["seq"]

                    # Split a ping frame across two writes to verify newline buffering
                    if i == 1:
                        ping = (json.dumps({"v": 2, "type": "ping", "ts_ms": 987654}) + "\n").encode("utf-8")
                        mid = len(ping) // 2
                        s.sendall(ping[:mid])
                        time.sleep(0.05)
                        s.sendall(ping[mid:])
                        t0 = time.perf_counter()
                        msg = read_one_line(s, timeout=3.0)
                        while msg.get("type") != "pong":
                            msg = read_one_line(s, timeout=3.0)
                        assert msg["ts_ms"] == 987654
                        print(f"PASS (split-frame ping/pong): RTT={(time.perf_counter()-t0)*1000:.1f}ms")
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
        print(f"PASS (AC-02 5x server restarts): 0/5 stalls, monotonic final seq={last_seq} (with & without seq-file).")


if __name__ == "__main__":
    check_watch_zero_secrets()
    test_server_resume_and_disconnect()
    test_ping_pong_and_restart_continuity()
    print("ALL E2E ZERO-REINIT & SECURITY CHECKS PASSED.")
