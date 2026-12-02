#!/usr/bin/env bash
# live sensor panel: light / compass / accel / gyro / proximity / pressure
# + global (pressure) height, ground elevation (lazy GNSS), local height
# usage: sensor-live [-g gyro_hz] [-a accel_hz] [refresh_seconds]
# keys: g / a = next gyro / accel rate, q = quit
set -u
GYRO_HZ=500
ACCEL_HZ=500
while getopts "g:a:h" o; do
  case $o in
    g) GYRO_HZ=$OPTARG ;;
    a) ACCEL_HZ=$OPTARG ;;
    *) echo "usage: sensor-live [-g gyro_hz] [-a accel_hz] [refresh_seconds]"; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
R="${1:-1}"
# what the icm4x6xx advertises for both accel and gyro (ssccli -v); other
# requests get rounded up to one of these by libssc
RATES="12.5 25 50 100 200 500"

TMP=$(mktemp /tmp/sensor-live.XXXX)
PTMP=$(mktemp /tmp/sensor-press.XXXX)
GTMP=$(mktemp /tmp/sensor-ground.XXXX)
YDIR=$(mktemp -d /tmp/sensor-imu.XXXX)
YPID="" APID=""
cleanup() {
  [ -t 0 ] && stty echo 2>/dev/null
  for p in $YPID $APID $PPID2; do pkill -P "$p" 2>/dev/null; done
  kill "$MPID" "$PPID2" "$GPID" $YPID $APID 2>/dev/null
  rm -rf "$TMP" "$PTMP" "$GTMP" "$YDIR"
}
trap cleanup EXIT
trap 'exit 0' INT TERM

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

# accel + gyro straight from libssc: iio-sensor-proxy has no gyro type and
# only hands out accel orientation. one long ssccli stream per sensor at
# the rate in $YDIR/<sensor>.req (libssc patch 0001). stdbuf: ssccli's
# stdout is block-buffered into a pipe, which lags seconds at low rates.
# the awk splits the "Sample rate" line (the rate the sensor settled on)
# from the measurements. a rate change kills the stream; the loop
# restarts it with the new rate.
imuloop() { # sensor
  while true; do
    : > "$YDIR/$1.dat"
    stdbuf -oL $SSCCLI --sensor "$1" --rate "$(cat "$YDIR/$1.req")" --timeout 300 2>/dev/null \
      | awk -v act="$YDIR/$1.act" '/^Sample rate/ { print $3 > act; close(act); next } { print; fflush() }' \
      >> "$YDIR/$1.dat"
    sleep 0.5
  done
}
echo "$GYRO_HZ" > "$YDIR/gyroscope.req"
echo "$ACCEL_HZ" > "$YDIR/accelerometer.req"
imuloop gyroscope &
YPID=$!
imuloop accelerometer &
APID=$!

# next rate up from the list, wrapping around to the slowest
next_rate() {
  awk -v cur="$1" -v list="$RATES" 'BEGIN { n = split(list, r, " "); for (i = 1; i <= n; i++) if (r[i] + 0 > cur + 0) { print r[i]; exit } print r[1] }'
}
restart_imu() { # sensor looppid
  next_rate "$(cat "$YDIR/$1.act" 2>/dev/null || cat "$YDIR/$1.req")" > "$YDIR/$1.req"
  rm -f "$YDIR/$1.act"
  pkill -P "$2" 2>/dev/null
}

# last x/y/z and the peak magnitude over the last refresh window, axes
# scaled by sx/sy/sz: the raw ssc accel reads +9.8 on z lying face-down,
# so it gets the same -1/-1/-1 as ACCEL_MOUNT_MATRIX (nura MR 7405) to read
# like android/iio (face-up = +z). the gyro stays raw until its axes are
# checked against real rotations.
imu_window() { # sensor sx sy sz
  local hz n
  hz=$(cat "$YDIR/$1.act" 2>/dev/null || echo 0)
  [ "$(stat -c %s "$YDIR/$1.dat" 2>/dev/null || echo 0)" -gt 4000000 ] && : > "$YDIR/$1.dat"
  n=$(awk -v r="$hz" -v t="$R" 'BEGIN { n = int(r * t); print (n < 1 ? 1 : n) }')
  tail -n "$n" "$YDIR/$1.dat" 2>/dev/null | awk -v sx="$2" -v sy="$3" -v sz="$4" '/measurement/ {
      split($0, a, /[XYZ]=/); x = sx * a[2]; y = sy * a[3]; z = sz * a[4]
      m = sqrt(x * x + y * y + z * z); if (m > pk) pk = m
      lx = x; ly = y; lz = z; c++
    } END { if (c) printf "%f %f %f %f", lx, ly, lz, pk }'
}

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

