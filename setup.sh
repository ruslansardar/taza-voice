#!/bin/bash
# Установка Taza Voice с нуля: окружение Python, модель распознавания, сборка программы.
# Нужно: Mac на Apple Silicon (M1 и новее), macOS 14.2+, интернет только на время установки.
set -e
cd "$(dirname "$0")"
[ "$(uname -m)" = "arm64" ] || { echo "Нужен Mac на Apple Silicon (M1 и новее)."; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Ставлю Command Line Tools. Дождись окна установки, потом запусти setup.sh ещё раз."; xcode-select --install; exit 1; }
command -v ffmpeg >/dev/null || { command -v brew >/dev/null && brew install ffmpeg || { echo "Нужен ffmpeg: поставь Homebrew (https://brew.sh) и запусти setup.sh ещё раз."; exit 1; }; }
PY=$(command -v python3.12 || command -v python3.13 || command -v python3)
"$PY" -c 'import sys; assert sys.version_info >= (3, 10)' || { echo "Нужен Python 3.10 или новее: brew install python"; exit 1; }
T="$HOME/.tazavoice"; mkdir -p "$T/models"
[ -x "$T/venv/bin/python" ] || "$PY" -m venv "$T/venv"
"$T/venv/bin/pip" install -q --upgrade pip
"$T/venv/bin/pip" install -q mlx-whisper numpy scipy huggingface_hub
M="$T/models/whisper-large-v3-turbo"
if [ ! -f "$M/config.json" ]; then
  echo "Качаю модель распознавания (около 1,6 ГБ), это один раз…"
  "$T/venv/bin/python" -c "from huggingface_hub import snapshot_download; snapshot_download('mlx-community/whisper-large-v3-turbo', local_dir='$M')"
fi
./build.sh
