#!/usr/bin/env bash
# Installs Node 20 + AeroALM Keeper as an always-on systemd service on a Google Cloud e2-micro Debian/Ubuntu VM.
# Uses GCP Cloud KMS via VM Service Account IAM — ZERO private keys or API keys on disk.
set -euo pipefail

APP_DIR="$HOME/aero-keeper"
SERVICE_NAME="aero-alm-keeper"

echo "==> Installing Node.js 20 LTS..."
if ! command -v node >/dev/null 2>&1; then
  sudo apt-get update -y
  sudo apt-get install -y curl ca-certificates
  curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
  sudo apt-get install -y nodejs
fi

cd "$APP_DIR"
if [ ! -f ".env" ] && [ -f ".env.gcp.example" ]; then
  cp .env.gcp.example .env
fi
if [ -f ".env" ]; then
  chmod 600 .env
fi

echo "==> Installing dependencies..."
npm ci

echo "==> Verifying Cloud KMS signer address..."
npm run kms-address

echo "==> Running live read-only Base Mainnet dry-run..."
npm run dry-run

echo "==> Creating systemd service ($SERVICE_NAME)..."
sudo tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null <<EOF
[Unit]
Description=AeroALM 24/7 Permissionless Keeper (Base 8453 + GCP Cloud KMS)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=10

[Service]
Type=simple
User=${USER}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/node_modules/.bin/tsx src/index.ts
Restart=always
RestartSec=10
MemoryMax=512M
StandardOutput=journal
StandardError=journal
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable "${SERVICE_NAME}"
sudo systemctl restart "${SERVICE_NAME}"

echo "================================================================="
echo " AeroALM 24/7 Keeper is LIVE via systemd!"
echo " View live logs : sudo journalctl -u ${SERVICE_NAME} -f"
echo " Stop service   : sudo systemctl stop ${SERVICE_NAME}"
echo "================================================================="
