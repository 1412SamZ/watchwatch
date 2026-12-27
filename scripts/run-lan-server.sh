#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER_BIN="${WW_SERVER_BIN:-${REPO_ROOT}/.build/release/watchwatch-server}"

PORT=47821
SESSION_ID="ww-local-mac-01"
SCENARIO="local"
COALESCE=2
HEARTBEAT=60
LOCAL_HOURS=24
LOCAL_ACTIVE_SEC=180
TLS_DIR="${WW_TLS_DIR:-$HOME/.watchwatch/tls}"
ROTATE_CERT=0
OVERRIDE_IP=""
EXTRA_HOSTS=()
NO_BONJOUR=0
PRINT_ONLY=0

usage() {
  cat <<'EOF'
Usage: scripts/run-lan-server.sh [options]

Auto-detects this Mac's LAN IP, generates (or reuses) a local self-signed TLS
PKCS#12 identity outside the repo, prints the SHA-256 certificate pin to paste
into the WatchWatch iPhone relay app, and starts watchwatch-server on LAN.

Options:
  --scenario <local|demo|quiet|busy>  Agent source (default: local)
  --port <u16>                        Listen port (default: 47821)
  --session-id <str>                  Logical session ID (default: ww-local-mac-01)
  --coalesce <sec>                    Dirty merge window (default: 5)
  --heartbeat <sec>                   Sparse heartbeat interval (default: 60)
  --local-hours <num>                 Lookback window for local scenario (default: 24)
  --local-active-sec <sec>            Active timeout for local scenario (default: 180)
  --tls-dir <path>                    Cert storage dir (default: ~/.watchwatch/tls)
  --rotate-cert                       Force regenerate self-signed TLS cert & pin
  --ip <ipv4>                         Override auto-detected primary LAN IP
  --extra-host <host>                 Add extra fallback host (repeatable, e.g. Tailscale IP/DNS)
  --no-bonjour                        Disable DNS-SD (_watchwatch._tcp) broadcast
  --print-only                        Prepare cert & print pairing info without starting server
  -h, --help                          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="${2:?missing value for --scenario}"; shift 2 ;;
    --port) PORT="${2:?missing value for --port}"; shift 2 ;;
    --session-id) SESSION_ID="${2:?missing value for --session-id}"; shift 2 ;;
    --coalesce) COALESCE="${2:?missing value for --coalesce}"; shift 2 ;;
    --heartbeat) HEARTBEAT="${2:?missing value for --heartbeat}"; shift 2 ;;
    --local-hours) LOCAL_HOURS="${2:?missing value for --local-hours}"; shift 2 ;;
    --local-active-sec) LOCAL_ACTIVE_SEC="${2:?missing value for --local-active-sec}"; shift 2 ;;
    --tls-dir) TLS_DIR="${2:?missing value for --tls-dir}"; shift 2 ;;
    --rotate-cert) ROTATE_CERT=1; shift ;;
    --ip) OVERRIDE_IP="${2:?missing value for --ip}"; shift 2 ;;
    --extra-host) EXTRA_HOSTS+=("${2:?missing value for --extra-host}"); shift 2 ;;
    --no-bonjour) NO_BONJOUR=1; shift ;;
    --print-only) PRINT_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

