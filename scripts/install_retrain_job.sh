#!/usr/bin/env bash
# Run scripts/retrain_classifier.py at noon on the 1st of each month (or on next wake).
#   bash scripts/install_retrain_job.sh            install
#   bash scripts/install_retrain_job.sh --remove   remove
set -euo pipefail

LABEL="me.iacut.local-ledger-retrain"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "--remove" ]; then
  rm -f "$PLIST"
  echo "Removed $LABEL."
  exit
fi

cat > "$PLIST" <<PLISTFILE
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$HOME/.local-ledger/venv/bin/python</string>
    <string>-I</string>
    <string>$SCRIPT_DIR/retrain_classifier.py</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>HF_HUB_OFFLINE</key><string>1</string></dict>
  <key>StartCalendarInterval</key>
  <dict><key>Day</key><integer>1</integer><key>Hour</key><integer>12</integer><key>Minute</key><integer>0</integer></dict>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$HOME/.local-ledger/retrain.log</string>
  <key>StandardErrorPath</key><string>$HOME/.local-ledger/retrain.log</string>
</dict>
</plist>
PLISTFILE
plutil -lint -s "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed $LABEL. Log: ~/.local-ledger/retrain.log"
