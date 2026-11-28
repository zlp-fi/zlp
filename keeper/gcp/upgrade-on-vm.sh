#!/usr/bin/env bash
# Upgrades an existing GCP e2-micro aero-alm-keeper VM in-place to Freevert v3 (+ legacy v2.2.1).
# Preserves your existing GCP_KMS_KEY_RESOURCE in ~/aero-keeper/.env and restarts systemd cleanly.
set -euo pipefail

APP_DIR="$HOME/aero-keeper"
SERVICE_NAME="aero-alm-keeper"
cd "$APP_DIR"

if [ ! -f ".env" ]; then
  echo "ERROR: $APP_DIR/.env not found. Run bash gcp/install-on-vm.sh for a fresh VM." >&2
  exit 1
fi

cp .env ".env.bak.$(date +%s)"

set_env() {
  local key="$1"
  local val="$2"
  if grep -q "^${key}=" .env; then
    sed -i "s|^${key}=.*|${key}=${val}|" .env
  else
    printf '\n%s=%s\n' "$key" "$val" >> .env
  fi
}

set_env PROTOCOL_VERSION "v3"
set_env FACTORY_ADDRESS "0xb4791D48De8C32F1379a047c89b63a6B34233c82"
set_env LENS_ADDRESS "0x681Dc674f644716bA9A195ae8990b825B37703d5"
set_env META_VAULT_ADDRESS "0xdd767c01Af81e8c7ebB0b54694a0b7828AF65563"
set_env ETH_BTC_META_VAULT_ADDRESS "0x772253108aAEF02e40fbC5fB099aE327F2c896dE"
set_env SCAN_V2_LEGACY "true"
set_env V3_ROT_CONFIRM_SEC "180"
set_env V3_POKE_FEES_INTERVAL_SEC "1800"
chmod 600 .env

echo "==> Stopping service briefly & installing dependencies (1GB e2-micro safe)..."
sudo systemctl stop "${SERVICE_NAME}" || true
NODE_OPTIONS="--max-old-space-size=512" npm ci --no-audit --no-fund

echo "==> Verifying GCP Cloud KMS signer address..."
npm run kms-address

echo "==> Running live Base Mainnet v3 + v2 dry-run..."
npm run dry-run

echo "==> Restarting systemd service (${SERVICE_NAME})..."
sudo systemctl restart "${SERVICE_NAME}"
sleep 3
sudo journalctl -u "${SERVICE_NAME}" -n 40 --no-pager

echo "================================================================="
echo " Freevert v3 + v2.2.1 24/7 Keeper is LIVE on GCP!"
echo " Tail logs: sudo journalctl -u ${SERVICE_NAME} -f"
echo "================================================================="
