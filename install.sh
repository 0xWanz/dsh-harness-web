#!/usr/bin/env bash
#
# DSH Harness Web — Auto Installer untuk VPS baru (Ubuntu/Debian)
# =================================================================
# Cara pakai:
#   sudo bash install.sh                      # host otomatis dideteksi
#   sudo bash install.sh --host 1.2.3.4       # bind ke IP tertentu
#   sudo bash install.sh --port 57549         # ganti port
#   sudo bash install.sh --dir /opt/dsh-web   # direktori instalasi
#
# Setelah selesai, buka URL yang dicetak di akhir (atau jalankan `dsh-url`).
set -euo pipefail

# ── default ────────────────────────────────────────────────────────
INSTALL_DIR="${DSH_INSTALL_DIR:-/root/dsh-web}"
BIND_HOST="${DSH_BIND_HOST:-}"
BIND_PORT="${DSH_BIND_PORT:-57549}"
PNPM_VERSION="10.33.0"
NODE_MAJOR="22"

# ── parse args ─────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) BIND_HOST="$2"; shift 2 ;;
    --port) BIND_PORT="$2"; shift 2 ;;
    --dir)  INSTALL_DIR="$2"; shift 2 ;;
    *) echo "❌ Argumen tidak dikenal: $1"; exit 1 ;;
  esac
done

log()  { echo -e "\033[1;36m[DSH]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }
fail() { echo -e "\033[1;31m[✗]\033[0m $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || fail "Jalankan sebagai root: sudo bash install.sh"

# ── deteksi host ───────────────────────────────────────────────────
detect_host() {
  # 1) Tailscale IP kalau ada (paling aman — tidak terekspos publik)
  local ts
  ts=$(ip -4 addr show tailscale0 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
  [[ -n "$ts" ]] && { echo "$ts"; return; }
  # 2) IP default route
  local ip
  ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
  [[ -n "$ip" ]] && { echo "$ip"; return; }
  # 3) IP eth0
  ip=$(ip -4 addr show eth0 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1)
  [[ -n "$ip" ]] && { echo "$ip"; return; }
  fail "Tidak bisa mendeteksi IP host. Pakai --host <IP>"
}

if [[ -z "$BIND_HOST" ]]; then
  BIND_HOST=$(detect_host)
  log "Host otomatis terdeteksi: $BIND_HOST"
else
  log "Host ditentukan: $BIND_HOST"
fi

# ── cek Node & pnpm ────────────────────────────────────────────────
ensure_node() {
  if command -v node >/dev/null 2>&1; then
    local v; v=$(node -v | tr -d 'v')
    local major=${v%%.*}
    if [[ "$major" -ge "$NODE_MAJOR" ]]; then
      log "Node v$v sudah terpasang ✓"
      return
    fi
    warn "Node v$v terlalu lama (butuh ≥ $NODE_MAJOR); menginstall ulang..."
  fi
  log "Menginstall Node $NODE_MAJOR (NodeSource)..."
  curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash -
  apt-get install -y nodejs
  log "Node $(node -v) terpasang ✓"
}

ensure_pnpm() {
  if command -v pnpm >/dev/null 2>&1; then
    local v; v=$(pnpm --version 2>/dev/null || echo "")
    if [[ -n "$v" && "${v%%.*}" -ge 9 ]]; then
      log "pnpm v$v sudah terpasang ✓"
      return
    fi
    warn "pnpm v$v terlalu lama; upgrade..."
  fi
  log "Menginstall pnpm v$PNPM_VERSION..."
  npm install -g "pnpm@$PNPM_VERSION"
  log "pnpm $(pnpm --version) terpasang ✓"
}

# ── main ───────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log "Mempersiapkan tooling..."
ensure_node
ensure_pnpm

log "Menyalin paket instalasi ke $INSTALL_DIR ..."
mkdir -p "$INSTALL_DIR"
cp "$SCRIPT_DIR/package.json" "$INSTALL_DIR/package.json"
cp "$SCRIPT_DIR/pnpm-lock.yaml" "$INSTALL_DIR/pnpm-lock.yaml"

log "Menginstall 300+ dependensi DSH (beberapa menit)..."
cd "$INSTALL_DIR"
pnpm install --frozen-lockfile --reporter=append-only

log "Verifikasi CLI..."
"$INSTALL_DIR/node_modules/.bin/dsh" --version

# systemd unit
log "Memasang service systemd (port $BIND_PORT, host $BIND_HOST)..."
UNIT=/etc/systemd/system/dsh-web.service
cat > "$UNIT" << EOF
[Unit]
Description=DeepSeek Harness Web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$INSTALL_DIR
ExecStart=/usr/bin/node $INSTALL_DIR/node_modules/@deepseek-ai/dsh/lib/bin.js --profile web --host $BIND_HOST --port $BIND_PORT --no-open
Restart=always
RestartSec=3
Environment=NODE_ENV=production
StandardOutput=append:$INSTALL_DIR/web.log
StandardError=append:$INSTALL_DIR/web.err.log

[Install]
WantedBy=multi-user.target
EOF

# helper dsh-url
cat > /usr/local/bin/dsh-url << EOF
#!/bin/bash
# Tampilkan URL akses DeepSeek Harness Web terbaru
grep -o "http://[^ ]*token=[A-Za-z0-9_-]*" "$INSTALL_DIR/web.log" | tail -1
EOF
chmod +x /usr/local/bin/dsh-url

systemctl daemon-reload
systemctl enable dsh-web.service
systemctl restart dsh-web.service
sleep 6

status=$(systemctl is-active dsh-web.service)
echo
echo "═══════════════════════════════════════════════════════════"
if [[ "$status" == "active" ]]; then
  URL=$(dsh-url)
  echo -e "\033[1;32m✅ DSH Harness Web aktif!\033[0m"
  echo -e "   URL:  \033[1;4m$URL\033[0m"
  echo -e "   Port: $BIND_HOST:$BIND_PORT"
  log "Catatan: token di URL baru setelah service restart. Ambil ulang dengan: dsh-url"
else
  warn "⚠️ Service tidak aktif. Cek log: journalctl -u dsh-web -n 50"
  echo "   Log:  $INSTALL_DIR/web.log"
fi
echo "═══════════════════════════════════════════════════════════"