#!/usr/bin/env bash
# live sensor panel: light / compass / accel / proximity / pressure
# + global (pressure) height, ground elevation (lazy GNSS), local height
# usage: sensor-live.sh [refresh_seconds]
set -u
R="${1:-1}"
TMP=$(mktemp /tmp/sensor-live.XXXX)
PTMP=$(mktemp /tmp/sensor-press.XXXX)
GTMP=$(mktemp /tmp/sensor-ground.XXXX)
cleanup() { kill "$MPID" "$PPID2" "$GPID" 2>/dev/null; rm -f "$TMP" "$PTMP" "$GTMP"; }
trap cleanup EXIT INT TERM

monitor-sensor > "$TMP" 2>&1 &
MPID=$!
SSCCLI=$(nix-store -qR /run/current-system 2>/dev/null | grep libssc | head -1)/bin/ssccli

ploop() {
  while true; do
    timeout 7 $SSCCLI --sensor pressure --timeout 4 2>/dev/null >> "$PTMP"
    sleep 3
  done
}
ploop &
PPID2=$!

# lazy ground elevation: keep trying GNSS in the bg until a fix lands,
# then fetch the terrain elevation once and stop touching the modem
gloop() {
  while ! grep -q . "$GTMP" 2>/dev/null; do
    FIX=$(mmcli -m any 2>/dev/null | grep -aoE "latitude: *[-0-9.]+, longitude: *[-0-9.]+" | head -1)
    if [ -n "$FIX" ]; then
      LAT=$(echo "$FIX" | grep -aoE "[-0-9.]+" | head -1)
      LON=$(echo "$FIX" | grep -aoE "[-0-9.]+" | tail -1)
      G=$(curl -s "https://api.open-meteo.com/v1/elevation?latitude=$LAT&longitude=$LON" | grep -aoE "\"elevation\":\[-?[0-9.]+" | grep -aoE "-?[0-9.]+$")
      [ -n "$G" ] && echo "$G" > "$GTMP"
    fi
    sleep 15
  done
}
gloop &
GPID=$!

while sleep "$R"; do
  kill -0 "$MPID" 2>/dev/null || { monitor-sensor >> "$TMP" 2>&1 & MPID=$!; }
  LIGHT=$(grep -a "Light changed" "$TMP" | tail -1 | grep -aoE "[0-9.]+ .lux.")
  COMPASS=$(grep -a "Compass heading" "$TMP" | tail -1 | grep -aoE "[0-9.-]+")
  ORIENT=$(grep -a "Accelerometer orientation" "$TMP" | tail -1 | sed "s/.*: //")
  TILT=$(grep -a "Tilt changed" "$TMP" | tail -1 | sed "s/.*: //")
  PROX=$(grep -a "Proximity value" "$TMP" | tail -1 | grep -aoE "[01]$")
  PRESS=$(grep -a "Pressure sensor measurement" "$PTMP" | tail -1 | grep -aoE "[0-9.]+")
  PSTATE="-"; [ "$PROX" = "1" ] && PSTATE="NEAR"; [ "$PROX" = "0" ] && PSTATE="far"
  GROUND=$(tail -1 "$GTMP" 2>/dev/null)
  GLOBALH="-"
  [ -n "$PRESS" ] && GLOBALH=$(awk -v p="$PRESS" "BEGIN { printf \"%.0f\", 44330 * (1 - (p/1013.25)^0.190284) }")
  LOCALH="-"
  [ "$GLOBALH" != "-" ] && [ -n "$GROUND" ] && LOCALH=$(awk -v g="$GLOBALH" -v gr="$GROUND" "BEGIN { printf \"%.0f\", g - gr }")
  printf "\033[H\033[2J"
  echo " fp6 sensors - $(date +%H:%M:%S)  (ctrl-c to quit)"
  echo " ------------------------------------------------"
  grep -a "===" "$TMP" | sort -u
  echo " ------------------------------------------------"
  echo " light      : ${LIGHT:--}"
  echo " compass    : ${COMPASS:--} deg"
  echo " accel      : orientation=${ORIENT:--} tilt=${TILT:--}"
  echo " proximity  : $PSTATE  (cover the top of the phone)"
  echo " pressure   : ${PRESS:--} hPa"
  echo " height     : ${GLOBALH:--} m   (global, standard atm)"
  echo " ground     : ${GROUND:--} m   (geolocation elevation, lazy GNSS)"
  echo " local ht   : ${LOCALH:--} m   (above local ground)"
done