[ -t 0 ] && stty -echo 2>/dev/null
while true; do
  KEY=""
  if [ -t 0 ]; then read -rsn1 -t "$R" KEY; else sleep "$R"; fi
  case "$KEY" in
    g) restart_imu gyroscope "$YPID" ;;
    a) restart_imu accelerometer "$APID" ;;
    q) exit 0 ;;
  esac
  kill -0 "$MPID" 2>/dev/null || { monitor-sensor >> "$TMP" 2>&1 & MPID=$!; }
  LIGHT=$(grep -a "Light changed" "$TMP" | tail -1 | grep -aoE "[0-9.]+ .lux.")
  COMPASS=$(grep -a "Compass heading" "$TMP" | tail -1 | grep -aoE "[0-9.-]+")
  ORIENT=$(grep -a "Accelerometer orientation" "$TMP" | tail -1 | sed "s/.*: //")
  TILT=$(grep -a "Tilt changed" "$TMP" | tail -1 | sed "s/.*: //")
  PROX=$(grep -a "Proximity value" "$TMP" | tail -1 | grep -aoE "[01]$")
  GYROS="-" ACCELS="-"
  W=$(imu_window gyroscope 1 1 1)
  [ -n "$W" ] && GYROS=$(echo "$W" | awk '{ d = 57.29578; printf "x=%+7.1f y=%+7.1f z=%+7.1f deg/s  peak %6.1f", $1 * d, $2 * d, $3 * d, $4 * d }')
  W=$(imu_window accelerometer -1 -1 -1)
  [ -n "$W" ] && ACCELS=$(echo "$W" | awk '{ printf "x=%+7.2f y=%+7.2f z=%+7.2f m/s2   peak %6.2f", $1, $2, $3, $4 }')
  GHZ=$(awk '{ printf "%g", $1 }' "$YDIR/gyroscope.act" 2>/dev/null)
  AHZ=$(awk '{ printf "%g", $1 }' "$YDIR/accelerometer.act" 2>/dev/null)
  PRESS=$(grep -a "Pressure sensor measurement" "$PTMP" | tail -1 | grep -aoE "[0-9.]+")
  PSTATE="-"; [ "$PROX" = "1" ] && PSTATE="NEAR"; [ "$PROX" = "0" ] && PSTATE="far"
  GROUND=$(tail -1 "$GTMP" 2>/dev/null)
  GLOBALH="-"
  [ -n "$PRESS" ] && GLOBALH=$(awk -v p="$PRESS" "BEGIN { printf \"%.0f\", 44330 * (1 - (p/1013.25)^0.190284) }")
  LOCALH="-"
  [ "$GLOBALH" != "-" ] && [ -n "$GROUND" ] && LOCALH=$(awk -v g="$GLOBALH" -v gr="$GROUND" "BEGIN { printf \"%.0f\", g - gr }")
  printf "\033[H\033[2J"
  echo " fp6 sensors - $(date +%H:%M:%S)  (g/a: gyro/accel rate, q: quit)"
  echo " ------------------------------------------------"
  grep -a "===" "$TMP" | sort -u
  echo " ------------------------------------------------"
  echo " light      : ${LIGHT:--}"
  echo " compass    : ${COMPASS:--} deg"
  echo " orientation: ${ORIENT:--}  tilt=${TILT:--}"
  echo " accel      : $ACCELS  (${AHZ:--} Hz)"
  echo " gyro (raw) : $GYROS  (${GHZ:--} Hz)"
  echo " proximity  : $PSTATE  (cover the top of the phone)"
  echo " pressure   : ${PRESS:--} hPa"
  echo " height     : ${GLOBALH:--} m   (global, standard atm)"
  echo " ground     : ${GROUND:--} m   (geolocation elevation, lazy GNSS)"
  echo " local ht   : ${LOCALH:--} m   (above local ground)"
done
