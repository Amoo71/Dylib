#!/usr/bin/env bash
# Startet die Simulator-App mit Beispielspielen (gezeichnete Titelbilder, keine Spieldaten) und fotografiert die Ansichten.
# Aufruf: ui_shots.sh <NSPiOS.app> <Zielordner>
set -euo pipefail
APP=$1; OUT=$2; ID=de.amoo71.NSPiOS
mkdir -p "$OUT"
DEVICE=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
d=json.load(sys.stdin)['devices']
p=[(k,x) for k in sorted(d, reverse=True) if 'iOS' in k for x in d[k] if x['name'].startswith('iPhone')]
print(next((x['udid'] for k,x in p if 'Pro' in x['name'] and 'Max' not in x['name']), p[0][1]['udid']))")
xcrun simctl boot "$DEVICE" || true
xcrun simctl bootstatus "$DEVICE" -b
xcrun simctl status_bar "$DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 || true
xcrun simctl install "$DEVICE" "$APP"
DATA=$(xcrun simctl get_app_container "$DEVICE" $ID data)
python3 - "$DATA" <<'PY'
import json, math, os, struct, sys, zlib
data = sys.argv[1]
root = os.path.join(data, "Library/Application Support/NSPiOS/Games")
def png(path, a, b, n=256):
    rows = bytearray()
    for y in range(n):
        rows.append(0)
        for x in range(n):
            t = (x + y) / (2 * n)
            d = math.hypot(x - n * .5, y - n * .45) / n
            ring = 0.35 if 0.20 < d < 0.27 or d < 0.09 else 0
            hill = y > n * .72 + 18 * math.sin(x / 21)
            for i in range(3):
                v = a[i] * (1 - t) + b[i] * t + 255 * ring
                rows.append(max(0, min(255, int(v * (.45 if hill else 1)))))
    def chunk(k, d): return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b""))
games = [("Asylum Nights", "ready", (170, 40, 30), (20, 10, 30)), ("Blue Harbor Adventure Deluxe Edition", "ready", (40, 130, 220), (240, 220, 140)),
         ("Cat Alley", "needsCapture", (250, 140, 40), (90, 20, 90)), ("Dust Racer", "failed", (220, 190, 90), (120, 60, 20)),
         ("Emerald Peaks", "ready", (30, 160, 90), (10, 40, 90)), ("Frozen Signal", "ready", (190, 220, 250), (30, 50, 120)), ("No Cover Game", "ready", None, None)]
for i, (name, state, a, b) in enumerate(games):
    tid = "0100%012X" % (0xABC0000 + i * 0x2000)
    folder = os.path.join(root, tid); os.makedirs(folder, exist_ok=True)
    e = dict(titleID=tid, name=name, exefsPath=f"/nope/{tid}/exefs", romfsPath=f"/nope/{tid}/romfs", dataUUID="00000000-0000-0000-0000-000000000000",
             state=state, packerTag="v0", expectedShaders=1200 if state == "needsCapture" else 0, settings={}, builtAt=788000000.0, version=65536 * (i % 3))
    if state == "ready": e["builtShaders"] = 9700
    if state == "failed": e["lastError"] = "The packer stopped: example error text for the screenshot"
    json.dump(e, open(os.path.join(folder, "game.json"), "w"))
    if a: png(os.path.join(folder, "icon.jpg"), a, b)
docs = os.path.join(data, "Documents")
for i, (name, _, a, b) in enumerate(games[:4]):
    os.makedirs(f"{docs}/NSP", exist_ok=True)
    open(f"{docs}/NSP/{name} [0100%012X][v0].nsp" % (0xABC0000 + i * 0x2000), "wb").write(b"\0" * 5000)
    c = f"{docs}/Entpackt/{name}/control"; os.makedirs(c, exist_ok=True); png(f"{c}/icon_AmericanEnglish.dat", a, b, 128)
