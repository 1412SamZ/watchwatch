#!/usr/bin/env python3
"""
Standalone T1 connectivity & protocol stress test for `watchwatch-server`.

Completely isolated from live services (47822 / 47829) and `~/.watchwatch/tls/`:
  - Generates an ephemeral self-signed RSA-2048 cert/PKCS#12 in a temp directory
    with a random runtime password (never printed or persisted).
  - Binds exclusively to 127.0.0.1 on dynamically chosen free ports.
  - Emits a structured JSON report with per-scenario n, p50/p95/p99, pass/fail,
    and server RSS / FD drift.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import math
import os
import pathlib
import random
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_SERVER_BIN = REPO_ROOT / ".build" / "release" / "watchwatch-server"
DEFAULT_REPORT_PATH = REPO_ROOT / ".test-artifacts" / "stress-t1-report.json"


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def pick_closed_port() -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = int(s.getsockname()[1])
    s.close()
    return port


def percentile(values: list[float], p: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, math.ceil((p / 100.0) * len(ordered)) - 1))
    return round(ordered[idx], 2)


def stats_ms(samples: list[float]) -> dict[str, Any]:
    if not samples:
        return {"n": 0, "min_ms": None, "p50_ms": None, "p95_ms": None, "p99_ms": None, "max_ms": None}
    return {
        "n": len(samples),
        "min_ms": round(min(samples), 2),
        "p50_ms": percentile(samples, 50),
        "p95_ms": percentile(samples, 95),
        "p99_ms": percentile(samples, 99),
        "max_ms": round(max(samples), 2),
    }


def proc_metrics(pid: int) -> dict[str, int | None]:
    rss_kb: int | None = None
    fd_count: int | None = None
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True, stderr=subprocess.DEVNULL).strip()
        if out.isdigit():
            rss_kb = int(out)
    except Exception:
        pass
    try:
        out = subprocess.check_output(["lsof", "-nP", "-p", str(pid)], text=True, stderr=subprocess.DEVNULL)
        lines = [ln for ln in out.splitlines() if ln.strip()]
        fd_count = max(0, len(lines) - 1) if lines else 0
    except Exception:
        pass
    return {"rss_kb": rss_kb, "fd_count": fd_count}


def make_ephemeral_tls(tmp_dir: pathlib.Path) -> tuple[pathlib.Path, str, str]:
    key_path = tmp_dir / "server.key"
    cert_path = tmp_dir / "server.crt"
    p12_path = tmp_dir / "server.p12"
    password = secrets.token_hex(16)
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", str(key_path), "-out", str(cert_path),
            "-days", "1", "-nodes", "-subj", "/CN=watchwatch.local",
        ],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    subprocess.run(
        [
            "openssl", "pkcs12", "-export",
            "-inkey", str(key_path), "-in", str(cert_path),
            "-out", str(p12_path), "-passout", f"pass:{password}",
        ],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    der = subprocess.check_output(["openssl", "x509", "-in", str(cert_path), "-outform", "DER"], stderr=subprocess.PIPE)
    pin = hashlib.sha256(der).hexdigest().lower()
    return p12_path, password, pin


class ServerInstance:
    def __init__(self, server_bin: pathlib.Path, port: int, args: list[str]) -> None:
        self.server_bin = server_bin
        self.port = port
        self.args = args
        self.proc: subprocess.Popen[str] | None = None
        self.stdout_lines: list[str] = []
        self._reader_thread: threading.Thread | None = None
        self._ready_event = threading.Event()
        self._stderr_buf: list[str] = []
        self._stderr_thread: threading.Thread | None = None

    def start(self, timeout: float = 8.0) -> None:
        cmd = [str(self.server_bin), "--loopback", "--no-bonjour", "--port", str(self.port), *self.args]
        self.proc = subprocess.Popen(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1
        )
        assert self.proc.stdout is not None and self.proc.stderr is not None

        def read_stdout() -> None:
            assert self.proc is not None and self.proc.stdout is not None
            for line in self.proc.stdout:
                self.stdout_lines.append(line.rstrip("\n"))
                if "READY" in line:
                    self._ready_event.set()

        def read_stderr() -> None:
            assert self.proc is not None and self.proc.stderr is not None
            for line in self.proc.stderr:
                self._stderr_buf.append(line.rstrip("\n"))

        self._reader_thread = threading.Thread(target=read_stdout, daemon=True)
        self._stderr_thread = threading.Thread(target=read_stderr, daemon=True)
        self._reader_thread.start()
        self._stderr_thread.start()

        if not self._ready_event.wait(timeout):
            rc = self.proc.poll()
            self.stop()
            raise RuntimeError(f"Server did not become READY in {timeout}s (rc={rc}, stderr={self._stderr_buf[-5:]})")

    def is_alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def pid(self) -> int:
        assert self.proc is not None
        return self.proc.pid

    def stop(self) -> None:
        if self.proc is None:
            return
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        self.proc = None

    def __enter__(self) -> "ServerInstance":
        self.start()
        return self

    def __exit__(self, *_: Any) -> None:
        self.stop()


class LineTLSClient:
    def __init__(self, port: int, expected_pin: str, timeout: float = 5.0) -> None:
        self.port = port
        self.expected_pin = expected_pin.lower()
        self.timeout = timeout
        self.raw: socket.socket | None = None
        self.sock: ssl.SSLSocket | None = None
        self.buf = b""
        self.tcp_ms = 0.0
        self.tls_ms = 0.0

    def connect(self) -> None:
        t0 = time.perf_counter()
        raw = socket.create_connection(("127.0.0.1", self.port), timeout=self.timeout)
        t1 = time.perf_counter()
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        sock = ctx.wrap_socket(raw, server_hostname="watchwatch.local")
        t2 = time.perf_counter()
        der = sock.getpeercert(binary_form=True)
        actual_pin = hashlib.sha256(der).hexdigest().lower()
        if actual_pin != self.expected_pin:
            sock.close()
            raise PermissionError(f"pin_mismatch expected={self.expected_pin[:8]} actual={actual_pin[:8]}")
        sock.settimeout(self.timeout)
        self.raw = raw
        self.sock = sock
        self.tcp_ms = (t1 - t0) * 1000.0
        self.tls_ms = (t2 - t1) * 1000.0

    def send_json(self, obj: dict[str, Any]) -> None:
        assert self.sock is not None
        self.sock.sendall((json.dumps(obj) + "\n").encode("utf-8"))

    def read_json(self, timeout: float | None = None, max_bytes: int = 262_144) -> tuple[dict[str, Any], int]:
        assert self.sock is not None
        if timeout is not None:
            self.sock.settimeout(timeout)
        while b"\n" not in self.buf:
            chunk = self.sock.recv(8192)
            if not chunk:
                raise EOFError("socket closed before newline")
            self.buf += chunk
            if len(self.buf) > max_bytes:
                raise OverflowError(f"frame exceeded {max_bytes}B")
        line, rest = self.buf.split(b"\n", 1)
        self.buf = rest
        return json.loads(line.decode("utf-8")), len(line)

    def read_until_type(self, want_type: str, deadline_sec: float = 10.0) -> tuple[dict[str, Any], int]:
        end = time.monotonic() + deadline_sec
        while time.monotonic() < end:
            rem = max(0.2, end - time.monotonic())
            msg, size = self.read_json(timeout=rem)
            if msg.get("type") == want_type:
                return msg, size
        raise TimeoutError(f"did not receive type={want_type} within {deadline_sec}s")

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            except Exception:
                pass
            self.sock = None
            self.raw = None

    def __enter__(self) -> "LineTLSClient":
        self.connect()
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()


def write_agents_file(path: pathlib.Path, agents: list[dict[str, Any]], frozen: bool = False) -> None:
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps({"frozen": frozen, "agents": agents}, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


def make_agent(aid: int, state: str = "running", source: str = "codex") -> dict[str, Any]:
    now_ms = int(time.time() * 1000)
    return {
        "id": aid,
        "source": source,
        "cwd_basename": f"svc-{aid & 0xFF:02x}",
        "label": f"{source}-{aid & 0xFFFF:04x}",
        "activity": {"state": state, **({"tool": {"kind": "edit"}} if state == "running" else {})},
        "state_since_ms": now_ms,
        "created_ms": now_ms - 60_000,
        "tool_calls": 5,
        "tokens": 2400,
    }


def log_case(name: str, passed: bool, summary: str) -> None:
    tag = "PASS" if passed else "FAIL"
    print(f"[{tag}] {name}: {summary}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Isolated T1 connectivity & protocol stress test for watchwatch-server")
    ap.add_argument("--server-bin", type=pathlib.Path, default=DEFAULT_SERVER_BIN)
    ap.add_argument("--report", type=pathlib.Path, default=DEFAULT_REPORT_PATH)
    ap.add_argument("--baseline-n", type=int, default=30)
    ap.add_argument("--failover-n", type=int, default=20)
    ap.add_argument("--concurrent", type=int, default=24)
    ap.add_argument("--storm-waves", type=int, default=6)
    ap.add_argument("--storm-batch", type=int, default=15)
    ap.add_argument("--restarts", type=int, default=10)
    ap.add_argument("--wrong-pin-n", type=int, default=20)
    ap.add_argument("--skip-half-open", action="store_true")
    ap.add_argument("--skip-freeze", action="store_true")
    args = ap.parse_args()

    if not args.server_bin.is_file():
        print(f"ERROR: server binary not found: {args.server_bin}", file=sys.stderr)
        return 2

    started_at = time.time()
    results: list[dict[str, Any]] = []
    any_fail = False

    with tempfile.TemporaryDirectory(prefix="ww-stress-") as tmp:
        tmp_dir = pathlib.Path(tmp)
        p12_path, p12_pw, real_pin = make_ephemeral_tls(tmp_dir)
        wrong_pin = "0" * 64
        agents_file = tmp_dir / "agents.json"
        write_agents_file(agents_file, [make_agent(0x1001, "running"), make_agent(0x1002, "requires_action", "claude-code")], frozen=False)

        main_port = pick_free_port()
        main_args = [
            "--tls-p12", str(p12_path), "--tls-password", p12_pw,
            "--session-id", "ww-stress-main",
            "--scenario", "file", "--agents-file", str(agents_file),
            "--coalesce", "1", "--heartbeat", "60",
        ]

        with ServerInstance(args.server_bin, main_port, main_args) as srv:
            m_initial = proc_metrics(srv.pid())
            # Warmup 1 connection to stabilize first-time TLS library caches
            with LineTLSClient(main_port, real_pin) as c:
                c.read_until_type("snapshot", 5.0)
            m_after_warmup = proc_metrics(srv.pid())

            # 1) Baseline TLS handshake + first snapshot
            tcp_samples, tls_samples, ff_samples, errs = [], [], [], 0
            max_frame_bytes = 0
            for _ in range(args.baseline_n):
                t0 = time.perf_counter()
                try:
                    with LineTLSClient(main_port, real_pin, timeout=5.0) as c:
                        snap, size = c.read_until_type("snapshot", 5.0)
                        assert snap["v"] == 2 and snap["session_id"] == "ww-stress-main"
                        tcp_samples.append(c.tcp_ms)
                        tls_samples.append(c.tls_ms)
                        ff_samples.append((time.perf_counter() - t0) * 1000.0)
                        max_frame_bytes = max(max_frame_bytes, size)
                except Exception:
                    errs += 1
            ok = errs == 0 and len(ff_samples) == args.baseline_n
            any_fail |= not ok
            rec = {
                "case": "baseline_tls_latency",
                "passed": ok,
                "errors": errs,
                "max_frame_bytes": max_frame_bytes,
                "tcp": stats_ms(tcp_samples),
                "tls": stats_ms(tls_samples),
                "first_frame": stats_ms(ff_samples),
            }
            results.append(rec)
            log_case(rec["case"], ok, f"n={rec['first_frame']['n']} errs={errs} tls_p50={rec['tls']['p50_ms']}ms tls_p95={rec['tls']['p95_ms']}ms ff_p50={rec['first_frame']['p50_ms']}ms ff_p95={rec['first_frame']['p95_ms']}ms")

            # 2) Dead-primary + wrong-pin TLS candidate failover (Happy Eyeballs +150ms model)
            dead_port = pick_closed_port()
            fo_samples, fo_errs = [], 0
            for _ in range(args.failover_n):
                t0 = time.perf_counter()
                winner_ms: list[float] = []
                done = threading.Event()

                def race_leg(port: int, pin: str, delay_s: float) -> None:
                    if delay_s > 0:
                        if done.wait(delay_s):
                            return
                    try:
                        with LineTLSClient(port, pin, timeout=3.0) as c:
                            snap, _ = c.read_until_type("snapshot", 3.0)
                            if snap.get("type") == "snapshot" and not done.is_set():
                                winner_ms.append((time.perf_counter() - t0) * 1000.0)
                                done.set()
                    except Exception:
                        pass

                # Dead primary at 0ms, wrong-pin live TLS at 150ms, real-pin live TLS at 300ms
                threads = [
                    threading.Thread(target=race_leg, args=(dead_port, real_pin, 0.0)),
                    threading.Thread(target=race_leg, args=(main_port, wrong_pin, 0.15)),
                    threading.Thread(target=race_leg, args=(main_port, real_pin, 0.30)),
                ]
                for th in threads:
                    th.start()
                if done.wait(4.0) and winner_ms:
                    fo_samples.append(winner_ms[0])
                else:
                    fo_errs += 1
                for th in threads:
                    th.join(timeout=3.0)
            ok = fo_errs == 0 and len(fo_samples) == args.failover_n
            any_fail |= not ok
            rec = {"case": "tls_dead_and_wrong_pin_failover", "passed": ok, "errors": fo_errs, "elapsed": stats_ms(fo_samples)}
            results.append(rec)
            log_case(rec["case"], ok, f"n={rec['elapsed']['n']} errs={fo_errs} p50={rec['elapsed']['p50_ms']}ms p95={rec['elapsed']['p95_ms']}ms max={rec['elapsed']['max_ms']}ms (includes 300ms stagger)")

            # 3) Concurrent TLS clients holding active hb=3 streams + ping/pong
            ready_barrier = threading.Barrier(args.concurrent + 1)
            peak_holder: dict[str, int | None] = {"rss_kb": None, "fd_count": None}

            def hold_client(idx: int) -> tuple[bool, float, str]:
                t0 = time.perf_counter()
                entered_barrier = False
                try:
                    with LineTLSClient(main_port, real_pin, timeout=10.0) as c:
                        c.send_json({"v": 2, "type": "resume", "client_name": f"stress-{idx}", "session_id": "ww-stress-main", "last_seq": 0, "heartbeat_sec": 3})
                        c.read_until_type("snapshot", 6.0)
                        ready_barrier.wait(timeout=8.0)
                        entered_barrier = True
                        ts = 500_000 + idx
                        c.send_json({"v": 2, "type": "ping", "ts_ms": ts})
                        pong, _ = c.read_until_type("pong", 4.0)
                        assert pong["ts_ms"] == ts
                        hb, _ = c.read_until_type("hb", 6.0)
                        assert hb["effective_hb_sec"] == 3
                        return True, (time.perf_counter() - t0) * 1000.0, ""
                except Exception as exc:
                    if not entered_barrier:
                        try:
                            ready_barrier.abort()
                        except Exception:
                            pass
                    return False, (time.perf_counter() - t0) * 1000.0, repr(exc)

            def sample_at_peak() -> None:
                try:
                    ready_barrier.wait(timeout=8.0)
                    peak_holder.update(proc_metrics(srv.pid()))
                except Exception:
                    peak_holder.update(proc_metrics(srv.pid()))

            sampler = threading.Thread(target=sample_at_peak, daemon=True)
            sampler.start()
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.concurrent) as ex:
                outs = list(ex.map(hold_client, range(args.concurrent)))
            sampler.join(timeout=3.0)
            conc_ok = [x[1] for x in outs if x[0]]
            conc_err = [x[2] for x in outs if not x[0]]
            m_peak = peak_holder
            ok = len(conc_err) == 0 and srv.is_alive()
            any_fail |= not ok
            rec = {
                "case": "concurrent_tls_clients",
                "passed": ok,
                "clients": args.concurrent,
                "succeeded": len(conc_ok),
                "errors": len(conc_err),
                "sample_errors": conc_err[:3],
                "elapsed": stats_ms(conc_ok),
                "peak_metrics": m_peak,
            }
            results.append(rec)
            log_case(rec["case"], ok, f"{len(conc_ok)}/{args.concurrent} ok p50={rec['elapsed']['p50_ms']}ms p95={rec['elapsed']['p95_ms']}ms live_peak_rss={m_peak['rss_kb']}KB live_peak_fd={m_peak['fd_count']}")

            # 4) Rapid connect/disconnect TLS handshake storm + unchanged-reconnect seq churn check
            with LineTLSClient(main_port, real_pin, timeout=5.0) as c:
                s0, _ = c.read_until_type("snapshot", 5.0)
                seq_before_storm = int(s0["seq"])
            storm_samples: list[float] = []
            storm_errs = 0
            wave_rss: list[int | None] = []
            for wave in range(args.storm_waves):
                def storm_one(i: int) -> tuple[bool, float]:
                    t0 = time.perf_counter()
                    try:
                        with LineTLSClient(main_port, real_pin, timeout=6.0) as c:
                            c.send_json({"v": 2, "type": "ping", "ts_ms": wave * 100 + i})
                            c.read_until_type("pong", 5.0)
                        return True, (time.perf_counter() - t0) * 1000.0
                    except Exception:
                        return False, 0.0

                with concurrent.futures.ThreadPoolExecutor(max_workers=args.storm_batch) as ex:
                    for good, ms in ex.map(storm_one, range(args.storm_batch)):
                        if good:
                            storm_samples.append(ms)
                        else:
                            storm_errs += 1
                wave_rss.append(proc_metrics(srv.pid())["rss_kb"])
            total_storm = args.storm_waves * args.storm_batch
            # Probe post-storm health & unchanged-data seq inflation
            post_ok = False
            seq_after_storm = seq_before_storm
            try:
                with LineTLSClient(main_port, real_pin, timeout=5.0) as c:
                    s1, _ = c.read_until_type("snapshot", 5.0)
                    seq_after_storm = int(s1["seq"])
                    c.send_json({"v": 2, "type": "ping", "ts_ms": 999111})
                    p, _ = c.read_until_type("pong", 4.0)
                    post_ok = (p["ts_ms"] == 999111)
            except Exception:
                post_ok = False
            seq_delta = seq_after_storm - seq_before_storm
            ok = storm_errs == 0 and post_ok and srv.is_alive()
            any_fail |= not ok
            rec = {
                "case": "handshake_disconnect_storm",
                "passed": ok,
                "total": total_storm,
                "succeeded": len(storm_samples),
                "errors": storm_errs,
                "post_storm_healthy": post_ok,
                "unchanged_seq_delta": seq_delta,
                "wave_rss_kb": wave_rss,
                "elapsed": stats_ms(storm_samples),
            }
            results.append(rec)
            log_case(rec["case"], ok, f"{len(storm_samples)}/{total_storm} ok errs={storm_errs} p50={rec['elapsed']['p50_ms']}ms p95={rec['elapsed']['p95_ms']}ms unchanged_seq_delta=+{seq_delta} wave_rss_kb={wave_rss}")

            # 5) Fragmented (byte-by-byte) & coalesced framing
            frag_ok = False
            frag_err = ""
            try:
                with LineTLSClient(main_port, real_pin, timeout=6.0) as c:
                    c.read_until_type("snapshot", 5.0)
                    # Split one ping into 1-3 byte chunks
                    p1 = (json.dumps({"v": 2, "type": "ping", "ts_ms": 1111}) + "\n").encode("utf-8")
                    assert c.sock is not None
                    pos = 0
                    rng = random.Random(42)
                    while pos < len(p1):
                        step = rng.randint(1, 3)
                        c.sock.sendall(p1[pos:pos + step])
                        time.sleep(0.004)
                        pos += step
                    # Coalesce 3 pings in a single sendall
                    burst = b"".join((json.dumps({"v": 2, "type": "ping", "ts_ms": 2000 + k}) + "\n").encode("utf-8") for k in range(3))
                    c.sock.sendall(burst)
                    got_ts = []
                    deadline = time.monotonic() + 6.0
                    while len(got_ts) < 4 and time.monotonic() < deadline:
                        msg, _ = c.read_json(timeout=2.0)
                        if msg.get("type") == "pong":
                            got_ts.append(msg["ts_ms"])
                    frag_ok = (got_ts == [1111, 2000, 2001, 2002])
                    if not frag_ok:
                        frag_err = f"got_ts={got_ts}"
            except Exception as exc:
                frag_err = repr(exc)
            any_fail |= not frag_ok
            rec = {"case": "fragmented_and_coalesced_frames", "passed": frag_ok, "error": frag_err}
            results.append(rec)
            log_case(rec["case"], frag_ok, frag_err or "byte-split ping + 3x coalesced pings echoed in order")

            # 6) Malformed JSON + >64KB no-newline frame OOM guard
            oom_ok = False
            oom_detail = ""
            try:
                with LineTLSClient(main_port, real_pin, timeout=6.0) as bystander, \
                     LineTLSClient(main_port, real_pin, timeout=6.0) as bad:
                    bystander.read_until_type("snapshot", 5.0)
                    bad.read_until_type("snapshot", 5.0)
                    assert bad.sock is not None
                    bad.sock.sendall(b"{broken-json\n")
                    bad.sock.sendall(b'{"v":99,"type":"unknown_xyz"}\n')
                    bad.sock.sendall(b'{"v":2,"type":"resume","client_name":"bad","last_seq":-5,"heartbeat_sec":999}\n')
                    bad.send_json({"v": 2, "type": "ping", "ts_ms": 3333})
                    p_bad, _ = bad.read_until_type("pong", 4.0)
                    assert p_bad["ts_ms"] == 3333

                    # Send 70KB without any newline -> server must drop `bad` socket only
                    bad.sock.sendall(b"A" * 70_000)
                    closed = False
                    deadline = time.monotonic() + 4.0
                    bad.sock.settimeout(1.0)
                    while time.monotonic() < deadline:
                        try:
                            chunk = bad.sock.recv(4096)
                            if chunk == b"":
                                closed = True
                                break
                        except (socket.timeout, ConnectionResetError, ssl.SSLEOFError, OSError):
                            closed = True
                            break
                    bystander.send_json({"v": 2, "type": "ping", "ts_ms": 4444})
                    p_ok, _ = bystander.read_until_type("pong", 4.0)
                    oom_ok = closed and p_ok["ts_ms"] == 4444 and srv.is_alive()
                    oom_detail = f"bad_closed={closed} bystander_alive={p_ok['ts_ms'] == 4444} srv_alive={srv.is_alive()}"
            except Exception as exc:
                oom_detail = repr(exc)
            any_fail |= not oom_ok
            rec = {"case": "malformed_and_oversized_64kb_guard", "passed": oom_ok, "detail": oom_detail}
            results.append(rec)
            log_case(rec["case"], oom_ok, oom_detail)

            # 7) Wrong TLS pin flood
            rejected_n = 0
            for _ in range(args.wrong_pin_n):
                try:
                    with LineTLSClient(main_port, wrong_pin, timeout=3.0) as c:
                        c.read_json(timeout=1.0)
                except PermissionError:
                    rejected_n += 1
            ok = rejected_n == args.wrong_pin_n and srv.is_alive()
            any_fail |= not ok
            rec = {"case": "wrong_pin_flood", "passed": ok, "rejected": rejected_n, "total": args.wrong_pin_n}
            results.append(rec)
            log_case(rec["case"], ok, f"{rejected_n}/{args.wrong_pin_n} rejected before app data")

            # 8) Half-open silent TCP handshake eviction (8s timeout + 1s ticker)
            if not args.skip_half_open:
                raw_socks: list[socket.socket] = []
                t_open = time.perf_counter()
                for _ in range(5):
                    s = socket.create_connection(("127.0.0.1", main_port), timeout=3.0)
                    s.settimeout(0.5)
                    raw_socks.append(s)
                # Server must stay responsive while 5 handshakes sit idle
                probe_ok = False
                with LineTLSClient(main_port, real_pin, timeout=4.0) as c:
                    c.send_json({"v": 2, "type": "ping", "ts_ms": 5555})
                    p, _ = c.read_until_type("pong", 3.0)
                    probe_ok = (p["ts_ms"] == 5555)
                evicted_times: list[float] = []
                pending = list(raw_socks)
                deadline = time.monotonic() + 13.0
                while pending and time.monotonic() < deadline:
                    next_pending = []
                    for s in pending:
                        try:
                            data = s.recv(64)
                            if data == b"":
                                evicted_times.append((time.perf_counter() - t_open) * 1000.0)
                                s.close()
                            else:
                                next_pending.append(s)
                        except socket.timeout:
                            next_pending.append(s)
                        except OSError:
                            evicted_times.append((time.perf_counter() - t_open) * 1000.0)
                            s.close()
                    pending = next_pending
                    if pending:
                        time.sleep(0.25)
                for s in pending:
                    s.close()
                ok = len(evicted_times) == 5 and probe_ok and srv.is_alive()
                any_fail |= not ok
                rec = {
                    "case": "half_open_handshake_eviction",
                    "passed": ok,
                    "evicted": len(evicted_times),
                    "total": 5,
                    "normal_client_ok_during_stall": probe_ok,
                    "evict_elapsed": stats_ms(evicted_times),
                }
                results.append(rec)
                log_case(rec["case"], ok, f"evicted={len(evicted_times)}/5 probe_ok={probe_ok} p50={rec['evict_elapsed']['p50_ms']}ms max={rec['evict_elapsed']['max_ms']}ms")

            # 9) Burst file-backed agent churn (10 rapid atomic updates -> 12 agents)
            burst_ok = False
            burst_detail = ""
            try:
                with LineTLSClient(main_port, real_pin, timeout=8.0) as c:
                    c.send_json({"v": 2, "type": "resume", "client_name": "burst", "session_id": "ww-stress-main", "last_seq": 0, "heartbeat_sec": 3})
                    first_snap, _ = c.read_until_type("snapshot", 5.0)
                    start_seq = first_snap["seq"]
                    for step in range(1, 11):
                        count = 2 + step
                        agents = [make_agent(0x2000 + j, ["running", "requires_action", "idle"][(j + step) % 3], ["codex", "claude-code", "antigravity"][j % 3]) for j in range(count)]
                        write_agents_file(agents_file, agents, frozen=False)
                        time.sleep(0.12)
                    latest_snap = first_snap
                    max_b = 0
                    deadline = time.monotonic() + 5.0
                    while time.monotonic() < deadline:
                        try:
                            msg, sz = c.read_json(timeout=min(1.0, max(0.2, deadline - time.monotonic())))
                            if msg.get("type") == "snapshot":
                                max_b = max(max_b, sz)
                                if msg["seq"] >= latest_snap["seq"]:
                                    latest_snap = msg
                                if len(latest_snap["agents"]) == 12:
                                    break
                        except socket.timeout:
                            continue
                    burst_latency_s = round(time.monotonic() - (deadline - 5.0), 2)
                    burst_ok = (latest_snap["seq"] > start_seq and len(latest_snap["agents"]) == 12 and max_b < 65_536 and latest_snap.get("scan_ok") is True)
                    burst_detail = f"seq {start_seq}->{latest_snap['seq']} agents={len(latest_snap['agents'])} max_bytes={max_b} wait={burst_latency_s}s scan_ok={latest_snap.get('scan_ok')}"
            except Exception as exc:
                burst_detail = repr(exc)
            any_fail |= not burst_ok
            rec = {"case": "burst_agent_churn", "passed": burst_ok, "detail": burst_detail}
            results.append(rec)
            log_case(rec["case"], burst_ok, burst_detail)

            # 10) Scan freeze (scan_ok=false) -> recovery (scan_ok=true)
            if not args.skip_freeze:
                freeze_ok = False
                freeze_detail = ""
                try:
                    with LineTLSClient(main_port, real_pin, timeout=6.0) as c:
                        c.send_json({"v": 2, "type": "resume", "client_name": "freeze-probe", "session_id": "ww-stress-main", "last_seq": 0, "heartbeat_sec": 3})
                        c.read_until_type("snapshot", 5.0)
                        agents12 = [make_agent(0x3000 + j, "running", "codex") for j in range(12)]
                        write_agents_file(agents_file, agents12, frozen=True)
                        saw_false = None
                        t_frz = time.monotonic()
                        while time.monotonic() - t_frz < 16.0:
                            msg, _ = c.read_json(timeout=5.0)
                            if msg.get("scan_ok") is False:
                                saw_false = (round(time.monotonic() - t_frz, 2), msg.get("type"), msg.get("last_scan_age_sec"))
                                break
                        write_agents_file(agents_file, agents12, frozen=False)
                        saw_true = None
                        t_rec = time.monotonic()
                        while time.monotonic() - t_rec < 8.0:
                            msg, _ = c.read_json(timeout=5.0)
                            if msg.get("scan_ok") is True and (msg.get("last_scan_age_sec") or 0) <= 2:
                                saw_true = (round(time.monotonic() - t_rec, 2), msg.get("type"), msg.get("last_scan_age_sec"))
                                break
                        freeze_ok = (saw_false is not None and saw_true is not None)
                        freeze_detail = f"saw_false={saw_false} saw_true={saw_true}"
                except Exception as exc:
                    freeze_detail = repr(exc)
                any_fail |= not freeze_ok
                rec = {"case": "scan_freeze_and_recovery", "passed": freeze_ok, "detail": freeze_detail}
                results.append(rec)
                log_case(rec["case"], freeze_ok, freeze_detail)

            # Give OS/NWListener a short beat to finish closing sockets before reading final metrics
            time.sleep(0.5)
            m_final = proc_metrics(srv.pid())
            rss_delta = (m_final["rss_kb"] - m_after_warmup["rss_kb"]) if (m_final["rss_kb"] is not None and m_after_warmup["rss_kb"] is not None) else None
            fd_delta = (m_final["fd_count"] - m_after_warmup["fd_count"]) if (m_final["fd_count"] is not None and m_after_warmup["fd_count"] is not None) else None
            drift_rec = {
                "case": "resource_drift_probe",
                "passed": (fd_delta is None or fd_delta <= 4),
                "initial": m_initial,
                "after_warmup": m_after_warmup,
                "peak": m_peak,
                "final": m_final,
                "rss_delta_kb": rss_delta,
                "fd_delta": fd_delta,
            }
            any_fail |= not drift_rec["passed"]
            results.append(drift_rec)
            log_case(drift_rec["case"], drift_rec["passed"], f"rss {m_after_warmup['rss_kb']}->{m_final['rss_kb']}KB (delta={rss_delta}) fd {m_after_warmup['fd_count']}->{m_final['fd_count']} (delta={fd_delta})")

        # 11) 10x consecutive server restarts (5 with --seq-file, 5 without -> resume fast-forward)
        seq_file = tmp_dir / "server-seq.json"
        last_seq = 0
        restart_errs = 0
        restart_ms: list[float] = []
        for idx in range(1, args.restarts + 1):
            r_port = pick_free_port()
            r_args = [
                "--tls-p12", str(p12_path), "--tls-password", p12_pw,
                "--session-id", "ww-stress-restart",
                "--scenario", "demo", "--coalesce", "1", "--heartbeat", "60",
            ]
            if idx <= max(1, args.restarts // 2):
                r_args += ["--seq-file", str(seq_file)]
            try:
                with ServerInstance(args.server_bin, r_port, r_args):
                    t0 = time.perf_counter()
                    with LineTLSClient(r_port, real_pin, timeout=5.0) as c:
                        initial, _ = c.read_until_type("snapshot", 5.0)
                        c.send_json({"v": 2, "type": "resume", "client_name": "restart-stress", "session_id": "ww-stress-restart", "last_seq": last_seq})
                        if initial["seq"] > last_seq:
                            nxt = initial
                        else:
                            nxt, _ = c.read_until_type("snapshot", 5.0)
                        assert nxt["session_id"] == "ww-stress-restart"
                        assert nxt["seq"] > last_seq, f"stalled at seq={nxt['seq']} <= {last_seq}"
                        last_seq = nxt["seq"]
                        restart_ms.append((time.perf_counter() - t0) * 1000.0)
            except Exception as exc:
                restart_errs += 1
                print(f"  restart #{idx} err: {exc}", flush=True)
        ok = restart_errs == 0
        any_fail |= not ok
        rec = {"case": "server_restart_continuity", "passed": ok, "restarts": args.restarts, "errors": restart_errs, "final_seq": last_seq, "elapsed": stats_ms(restart_ms)}
        results.append(rec)
        log_case(rec["case"], ok, f"{args.restarts - restart_errs}/{args.restarts} ok final_seq={last_seq} p50={rec['elapsed']['p50_ms']}ms p95={rec['elapsed']['p95_ms']}ms")

        # 12) Fault-injected disconnect-after-1 across 5 sequential resume cycles
        fi_port = pick_free_port()
        fi_args = [
            "--tls-p12", str(p12_path), "--tls-password", p12_pw,
            "--session-id", "ww-stress-drop",
            "--scenario", "demo", "--coalesce", "1", "--heartbeat", "60",
            "--inject-disconnect-after", "1",
        ]
        fi_last_seq = 0
        fi_ok_n = 0
        fi_errs = 0
        fi_err_samples: list[str] = []
        with ServerInstance(args.server_bin, fi_port, fi_args):
            for cyc in range(1, 11):
                try:
                    with LineTLSClient(fi_port, real_pin, timeout=5.0) as c:
                        c.send_json({"v": 2, "type": "resume", "client_name": "drop-probe", "session_id": "ww-stress-drop" if fi_last_seq else None, "last_seq": fi_last_seq})
                        snap, _ = c.read_until_type("snapshot", 5.0)
                        assert snap["session_id"] == "ww-stress-drop"
                        assert snap["seq"] >= fi_last_seq
                        fi_last_seq = snap["seq"]
                        assert c.sock is not None
                        c.sock.settimeout(3.0)
                        tail = c.sock.recv(4096)
                        assert tail == b"", f"cycle={cyc}: expected EOF after disconnect, got extra frame ({len(tail)}B)"
                        fi_ok_n += 1
                except Exception as exc:
                    fi_errs += 1
                    fi_err_samples.append(str(exc))
        ok = fi_errs == 0 and fi_ok_n == 10
        any_fail |= not ok
        rec = {"case": "fault_disconnect_after_1_cycles", "passed": ok, "succeeded": fi_ok_n, "errors": fi_errs, "final_seq": fi_last_seq, "sample_errors": fi_err_samples[:3]}
        results.append(rec)
        log_case(rec["case"], ok, f"{fi_ok_n}/10 cycles recovered with EOF & session continuity (final_seq={fi_last_seq}) errs={fi_err_samples[:2]}")

        # 13) Regression: reconnect during coalesce window after X->Y state change must NOT share seq with X
        cw_port = pick_free_port()
        cw_file = tmp_dir / "coalesce-agents.json"
        write_agents_file(cw_file, [make_agent(0x4001, "running", "codex")], frozen=False)
        cw_args = [
            "--tls-p12", str(p12_path), "--tls-password", p12_pw,
            "--session-id", "ww-stress-coalesce",
            "--scenario", "file", "--agents-file", str(cw_file),
            "--coalesce", "8", "--heartbeat", "60",
        ]
        cw_ok = False
        cw_detail = ""
        with ServerInstance(args.server_bin, cw_port, cw_args):
            try:
                with LineTLSClient(cw_port, real_pin, timeout=5.0) as a:
                    sa, _ = a.read_until_type("snapshot", 5.0)
                    state_a = (sa["seq"], len(sa["agents"]))
                    # Mutate X (1 agent) -> Y (2 agents) well inside coalesce=8s
                    write_agents_file(cw_file, [make_agent(0x4001, "running", "codex"), make_agent(0x4002, "requires_action", "claude-code")], frozen=False)
                    with LineTLSClient(cw_port, real_pin, timeout=5.0) as b:
                        sb, _ = b.read_until_type("snapshot", 5.0)
                        state_b = (sb["seq"], len(sb["agents"]))
                    # If B received Y (2 agents), seq MUST have advanced past A's seq AND A must also receive Y at that seq
                    if state_b[1] != state_a[1]:
                        sa2, _ = a.read_until_type("snapshot", 3.0)
                        state_a2 = (sa2["seq"], len(sa2["agents"]))
                        cw_ok = (state_b[0] > state_a[0]) and (state_a2 == state_b)
                        cw_detail = f"A={state_a} B={state_b} A_upd={state_a2}"
                    else:
                        cw_ok = (state_b[0] == state_a[0])
                        cw_detail = f"unchanged A={state_a} B={state_b}"
            except Exception as exc:
                cw_detail = repr(exc)
        any_fail |= not cw_ok
        rec = {"case": "coalesce_window_reconnect_seq_consistency", "passed": cw_ok, "detail": cw_detail}
        results.append(rec)
        log_case(rec["case"], cw_ok, cw_detail)

    report = {
        "layer": "T1_mac_isolated_loopback_tls",
        "overall_t1": "fail" if any_fail else "pass",
        "duration_sec": round(time.time() - started_at, 2),
        "server_bin": str(args.server_bin),
        "results": results,
    }
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"\nT1_OVERALL={report['overall_t1'].upper()} duration={report['duration_sec']}s report={args.report}")
    return 1 if any_fail else 0


if __name__ == "__main__":
    raise SystemExit(main())
