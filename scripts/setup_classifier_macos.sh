#!/usr/bin/env bash
# Install what training and running the classifier need on a Mac, in ~/.local-ledger.
#   bash scripts/setup_classifier_macos.sh
set -euo pipefail

DIR="${CLASSIFIER_DIR:-$HOME/.local-ledger}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Free-threaded builds, such as 3.13t, have no ready-made packages.
usable() { "$1" -c 'import sys, sysconfig; sys.exit(sys.version_info < (3, 10) or bool(sysconfig.get_config_var("Py_GIL_DISABLED")))' 2>/dev/null; }

if [ -z "${PYTHON:-}" ]; then
  for candidate in python3.12 python3.13 python3.11 python3.10 python3; do
    if usable "$candidate"; then PYTHON="$candidate"; break; fi
  done
fi
usable "${PYTHON:-}" || { echo "Python 3.10 or later is needed. Try: brew install python@3.12"; exit 1; }

echo "==> Installing libraries in $DIR with $("$PYTHON" --version)..."
mkdir -p "$DIR"
"$PYTHON" -m venv "$DIR/venv"
"$DIR/venv/bin/pip" install --quiet --upgrade pip
"$DIR/venv/bin/pip" install --quiet "torch==2.16.0" "transformers==5.27.1"

echo "==> Downloading the model that training starts from (about 440 MB)..."
"$DIR/venv/bin/python" -B -I -c '
import sys
sys.path.insert(0, sys.argv[1])
from classifier import Classifier
Classifier.untrained(["Expenses:Test"], "cpu")' "$HERE"

echo "==> Done. Train a model, then start it:"
echo "  $DIR/venv/bin/python -I scripts/train_classifier.py priv/data/eval --out $DIR/model"
echo "  $DIR/venv/bin/python -I scripts/serve_classifier.py $DIR/model"