detect_lan_ip() {
  if [[ -n "$OVERRIDE_IP" ]]; then
    echo "$OVERRIDE_IP"
    return 0
  fi
  local iface ip
  iface="$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}' || true)"
  for cand in ${iface:+"$iface"} en0 en1 en2 en3; do
    ip="$(ipconfig getifaddr "$cand" 2>/dev/null || true)"
    if [[ -n "$ip" ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

LAN_IP="$(detect_lan_ip || true)"

# Auto-detect secondary channels: USB link-local (169.254.x.x on en*) + Tailscale IPv4.
CANDIDATE_HOSTS=()
add_host() {
  local h="${1:-}"
  [[ -n "$h" ]] || return 0
  for existing in "${CANDIDATE_HOSTS[@]:-}"; do
    [[ "$existing" == "$h" ]] && return 0
  done
  CANDIDATE_HOSTS+=("$h")
}

add_host "$LAN_IP"

for iface in $(ifconfig -l 2>/dev/null || true); do
  [[ "$iface" == en* ]] || continue
  ip="$(ipconfig getifaddr "$iface" 2>/dev/null || true)"
  if [[ "$ip" == 169.254.* ]]; then
    add_host "$ip"
  fi
done

if command -v tailscale >/dev/null 2>&1; then
  TS_IP="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  add_host "$TS_IP"
fi

if [[ "${#EXTRA_HOSTS[@]}" -gt 0 ]]; then
  for eh in "${EXTRA_HOSTS[@]}"; do
    add_host "$eh"
  done
fi

if [[ "${#CANDIDATE_HOSTS[@]}" -eq 0 ]]; then
  echo "ERROR: could not detect any LAN/USB/Tailscale IPv4 address. Pass --ip <地址> manually." >&2
  exit 1
fi

LAN_IP="${CANDIDATE_HOSTS[0]}"
HOSTS_CSV="$(IFS=,; echo "${CANDIDATE_HOSTS[*]}")"
BACKUP_HOSTS_DESC="无（插 USB 线或装 Tailscale 后会自动带入）"
if [[ "${#CANDIDATE_HOSTS[@]}" -gt 1 ]]; then
  BACKUP_HOSTS_DESC="${CANDIDATE_HOSTS[*]:1}"
fi

command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl is required." >&2; exit 1; }

umask 077
mkdir -p "$TLS_DIR"
chmod 700 "$TLS_DIR"

KEY_PATH="${TLS_DIR}/server.key"
CERT_PATH="${TLS_DIR}/server.crt"
P12_PATH="${TLS_DIR}/server.p12"
PASS_PATH="${TLS_DIR}/server.pass"

NEED_GEN=0
if [[ "$ROTATE_CERT" -eq 1 ]]; then
  NEED_GEN=1
elif [[ ! -s "$KEY_PATH" || ! -s "$CERT_PATH" || ! -s "$P12_PATH" || ! -s "$PASS_PATH" ]]; then
  NEED_GEN=1
elif ! openssl x509 -in "$CERT_PATH" -checkend 86400 >/dev/null 2>&1; then
  echo "INFO: existing TLS cert expired or expiring within 24h; regenerating."
  NEED_GEN=1
fi

if [[ "$NEED_GEN" -eq 1 ]]; then
  openssl rand -hex 24 > "$PASS_PATH"
  TLS_PW="$(cat "$PASS_PATH")"
  openssl req -x509 -newkey rsa:2048 \
    -keyout "$KEY_PATH" \
    -out "$CERT_PATH" \
    -days 365 -nodes \
    -subj "/CN=watchwatch.local" \
    -addext "subjectAltName=IP:${LAN_IP},DNS:watchwatch.local" \
    >/dev/null 2>&1
  openssl pkcs12 -export \
    -inkey "$KEY_PATH" \
    -in "$CERT_PATH" \
    -out "$P12_PATH" \
    -passout "file:${PASS_PATH}" \
    >/dev/null 2>&1
  chmod 600 "$KEY_PATH" "$CERT_PATH" "$P12_PATH" "$PASS_PATH"
  CERT_STATUS="已新生成（365 天有效）"
else
  TLS_PW="$(cat "$PASS_PATH")"
  CERT_STATUS="已复用（指纹不变，无需重配）"
fi

FINGERPRINT="$(openssl x509 -in "$CERT_PATH" -outform DER | openssl dgst -sha256 | awk '{print tolower($NF)}')"
EXPIRES_AT="$(openssl x509 -in "$CERT_PATH" -noout -enddate | sed 's/^notAfter=//')"

PAIR_URL="watchwatch://pair?host=${LAN_IP}&hosts=${HOSTS_CSV}&port=${PORT}&tls=1&pin=${FINGERPRINT}"
QR_PNG="${TLS_DIR}/pairing-qr.png"

render_qr() {
  local payload="$1"
  local out_png="$2"
  command -v swift >/dev/null 2>&1 || return 1
  WW_QR_PAYLOAD="$payload" WW_QR_OUT="$out_png" swift - <<'SWIFT'
import AppKit
import CoreImage
import Foundation

let payload = ProcessInfo.processInfo.environment["WW_QR_PAYLOAD"] ?? ""
let outPath = ProcessInfo.processInfo.environment["WW_QR_OUT"] ?? ""
guard let data = payload.data(using: .utf8),
      let filter = CIFilter(name: "CIQRCodeGenerator") else {
    exit(1)
}
filter.setValue(data, forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
guard let img = filter.outputImage else { exit(1) }

// Save crisp 512px PNG for iPhone Camera scanning
let scale = max(8.0, floor(512.0 / max(img.extent.width, img.extent.height)))
let scaled = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
let ctx = CIContext(options: nil)
if let cg = ctx.createCGImage(scaled, from: scaled.extent) {
    let pad = 32
    let size = NSSize(width: cg.width + pad * 2, height: cg.height + pad * 2)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    NSGraphicsContext.current?.cgContext.interpolationQuality = .none
    NSGraphicsContext.current?.cgContext.draw(cg, in: CGRect(x: pad, y: pad, width: cg.width, height: cg.height))
    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: outPath))
    }
}

// Also render compact half-block ASCII QR to terminal
guard let raw = ctx.createCGImage(img, from: img.extent),
      let dp = raw.dataProvider?.data,
      let ptr = CFDataGetBytePtr(dp) else { exit(0) }
let w = raw.width, h = raw.height, bpr = raw.bytesPerRow, bpp = raw.bitsPerPixel / 8
func isDark(_ x: Int, _ y: Int) -> Bool {
    if x < 0 || y < 0 || x >= w || y >= h { return false }
    return ptr[y * bpr + x * bpp] < 128
}
var y = -2
while y < h + 2 {
    var line = ""
    for x in -2..<(w + 2) {
        let top = isDark(x, y)
        let bot = isDark(x, y + 1)
        if top && bot { line += " " }
        else if top && !bot { line += "▄" }
        else if !top && bot { line += "▀" }
        else { line += "█" }
    }
    print(line)
    y += 2
}
SWIFT
}

if [[ ! -x "$SERVER_BIN" && "$PRINT_ONLY" -eq 0 ]]; then
  echo "INFO: building watchwatch-server (release)..."
  (cd "$REPO_ROOT" && swift build -c release --product watchwatch-server)
fi

SEQ_PATH="${TLS_DIR}/server-seq.json"
CMD=(
  "$SERVER_BIN"
  --lan
  --port "$PORT"
  --session-id "$SESSION_ID"
  --scenario "$SCENARIO"
  --coalesce "$COALESCE"
  --heartbeat "$HEARTBEAT"
  --local-hours "$LOCAL_HOURS"
  --local-active-sec "$LOCAL_ACTIVE_SEC"
  --tls-p12 "$P12_PATH"
  --tls-password "$TLS_PW"
  --seq-file "$SEQ_PATH"
)
if [[ "$NO_BONJOUR" -eq 1 ]]; then
  CMD+=(--no-bonjour)
fi

cat <<EOF
============================================================
WatchWatch 局域网 TLS 配对信息（iPhone 系统相机扫码即可）
------------------------------------------------------------
  配对链接:            ${PAIR_URL}
  主地址:              ${LAN_IP}
  备用自动切换地址:    ${BACKUP_HOSTS_DESC}
  端口:                ${PORT}
  LAN TLS 证书固定:    开启
  证书 SHA-256 指纹:   ${FINGERPRINT}
------------------------------------------------------------
  二维码图片:          ${QR_PNG}
  证书目录:            ${TLS_DIR} (${CERT_STATUS})
  证书有效期至:        ${EXPIRES_AT}
  数据源 / 会话ID:     ${SCENARIO} / ${SESSION_ID}
  Bonjour 广播:        $( [[ "$NO_BONJOUR" -eq 1 ]] && echo "关闭" || echo "_watchwatch._tcp" )
  提示: 若 iPhone 连不上，请确认同一局域网并放行 macOS 防火墙入站。
  注意: Apple Watch 端零密钥，只需在 iPhone 上扫一次二维码。
============================================================
EOF

if render_qr "$PAIR_URL" "$QR_PNG"; then
  chmod 600 "$QR_PNG" 2>/dev/null || true
else
  echo "(WARN: 未能渲染二维码，请使用上方配对链接)"
fi

if [[ "$PRINT_ONLY" -eq 1 ]]; then
  echo "[print-only] 已跳过启动服务；实际启动命令："
  echo "  ${SERVER_BIN} --lan --port ${PORT} --session-id ${SESSION_ID} --scenario ${SCENARIO} --coalesce ${COALESCE} --heartbeat ${HEARTBEAT} --local-hours ${LOCAL_HOURS} --local-active-sec ${LOCAL_ACTIVE_SEC} --tls-p12 ${P12_PATH} --tls-password <redacted>$( [[ "$NO_BONJOUR" -eq 1 ]] && echo " --no-bonjour" || true )"
  exit 0
fi

exec "${CMD[@]}"
