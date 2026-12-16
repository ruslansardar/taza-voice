#!/bin/bash
# Сборка Taza Voice и установка в /Applications
set -e
cd "$(dirname "$0")"
swift build -c release
APP="dist/TazaVoice.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Fonts"
cp -f .build/release/TazaVoice "$APP/Contents/MacOS/TazaVoice"
cp -f Info.plist "$APP/Contents/Info.plist"
cp -f Resources/server.py "$APP/Contents/Resources/server.py"
cp -f Resources/Fonts/* "$APP/Contents/Resources/Fonts/"
# Подпись. Без сертификата подписывается «локально» (-): работает, но после каждой пересборки
# macOS может заново спросить доступ к микрофону и «Универсальный доступ».
# Есть свой сертификат разработчика: TAZA_SIGN_ID="<его SHA-1>" ./build.sh
ID="${TAZA_SIGN_ID:--}"
codesign --force --deep -s "$ID" --identifier app.tazavoice "$APP" 2>/dev/null || codesign --force --deep -s - --identifier app.tazavoice "$APP"
pkill -x TazaVoice 2>/dev/null || true
pkill -f "Contents/Resources/server.py" 2>/dev/null || true
sleep 0.5
ditto "$APP" "/Applications/TazaVoice.app"
open "/Applications/TazaVoice.app"
echo "Готово: /Applications/TazaVoice.app"
