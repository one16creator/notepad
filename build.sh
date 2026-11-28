#!/bin/bash
# Собирает Блокнот на вашем Mac и ставит в «Программы».
cd "$(dirname "$0")" || exit 1

if ! xcode-select -p >/dev/null 2>&1 || ! command -v swiftc >/dev/null 2>&1; then
  echo ""
  echo "Нужны бесплатные средства разработчика Apple."
  echo "Сейчас появится окно установки: нажмите «Установить», дождитесь конца"
  echo "и потом запустите эту же команду ещё раз."
  xcode-select --install
  exit 1
fi

APP="Блокнот.app"
B="build/$APP/Contents"
echo "Собираю Блокнот…"
osascript -e 'tell application "Блокнот" to quit' >/dev/null 2>&1
rm -rf build
mkdir -p "$B/MacOS" "$B/Resources"

swiftc -O -o "$B/MacOS/Blocknot" main.swift -framework Cocoa -framework WebKit -framework UniformTypeIdentifiers
if [ $? -ne 0 ]; then
  echo ""
  echo "Не получилось собрать. Сделайте скриншот этого окна и пришлите Claude."
  exit 1
fi

cp Info.plist "$B/Info.plist"
cp index.html "$B/Resources/index.html"
cp blocknot.icns "$B/Resources/blocknot.icns"
codesign --force --sign - "build/$APP" >/dev/null 2>&1

rm -rf "/Applications/$APP"
cp -R "build/$APP" "/Applications/$APP"
xattr -cr "/Applications/$APP" 2>/dev/null
killall Dock 2>/dev/null
echo "Готово. Блокнот в «Программах»."
open "/Applications/$APP"
