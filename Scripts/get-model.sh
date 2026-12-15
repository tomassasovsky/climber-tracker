#!/bin/sh
# Downloads the YOLO26 pose model and converts it for Core ML, into ./Models.
# Usage: Scripts/get-model.sh [s|m]   (s = default; m = larger and slower)
# Needs Python 3.12. The model is AGPL-3.0: https://ultralytics.com/license
set -e
cd "$(dirname "$0")/.."
NAME="yolo26${1:-s}-pose"
mkdir -p Models/work
[ -d Models/work/venv ] || python3.12 -m venv Models/work/venv
Models/work/venv/bin/pip install --quiet "ultralytics==8.4.239" "coremltools==9.0"
cd Models/work
venv/bin/yolo export model="$NAME.pt" format=coreml imgsz=1280,960 quantize=16
rm -rf "../$NAME.mlpackage"
mv "$NAME.mlpackage" ..
echo "Ready: Models/$NAME.mlpackage"
