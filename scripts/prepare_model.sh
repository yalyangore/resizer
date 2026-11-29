#!/usr/bin/env bash
# Downloads big-lama (LaMa, Apache-2.0), converts it to Core ML and compiles it
# to Models/LaMa.mlmodelc, which build_dmg.sh bundles into the app.
# Requires macOS with Xcode command line tools and python3 (3.10-3.12).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="Models/LaMa.mlmodelc"
if [[ -d "$OUT" ]]; then echo "==> $OUT already exists"; exit 0; fi

WORK="build/model"
mkdir -p "$WORK" Models
CKPT="$WORK/big-lama.pt"
if [[ ! -f "$CKPT" ]]; then
  echo "==> Downloading big-lama.pt"
  curl -fL --retry 3 -o "$CKPT" https://github.com/Sanster/models/releases/download/add_big_lama/big-lama.pt
fi

PY="${PYTHON:-python3}"
"$PY" -m venv "$WORK/venv"
"$WORK/venv/bin/pip" install -q --upgrade pip
"$WORK/venv/bin/pip" install -q "torch==2.5.0" "coremltools==8.3.0" "numpy<2.3"

echo "==> Converting to Core ML"
"$WORK/venv/bin/python" scripts/convert_lama.py "$CKPT" "$WORK/LaMa.mlpackage" --size 256

echo "==> Compiling"
xcrun coremlcompiler compile "$WORK/LaMa.mlpackage" Models/
ls -la "$OUT"
