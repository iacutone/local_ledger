#!/usr/bin/env bash
# Install laya-serve on the Hetzner server. Usually run through deploy_laya.sh,
# which also uploads the model. Safe to run again. Run as root.
set -euo pipefail

LAYA_DIR="/opt/laya"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Installing Python..."
apt-get update -q
apt-get install -y -q python3 python3-venv curl

# laya needs about 2 GB. Without swap, a busy moment would kill another app.
if [ -z "$(swapon --noheadings)" ] && [ ! -e /swapfile ]; then
  echo "==> Adding 2 GB of swap..."
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "==> Installing laya in $LAYA_DIR..."
id -u laya &>/dev/null || useradd --system --home "$LAYA_DIR" --shell /sbin/nologin laya
mkdir -p "$LAYA_DIR"
python3 -m venv "$LAYA_DIR/venv"
"$LAYA_DIR/venv/bin/pip" install --quiet --upgrade pip
# The CPU build. The default one brings several GB of GPU libraries.
"$LAYA_DIR/venv/bin/pip" install --quiet "torch==2.16.0" --index-url https://download.pytorch.org/whl/cpu
# The versions the model was trained with.
"$LAYA_DIR/venv/bin/pip" install --quiet "laya[serve]==0.7.0" "transformers==5.27.1"

echo "==> Installing the service..."
install -m 644 "$HERE/laya.service" /etc/systemd/system/laya.service
systemctl daemon-reload
systemctl enable laya
