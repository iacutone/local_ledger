#!/usr/bin/env bash
# Put the trained model on the Hetzner server. Run on your Mac:
#
#   bash scripts/deploy_classifier.sh --setup   # first time: also installs what it needs
#   bash scripts/deploy_classifier.sh           # after retraining: only sends the model
#
# Goes back to the previous model if the new one does not start.
set -euo pipefail

HOST="${CLASSIFIER_SSH:-root@5.161.60.147}"
MODEL="${CLASSIFIER_MODEL:-$HOME/.local-ledger/model}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "$MODEL/head.safetensors" ] || { echo "No model in $MODEL. Train one with scripts/train_classifier.py."; exit 1; }

if [ "${1:-}" = "--setup" ]; then
  ssh "$HOST" 'mkdir -p /opt/classifier/setup'
  scp -q "$HERE/setup_classifier.sh" "$HERE/classifier.service" "$HOST:/opt/classifier/setup/"
  ssh "$HOST" 'bash /opt/classifier/setup/setup_classifier.sh'
fi

echo "==> Sending the model (about 440 MB)..."
ssh "$HOST" 'rm -rf /opt/classifier/new && mkdir -p /opt/classifier/new'
# merchants.json lists where you shop and the server does not need it. The code
# goes along with the model, so going back restores both.
COPYFILE_DISABLE=1 tar -C "$MODEL" --exclude merchants.json -cf - . | ssh "$HOST" 'tar -C /opt/classifier/new -xf - --no-same-owner'
scp -q "$HERE/classifier.py" "$HERE/serve_classifier.py" "$HOST:/opt/classifier/new/"

echo "==> Switching to it..."
ssh "$HOST" 'bash -s' <<'REMOTE'
set -euo pipefail
cd /opt/classifier
chown -R classifier:classifier new

healthy() {
  for _ in $(seq 60); do
    curl -sf http://172.17.0.1:8001/health > /dev/null && return 0
    sleep 1
  done
  return 1
}

rm -rf previous
[ ! -d current ] || mv current previous
mv new current
systemctl restart classifier
if ! healthy; then
  journalctl -u classifier -n 20 --no-pager
  if [ -d previous ]; then
    rm -rf current
    mv previous current
    systemctl restart classifier
    echo "The new model did not start, so the previous one is back."
  else
    systemctl stop classifier
    echo "The model did not start."
  fi
  exit 1
fi
systemctl show classifier -p MemoryCurrent
for _ in 1 2 3 4; do
  curl -sf -o /dev/null -w "%{time_total} seconds per new merchant\n" -H "content-type: application/json" \
    --data '{"description": "CORNER BAKERY", "bank_category": "Food & Drink"}' http://172.17.0.1:8001/classify
done
REMOTE
echo "==> Done. The app can be deployed now."
