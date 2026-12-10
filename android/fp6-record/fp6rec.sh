#!/usr/bin/env bash
# fp6rec NAME [options] - record a dataset with the fp6-record android app:
# starts it over adb (or locally with `am` when run inside termux), stops it
# on ctrl+c or enter, waits for meta.json and pulls the folder.
#
#   --cam main|wide|front|ID   camera role or camera2 id (default main)
#   --size WxH                 default 1920x1080
#   --fps N                    default 30
#   --focus once|auto|D        once = autofocus, then lock (default); auto =
#                              continuous; a number = fixed, in dioptres (0 = inf)
#   --bitrate MBIT             h264 bitrate, default 16
#   --imu-rate HZ              default 500 (capped at the sensor's max)
#   --imu raw|cal              raw = *_UNCALIBRATED sensors (default), cal = bias-corrected
#   --no-gps
#   --exposure-us N [--iso N]  manual exposure (default auto)
#   --delay S                  countdown on the phone before it starts
#   --out DIR                  where the dataset is pulled to (default .)
#   --no-pull
#
# every option is sent on each START, so the form values saved on the phone
# never leak into a scripted recording.
set -euo pipefail

PKG=dev.sph.fp6record
usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

[[ $# -ge 1 ]] || usage 1
[[ $1 == -h || $1 == --help ]] && usage
name=$1
shift
[[ $name =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "NAME may only hold letters, digits, _ - ." >&2; exit 1; }

declare -A o=([cam]=main [size]=1920x1080 [fps]=30 [focus]=once [bitrate]=16 [imu_rate]=500
  [imu]=raw [gps]=1 [exposure_us]=0 [iso]=0 [delay]=0)
out=. pull=1
while [[ $# -gt 0 ]]; do
  case $1 in
    --cam) o[cam]=$2; shift ;;
    --size) o[size]=$2; shift ;;
    --fps) o[fps]=$2; shift ;;
    --focus) o[focus]=$2; shift ;;
    --bitrate) o[bitrate]=$2; shift ;;
    --imu-rate) o[imu_rate]=$2; shift ;;
    --imu) o[imu]=$2; shift ;;
    --no-gps) o[gps]=0 ;;
    --exposure-us) o[exposure_us]=$2; shift ;;
    --iso) o[iso]=$2; shift ;;
    --delay) o[delay]=$2; shift ;;
    --out) out=$2; shift ;;
    --no-pull) pull=0 ;;
    -h | --help) usage ;;
    *) echo "unknown option $1" >&2; usage 1 ;;
  esac
  shift
done
for k in "${!o[@]}"; do
  [[ ${o[$k]} =~ ^[A-Za-z0-9_.x-]+$ ]] || { echo "bad value for $k: ${o[$k]}" >&2; exit 1; }
done

if [[ -n ${TERMUX_VERSION:-} ]]; then
  run() { sh -c "$*"; }
  pull=0
else
  run() { adb shell "$*"; }
  adb get-state >/dev/null 2>&1 || { echo "no adb device" >&2; exit 1; }
fi

log() { printf '[fp6rec %(%H:%M:%S)T] %s\n' -1 "$*"; }
status() {
  run "cat /sdcard/Documents/fp6-record/status.txt 2>/dev/null || cat /sdcard/Android/data/$PKG/files/fp6-record/status.txt 2>/dev/null" | tr -d '\r' || true
}

before=$(status | head -1)
extras="--es name $name"
for k in "${!o[@]}"; do extras+=" --es $k ${o[$k]}"; done
run "am start -n $PKG/.MainActivity -a $PKG.START $extras" >/dev/null 2>&1

# wait for the app to report the new dataset folder
wait_s=$((o[delay] + 20))
dir=
for ((i = 0; i < wait_s * 2; i++)); do
  s=$(status)
  first=${s%%$'\n'*}
  if [[ $first == recording* && $first != "$before" ]]; then dir=${first#recording }; break; fi
  if [[ $first == error* && $first != "$before" ]]; then log "the app says: $first"; exit 1; fi
  sleep 0.5
done
[[ -n $dir ]] || { log "the app did not start recording within ${wait_s} s (screen locked? app crashed?)"; exit 1; }
log "recording into $dir - ctrl+c or enter stops"

stopped=0
trap 'stopped=1' INT
while ((!stopped)); do
  # || true: ctrl+c kills the sleep/read too, and set -e would then exit
  # before the STOP below is sent
  if [[ -t 0 ]]; then
    read -r -t 5 && break || true
  else
    sleep 5 || true
  fi
  ((stopped)) && break
  s=$(status)
  [[ ${s%%$'\n'*} == "recording $dir" ]] || { log "the recording ended on the phone: ${s%%$'\n'*}"; break; }
  log "${s#*$'\n'}"
done
trap - INT

run "am start -n $PKG/.MainActivity -a $PKG.STOP" >/dev/null 2>&1
log "stopping ..."
for ((i = 0; i < 60; i++)); do
  s=$(status)
  [[ ${s%%$'\n'*} == "done $dir" ]] && break
  sleep 0.5
done
[[ ${s%%$'\n'*} == "done $dir" ]] || { log "no 'done' from the app after 30 s, last status: $s"; exit 1; }
log "${s#*$'\n'}"

if ((pull)); then
  mkdir -p "$out"
  adb pull "$dir" "$out/"
  log "pulled to $out/$(basename "$dir")"
else
  log "left on the phone: $dir"
fi
