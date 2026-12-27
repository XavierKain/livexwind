#!/bin/bash
# Lance l'app en démonstration dans un simulateur et photographie chaque écran.
#   tests/captures.sh chemin/LiveXWind.app dossier/de/sortie
set -euo pipefail
app=$1
out=$2
bundle=com.xavierkain.livexwind
mkdir -p "$out"

device=$(xcrun simctl list devices available | grep -E "iPhone [0-9]+ Pro \(" | tail -1 | grep -oE "[0-9A-F-]{36}")
xcrun simctl list devices | grep "$device"
xcrun simctl bootstatus "$device" -b
xcrun simctl status_bar "$device" override --time 14:32 --batteryState charged --batteryLevel 100
xcrun simctl install "$device" "$app"

shoot() { # nom, apparence, écran de démonstration, attente
  xcrun simctl ui "$device" appearance "$2"
  xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
  xcrun simctl launch "$device" "$bundle" -demo "$3"
  sleep "$4"
  xcrun simctl io "$device" screenshot "$out/$1.png"
}

shoot 0-chauffe light detail 25
rm "$out/0-chauffe.png"
shoot 1-direct light detail 8
shoot 2-hors-ligne light offline 8
shoot 3-spots-clair light spots 8
shoot 4-spots-sombre dark spots 8
shoot 5-carte light map 20
shoot 6-epingle dark activity 12

# Le même spot doit rester dans l'île dynamique alors que l'app en affiche un autre.
xcrun simctl launch "$device" com.apple.Preferences
sleep 6
xcrun simctl io "$device" screenshot "$out/7-ile.png"
