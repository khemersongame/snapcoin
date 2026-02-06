#!/usr/bin/env bash
set -euo pipefail

# ====== CONFIG (via variables d'env) ======
NODE_ADDR="${NODE_ADDR:-192.168.1.113:3003}"   # IP:port de l'API node
WALLET_PUB="${WALLET_PUB:-}"                   # obligatoire
THREADS="${THREADS:-$(( $(nproc) - 2 ))}"      # par défaut nproc-2
POOL_MODE="${POOL_MODE:-0}"                    # 1 => passe --pool au miner

# Repo raw contenant setup_perf.sh + binaires optimisés
REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/khemersongame/snapcoin/main}"

# Install
INSTALL_DIR="${INSTALL_DIR:-/opt/snapminer}"
SERVICE_NAME="${SERVICE_NAME:-snapminer}"

if [[ -z "$WALLET_PUB" ]]; then
  echo "ERROR: WALLET_PUB est vide. Exemple: export WALLET_PUB='6ct8...'"
  exit 1
fi

echo "[1/9] Dépendances apt"
sudo apt update
sudo apt install -y curl ca-certificates screen jq \
  build-essential cmake pkg-config

echo "[2/9] Création user + dossier"
sudo useradd -r -m -d "$INSTALL_DIR" -s /usr/sbin/nologin snapminer 2>/dev/null || true
sudo mkdir -p "$INSTALL_DIR"
sudo chown -R snapminer:snapminer "$INSTALL_DIR"

echo "[3/9] Téléchargement setup_perf.sh + binaires (zen3/zen4/zen5)"
cd /tmp
curl -fsSLo setup_perf.sh "${REPO_RAW_BASE}/setup_perf.sh"
curl -fsSLo snap-coin-miner-optimized-zen3 "${REPO_RAW_BASE}/snap-coin-miner-optimized-zen3"
curl -fsSLo snap-coin-miner-optimized-zen4 "${REPO_RAW_BASE}/snap-coin-miner-optimized-zen4"
curl -fsSLo snap-coin-miner-optimized-zen5 "${REPO_RAW_BASE}/snap-coin-miner-optimized-zen5"
chmod +x setup_perf.sh snap-coin-miner-optimized-zen3 snap-coin-miner-optimized-zen4 snap-coin-miner-optimized-zen5

sudo mv -f setup_perf.sh snap-coin-miner-optimized-zen3 snap-coin-miner-optimized-zen4 snap-coin-miner-optimized-zen5 "$INSTALL_DIR/"
sudo chown snapminer:snapminer "$INSTALL_DIR/"setup_perf.sh "$INSTALL_DIR/"snap-coin-miner-optimized-zen*

echo "[4/9] Génération miner.toml"
sudo tee "$INSTALL_DIR/miner.toml" >/dev/null <<EOF
[node]
address = "${NODE_ADDR}"

[miner]
public = "${WALLET_PUB}"

[threads]
count = ${THREADS}
EOF
sudo chown snapminer:snapminer "$INSTALL_DIR/miner.toml"

echo "[5/9] Création launch.sh (auto-detect Zen3/4/5 + --config)"
sudo tee "$INSTALL_DIR/launch.sh" >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
BASE="snap-coin-miner-optimized"

FAMILY=$(awk -F': ' '/^cpu family/ {print $2; exit}' /proc/cpuinfo)
MODEL=$(awk -F': ' '/^model[[:space:]]/ {print $2; exit}' /proc/cpuinfo)

if [[ "$FAMILY" -ge 26 ]]; then
  ARCH="zen5"
elif [[ "$FAMILY" -eq 25 && "$MODEL" -ge 96 ]]; then
  ARCH="zen4"
else
  ARCH="zen3"
fi

BIN="${DIR}/${BASE}-${ARCH}"
CFG="${DIR}/miner.toml"

cd "$DIR"
exec "$BIN" --config "$CFG" "$@"
EOF
sudo chmod +x "$INSTALL_DIR/launch.sh"
sudo chown snapminer:snapminer "$INSTALL_DIR/launch.sh"

echo "[6/9] Perf tuning (peut échouer en LXC non privilégié)"
sudo "$INSTALL_DIR/setup_perf.sh" || echo "WARN: setup_perf.sh a échoué (souvent attendu en LXC)."

echo "[7/9] Unit systemd du miner (Restart=on-failure)"
EXTRA_ARGS=""
if [[ "$POOL_MODE" == "1" ]]; then
  EXTRA_ARGS="--pool"
fi

sudo tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null <<EOF
[Unit]
Description=Snap Coin Miner (optimized)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=snapminer
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/launch.sh ${EXTRA_ARGS}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

echo "[8/9] Healthcheck script + timer (toutes les 10 min)"
sudo tee "/usr/local/sbin/${SERVICE_NAME}-healthcheck.sh" >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SVC="snapminer.service"
# Si le service n'est pas actif, on le relance.
if ! systemctl is-active --quiet "$SVC"; then
  systemctl restart "$SVC"
fi
EOF
sudo chmod +x "/usr/local/sbin/${SERVICE_NAME}-healthcheck.sh"

sudo tee "/etc/systemd/system/${SERVICE_NAME}-healthcheck.service" >/dev/null <<EOF
[Unit]
Description=Healthcheck ${SERVICE_NAME}

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/${SERVICE_NAME}-healthcheck.sh
EOF

sudo tee "/etc/systemd/system/${SERVICE_NAME}-healthcheck.timer" >/dev/null <<EOF
[Unit]
Description=Run ${SERVICE_NAME} healthcheck every 10 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
EOF

echo "[9/9] Enable + start"
sudo systemctl daemon-reload
sudo systemctl enable --now "${SERVICE_NAME}.service"
sudo systemctl enable --now "${SERVICE_NAME}-healthcheck.timer"
sudo systemctl status "${SERVICE_NAME}.service" --no-pager
sudo systemctl list-timers | grep "${SERVICE_NAME}-healthcheck" || true

echo "OK. Logs: journalctl -u ${SERVICE_NAME}.service -f"
