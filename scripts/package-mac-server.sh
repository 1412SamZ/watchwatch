#!/usr/bin/env bash
set -euo pipefail

# Packages the standalone macOS WatchWatch companion server tarball for external TestFlight testers.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-1.0.0}"
OUT_DIR="${REPO_ROOT}/.test-artifacts"
STAGE="${OUT_DIR}/WatchWatch-Mac-Server-${VERSION}"
TARBALL="${OUT_DIR}/WatchWatch-Mac-Server-${VERSION}.tar.gz"

if [[ ! -x "${REPO_ROOT}/.build/release/watchwatch-server" ]]; then
  echo "INFO: building watchwatch-server (release)..."
  (cd "$REPO_ROOT" && swift build -c release --product watchwatch-server)
fi

rm -rf "$STAGE" "$TARBALL"
mkdir -p "$STAGE"
cp "${REPO_ROOT}/.build/release/watchwatch-server" "$STAGE/watchwatch-server"
cp "${REPO_ROOT}/scripts/run-lan-server.sh" "$STAGE/run-lan-server.sh"
chmod +x "$STAGE/watchwatch-server" "$STAGE/run-lan-server.sh"

cat > "$STAGE/start.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export WW_SERVER_BIN="${DIR}/watchwatch-server"
exec "${DIR}/run-lan-server.sh" --scenario local "$@"
EOF
chmod +x "$STAGE/start.sh"

cat > "$STAGE/README.txt" <<'EOF'
WatchWatch Mac 配套服务启动说明
==============================
1. 终端运行：./start.sh
   （若首次提示无法验证开发者，请先运行：xattr -dr com.apple.quarantine .）
2. 确保 Mac 与 iPhone 在同一局域网，用 iPhone 系统相机扫描终端打印的二维码即可完成配对。
3. Apple Watch 端零密钥，配对完成后抬腕即可看到像素办公室。
4. 仅需 macOS 14+ 与 openssl（系统自带）；证书与配对序号保存在 ~/.watchwatch/tls/。
5. 上游像素资产致谢：Pixtuoid (MIT License)。
EOF

tar -C "$OUT_DIR" -czf "$TARBALL" "WatchWatch-Mac-Server-${VERSION}"
rm -rf "$STAGE"
echo "PACKAGED=${TARBALL}"
ls -lh "$TARBALL"
