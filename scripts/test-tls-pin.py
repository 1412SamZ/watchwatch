#!/usr/bin/env python3
"""
Real self-signed TLS certificate pinning E2E test against watchwatch-server --tls-p12.
  1. Generates a temporary self-signed RSA cert + PKCS#12 identity in a temp directory.
  2. Computes leaf DER SHA-256 fingerprint (same algorithm as iOS RelayService SecCertificateCopyData + SHA256).
  3. Starts watchwatch-server --tls-p12 on 127.0.0.1:47898.
  4. Verifies matching pin succeeds and receives a valid v2 snapshot JSON line.
  5. Verifies wrong pin is rejected before any application data is accepted.
"""
import hashlib
import json
import pathlib
import socket
import ssl
import subprocess
import tempfile
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def run_openssl(args):
    subprocess.run(["openssl", *args], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def connect_with_pin(port: int, expected_pin_hex: str) -> dict:
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # Custom leaf SHA-256 pinning performed explicitly below
    with socket.create_connection(("127.0.0.1", port), timeout=5) as raw:
        with ctx.wrap_socket(raw, server_hostname="watchwatch.local") as tls_sock:
            leaf_der = tls_sock.getpeercert(binary_form=True)
            actual_pin = hashlib.sha256(leaf_der).hexdigest().lower()
            if actual_pin != expected_pin_hex.lower():
                raise PermissionError(f"TLS pin mismatch: expected={expected_pin_hex[:12]}... actual={actual_pin[:12]}...")
            tls_sock.settimeout(5)
            buf = b""
            while b"\n" not in buf:
                chunk = tls_sock.recv(4096)
                if not chunk:
                    raise RuntimeError("TLS socket closed before snapshot line")
                buf += chunk
            return json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))


def main():
    server_bin = REPO_ROOT / ".build" / "release" / "watchwatch-server"
    if not server_bin.is_file():
        raise SystemExit("ERROR: watchwatch-server release binary not found. Run swift build -c release first.")

    with tempfile.TemporaryDirectory(prefix="ww-tls-test-") as tmp:
        tmp_dir = pathlib.Path(tmp)
        key_path = tmp_dir / "server.key"
        cert_path = tmp_dir / "server.crt"
        p12_path = tmp_dir / "server.p12"
        password = "ww-ephemeral-test-pw"

        run_openssl([
            "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", str(key_path),
            "-out", str(cert_path),
            "-days", "1", "-nodes",
            "-subj", "/CN=watchwatch.local",
        ])
        run_openssl([
            "pkcs12", "-export",
            "-inkey", str(key_path),
            "-in", str(cert_path),
            "-out", str(p12_path),
            "-passout", f"pass:{password}",
        ])
        der_bytes = subprocess.check_output(["openssl", "x509", "-in", str(cert_path), "-outform", "DER"])
        real_pin = hashlib.sha256(der_bytes).hexdigest().lower()
        print(f"Generated ephemeral self-signed TLS identity (pin={real_pin[:16]}...)")

        port = 47898
        proc = subprocess.Popen(
            [
                str(server_bin),
                "--loopback", "--no-bonjour",
                "--port", str(port),
                "--tls-p12", str(p12_path),
                "--tls-password", password,
                "--session-id", "ww-tls-e2e",
                "--scenario", "demo",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.time() + 8
            ready = False
            while time.time() < deadline:
                line = proc.stdout.readline()
                if "READY [TLS]" in line:
                    ready = True
                    break
            if not ready:
                err = proc.stderr.read()
                raise RuntimeError(f"TLS server failed to become ready. stderr={err}")

            # 1) Correct pin -> PASS
            snap = connect_with_pin(port, real_pin)
            assert snap["v"] == 2
            assert snap["session_id"] == "ww-tls-e2e"
            assert len(snap["agents"]) > 0
            print(f"PASS (TLS matching pin): received v2 snapshot seq={snap['seq']} agents={len(snap['agents'])}.")

            # 2) Wrong pin -> MUST REJECT
            wrong_pin = "0" * 64
            rejected = False
            try:
                _ = connect_with_pin(port, wrong_pin)
            except PermissionError as exc:
                rejected = True
                print(f"PASS (TLS wrong pin rejected): {exc}")
            if not rejected:
                raise SystemExit("FAIL: wrong TLS pin was NOT rejected!")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()

    print("ALL REAL TLS CERTIFICATE PINNING CHECKS PASSED.")


if __name__ == "__main__":
    main()
