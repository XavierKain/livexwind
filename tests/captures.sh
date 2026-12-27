#!/bin/bash
# Lance l'app en démonstration dans un simulateur et photographie chaque écran.
#   tests/captures.sh demarrer                      démarre le simulateur, sans attendre
#   tests/captures.sh chemin/LiveXWind.app sortie   photographie
set -euo pipefail
bundle=com.xavierkain.livexwind
device=$(xcrun simctl list devices available | grep -E "iPhone [0-9]+ Pro \(" | tail -1 | grep -oE "[0-9A-F-]{36}")

if [ "$1" = demarrer ]; then
  xcrun simctl boot "$device"
  exit 0
fi

app=$1
out=$2
mkdir -p "$out"
xcrun simctl bootstatus "$device" -b | tail -2
xcrun simctl status_bar "$device" override --time 14:32 --batteryState charged --batteryLevel 100
xcrun simctl install "$device" "$app"

launch() { # apparence, écran de démonstration
  xcrun simctl ui "$device" appearance "$1"
  xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
  xcrun simctl launch "$device" "$bundle" -demo "$2" -AppleLanguages "(fr)" -AppleLocale fr_FR
}
photo() { xcrun simctl io "$device" screenshot "$out/$1.png" 2>/dev/null; echo "$1"; }

launch light detail; sleep 12          # premier lancement, toujours lent
launch light detail; sleep 4; photo 1-direct
launch light offline; sleep 4; photo 2-hors-ligne
launch light spots; sleep 4; photo 3-spots-clair
launch dark spots; sleep 4; photo 4-spots-sombre
launch light map; sleep 12; photo 5-carte
launch dark activity; sleep 8; photo 6-epingle

# L'app fermée, l'île dynamique doit montrer le spot épinglé, pas le dernier consulté.
xcrun simctl terminate "$device" "$bundle"; sleep 4; photo 7-ile
xcrun simctl spawn "$device" log show --last 2m --style compact \
  --predicate 'process == "LiveXWind" AND messageType >= 16' 2>/dev/null | tail -15 || true
