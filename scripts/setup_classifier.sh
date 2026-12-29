#!/usr/bin/env bash
# Prepare the Hetzner server to run the classifier. Usually run through
# deploy_classifier.sh, which also uploads the model. Safe to run again. Run as root.
set -euo pipefail

DIR="/opt/classifier"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Installing Python..."
apt-get update -q
apt-get install -y -q python3 python3-venv curl

echo "==> Installing the classifier's libraries in $DIR..."
id -u classifier &>/dev/null || useradd --system --home "$DIR" --shell /sbin/nologin classifier
mkdir -p "$DIR"
python3 -m venv "$DIR/venv"
"$DIR/venv/bin/pip" install --quiet --upgrade pip
# The CPU build. The default one brings several GB of GPU libraries.
"$DIR/venv/bin/pip" install --quiet "torch==2.16.0" --index-url https://download.pytorch.org/whl/cpu
"$DIR/venv/bin/pip" install --quiet "transformers==5.27.1"

echo "==> Installing the service..."
install -m 644 "$HERE/classifier.service" /etc/systemd/system/classifier.service
systemctl daemon-reload
systemctl enable classifier
