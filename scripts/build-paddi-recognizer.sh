#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="${JJ_PADDICHESS_BUILD_PYTHON:-$(command -v python3.12 || true)}"
WORKER="$ROOT/macos/JJBridge/Sources/JJBridgeCore/Resources/PaddiRecognition/worker.py"
REQUIREMENTS="$ROOT/scripts/paddi-recognizer-requirements.txt"
OUTPUT="$ROOT/macos/JJBridge/Sources/JJBridgeCore/Resources/PaddiRecognition/paddi-recognizer"

if [[ "${JJ_FORCE_PADDI_REBUILD:-0}" != "1"
  && -x "$OUTPUT"
  && ! "$WORKER" -nt "$OUTPUT"
  && ! "$REQUIREMENTS" -nt "$OUTPUT" ]]; then
  echo "Paddi recognizer is up to date: $OUTPUT"
  exit 0
fi

if [[ -z "$PYTHON" ]]; then
  echo "需要 Python 3.12（Apple Silicon），可设置 JJ_PADDICHESS_BUILD_PYTHON 指定路径。" >&2
  exit 1
fi
VENV="$ROOT/.runtime/paddi-onnx-venv"
"$PYTHON" -m venv "$VENV"
"$VENV/bin/python" -m pip install --disable-pip-version-check -r "$REQUIREMENTS" pyinstaller==6.22.3
"$VENV/bin/python" -m PyInstaller --noconfirm --clean --onefile --name paddi-recognizer \
  "$WORKER" --distpath "$ROOT/.runtime/paddi-recognizer-dist" \
  --workpath "$ROOT/.runtime/paddi-recognizer-build" --specpath "$ROOT/.runtime"
cp "$ROOT/.runtime/paddi-recognizer-dist/paddi-recognizer" \
  "$OUTPUT"
chmod +x "$OUTPUT"
echo "Paddi recognizer built: $OUTPUT"
