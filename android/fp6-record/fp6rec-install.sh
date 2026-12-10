#!/usr/bin/env bash
# fp6rec-install: sign the fp6-record apk with the standard android debug key
# (~/.android/debug.keystore, created on first use - keep it, a new key means
# uninstall + reinstall) and adb install it with every permission granted.
set -euo pipefail
apk=@apk@
ks=${FP6REC_KEYSTORE:-$HOME/.android/debug.keystore}
work=${XDG_CACHE_HOME:-$HOME/.cache}/fp6rec
mkdir -p "$work" "$(dirname "$ks")"
if [[ ! -f $ks ]]; then
  keytool -genkeypair -keystore "$ks" -storepass android -keypass android -alias androiddebugkey \
    -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
fi
@apksigner@ sign --ks "$ks" --ks-pass pass:android --key-pass pass:android --out "$work/fp6-record.apk" "$apk"
adb install -r -g "$work/fp6-record.apk"
