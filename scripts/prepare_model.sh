#!/usr/bin/env bash
# Downloads big-lama (LaMa, Apache-2.0) and Real-ESRGAN x4plus (BSD-3-Clause),
# converts them to Core ML and compiles them into Models/, which build_dmg.sh
# bundles into the app.
# Requires macOS with Xcode command line tools and python3 (3.10-3.12).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="Models/LaMa.mlmodelc"
ESR_OUT="Models/RealESRGAN.mlmodelc"
if [[ -d "$OUT" && -d "$ESR_OUT" ]]; then echo "==> models already exist"; exit 0; fi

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

if [[ ! -d "$OUT" ]]; then
  echo "==> Converting LaMa to Core ML"
  "$WORK/venv/bin/python" scripts/convert_lama.py "$CKPT" "$WORK/LaMa.mlpackage" --size 256
  xcrun coremlcompiler compile "$WORK/LaMa.mlpackage" Models/
fi

if [[ ! -d "$ESR_OUT" ]]; then
  ESR="$WORK/RealESRGAN_x4plus.pth"
  if [[ ! -f "$ESR" ]]; then
    echo "==> Downloading Real-ESRGAN x4plus"
    curl -fL --retry 3 -o "$ESR" https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth
  fi
  echo "==> Converting Real-ESRGAN to Core ML"
  "$WORK/venv/bin/python" scripts/convert_esrgan.py "$ESR" "$WORK/RealESRGAN.mlpackage" --tile 256
  xcrun coremlcompiler compile "$WORK/RealESRGAN.mlpackage" Models/
fi
ls -la Models
