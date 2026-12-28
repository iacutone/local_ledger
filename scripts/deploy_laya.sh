#!/usr/bin/env bash
# Put the fine-tuned model on the Hetzner server. Run on your Mac:
#
#   bash scripts/deploy_laya.sh --setup   # first time: also installs laya-serve
#   bash scripts/deploy_laya.sh           # after retraining: only sends the model
#
# Goes back to the previous model if the new one does not start.
set -euo pipefail

HOST="${LAYA_SSH:-root@5.161.60.147}"
MODEL="${LAYA_MODEL_DIR:-$HOME/.laya/tuned}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -f "$MODEL/model.safetensors" ] || { echo "No model in $MODEL. Train one with scripts/train_laya.py."; exit 1; }

if [ "${1:-}" = "--setup" ]; then
  ssh "$HOST" 'mkdir -p /opt/laya/setup'
  scp -q "$HERE/setup_laya.sh" "$HERE/laya.service" "$HOST:/opt/laya/setup/"
  ssh "$HOST" 'bash /opt/laya/setup/setup_laya.sh'
fi

echo "==> Sending the model (about 800 MB)..."
ssh "$HOST" 'rm -rf /opt/laya/tuned-new && mkdir -p /opt/laya/tuned-new'
# merchants.json lists where you shop and the server does not need it.
COPYFILE_DISABLE=1 tar -C "$MODEL" --exclude merchants.json -cf - . | ssh "$HOST" 'tar -C /opt/laya/tuned-new -xf - --no-same-owner'

echo "==> Switching to it..."
ssh "$HOST" 'bash -s' <<'REMOTE'
set -euo pipefail
cd /opt/laya
chown -R laya:laya tuned-new

healthy() {
  for _ in $(seq 60); do
    curl -sf http://172.17.0.1:8000/health | grep -q '"loaded":\["ledger"\]' && return 0
    sleep 2
  done
  return 1
}

rm -rf tuned-previous
[ ! -d tuned ] || mv tuned tuned-previous
mv tuned-new tuned
systemctl restart laya
if ! healthy; then
  journalctl -u laya -n 20 --no-pager
  if [ -d tuned-previous ]; then
    rm -rf tuned
    mv tuned-previous tuned
    systemctl restart laya
    echo "The new model did not start, so the previous one is back."
  else
    systemctl stop laya
    echo "The model did not start."
  fi
  exit 1
fi
systemctl show laya -p MemoryCurrent
free -m
REMOTE

echo "==> Timing it..."
python3 -I "$HERE/time_laya.py" | ssh "$HOST" 'for i in 1 2 3 4; do
  [ -s /tmp/laya-request.json ] || cat > /tmp/laya-request.json
  curl -sf -o /dev/null -w "%{time_total} seconds per new merchant\n" -H "content-type: application/json" \
    --data-binary @/tmp/laya-request.json http://172.17.0.1:8000/v1/systemone
done; rm -f /tmp/laya-request.json'
echo "==> Done. The app can be deployed now."
