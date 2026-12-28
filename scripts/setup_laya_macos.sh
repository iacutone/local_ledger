#!/usr/bin/env bash
# setup_laya_macos.sh — Install and run laya-serve locally on macOS for development.
# Run as your normal user: bash scripts/setup_laya_macos.sh
set -euo pipefail

LAYA_DIR="$HOME/.laya"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Checking Python 3.10+..."
# Allow caller to override via PYTHON env var, e.g.:
#   PYTHON=~/.asdf/installs/python/3.12.9/bin/python3 bash setup_laya_macos.sh
if [ -z "${PYTHON:-}" ]; then
  # Avoid the free-threaded Python 3.13t build from asdf — it lacks a compatible
  # C++ stdlib on macOS and breaks numpy/safetensors compilation.
  # Prefer 3.11 or 3.12 explicitly, then fall back to any 3.10+ standard build.
  PYTHON=""
  for candidate in python3.12 python3.11 python3.10 python3; do
    if command -v "$candidate" &>/dev/null; then
      version=$("$candidate" -c "import sys; print(sys.version_info[:2] >= (3, 10))" 2>/dev/null)
      version_str=$("$candidate" --version 2>&1)
      if [[ "$version" == "True" && "$version_str" != *"t "* ]]; then
        PYTHON=$(command -v "$candidate")
        break
      fi
    fi
  done
fi

if [ -z "${PYTHON:-}" ] || [ ! -x "$PYTHON" ]; then
  echo "ERROR: No standard Python 3.10+ found."
  echo "       Run with: PYTHON=~/.asdf/installs/python/3.12.9/bin/python3 bash $0"
  echo "       Or install: brew install python@3.12"
  exit 1
fi

echo "    Using $PYTHON ($("$PYTHON" --version))"

echo "==> Setting up venv at $LAYA_DIR..."
mkdir -p "$LAYA_DIR/checkpoint"
"$PYTHON" -m venv "$LAYA_DIR/venv"
"$LAYA_DIR/venv/bin/pip" install --quiet --upgrade pip

# Install numpy from a pre-built wheel before laya to avoid C++ compilation
# issues on macOS (missing headers, free-threaded Python contamination, etc.)
echo "==> Installing numpy pre-built wheel..."
"$LAYA_DIR/venv/bin/pip" install --quiet "numpy<2.0" --only-binary=:all:

echo "==> Installing laya[serve]..."
"$LAYA_DIR/venv/bin/pip" install --quiet "laya[serve]"

echo "==> Pre-loading the English checkpoint (~808 MB on first run)..."
LAYA_PRELOAD=1 "$LAYA_DIR/venv/bin/python" -c "
from laya import Router
r = Router(preload=True)
r.unload()
print('Checkpoint loaded OK')
"

echo "==> Writing start script..."
cat > "$LAYA_DIR/start.sh" <<STARTSCRIPT
#!/usr/bin/env bash
# Start laya-serve. Run this in a tmux window:
#   tmux new -s laya
#   ~/.laya/start.sh
# Serves the model scripts/train_laya.py saves, under the name the app asks for.
LAYA_EXTRA_MODELS='{"ledger": "$LAYA_DIR/tuned"}' LAYA_MODELS=ledger \\
  LAYA_HOST=127.0.0.1 LAYA_PORT=\${LAYA_PORT:-8000} $LAYA_DIR/venv/bin/laya-serve
STARTSCRIPT
chmod +x "$LAYA_DIR/start.sh"

echo ""
echo "==> Setup complete."
echo ""
echo "    Start laya-serve in a tmux window:"
echo "      tmux new -s laya"
echo "      ~/.laya/start.sh"
echo ""
echo "    Health check: curl localhost:8000/health"
echo "    Set in your shell: export LAYA_BASE_URL=http://localhost:8000"