PY
# Blue Harbor: vor zwei Stunden gespielt, zusammen 3 Std. 20 Min. (PlayTime.swift)
PLAYED="-playStart-010000000ABC2000 $(($(date +%s) - 978307200 - 7200)) -playTotal-010000000ABC2000 12000"
shot() {   # shot <Name> <Wartezeit> <Startargumente …>
  local name=$1 wait=$2; shift 2
  xcrun simctl terminate "$DEVICE" $ID 2>/dev/null || true
  xcrun simctl launch "$DEVICE" $ID -appLanguage de -updateAutoCheck NO $PLAYED "$@" >/dev/null
  sleep "$wait"
  xcrun simctl io "$DEVICE" screenshot "$OUT/$name.png" >/dev/null 2>&1 || true
  xcrun simctl spawn "$DEVICE" launchctl list 2>/dev/null | grep "$ID" >/dev/null || echo "::warning::$name: App läuft nicht mehr"
}
shot 00-warmup 12 -demoTab games
# Startzeit: vom Aufruf bis zum ersten richtigen Bild (der leere Startbildschirm ist als PNG winzig); dazu ein Profil des Hauptthreads
for i in 1 2 3 4 5; do
  xcrun simctl terminate "$DEVICE" $ID 2>/dev/null || true
  sleep 1
  if [ $i -le 2 ]; then (sample NSPiOS 3 -wait -mayDie -file "$OUT/start-$i.sample.txt" >/dev/null 2>&1 || true) & fi
  T0=$(python3 -c 'import time; print(time.time())')
  xcrun simctl launch "$DEVICE" $ID -appLanguage de -updateAutoCheck NO -demoTab games -gamesLayout cases >/dev/null
  TL=$(python3 -c 'import time; print(time.time())')
  for n in $(seq 1 40); do
    xcrun simctl io "$DEVICE" screenshot "$OUT/start.png" >/dev/null 2>&1 || true
    [ "$(stat -f %z "$OUT/start.png")" -gt 2000000 ] && break
    sleep 0.1
  done
  python3 -c "import time; t=time.time(); print('Startzeit $i: Aufruf %.2f s, erstes Bild nach %.2f s ($n Fotos)' % ($TL-$T0, t-$T0))"
  sleep 3
done
rm -f "$OUT/start.png"
shot 01-cases 7 -demoTab games -gamesLayout cases
xcrun simctl terminate "$DEVICE" $ID || true
xcrun simctl io "$DEVICE" recordVideo --codec h264 --force "$OUT/open.mp4" & REC=$!
sleep 2
xcrun simctl launch "$DEVICE" $ID -appLanguage de -updateAutoCheck NO $PLAYED -demoTab games -gamesLayout cases -demoOpen YES >/dev/null
sleep 12
kill -INT $REC; wait $REC || true
xcrun simctl io "$DEVICE" screenshot "$OUT/02-open.png" >/dev/null 2>&1
shot 03-cards 7 -demoTab games -gamesLayout cards
shot 04-list 7 -demoTab games -gamesLayout list -appTheme aurora
shot 05-packages 6 -demoTab library -appTheme sunset
shot 06-extracted 6 -demoTab extracted -appTheme neon
shot 07-settings 6 -demoTab settings
for p in appearance storage keys games updates system; do shot "08-panel-$p" 7 -demoTab settings -demoPanel $p; done
for t in light frost sand gold rain graphite sakura; do shot "09-theme-$t" 7 -demoTab games -appTheme $t; done
shot 10-open-frost 9 -demoTab games -appTheme frost -demoOpen YES
shot 14-open-failed 9 -demoTab games -demoOpen YES -demoGame 010000000ABC6000
shot 11-cards-open 9 -demoTab games -gamesLayout cards -demoOpen YES
shot 12-game-settings 8 -demoTab games -demoSheet settings
shot 13-game-log 8 -demoTab games -demoSheet log
mkdir -p "$OUT/crash"; cp ~/Library/Logs/DiagnosticReports/*NSPiOS* "$OUT/crash/" 2>/dev/null || true
ls -la "$OUT"
