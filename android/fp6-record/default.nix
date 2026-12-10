# fp6-record for android: the dataset recorder of packages/fp6-record (accel, gyro,
# gps, camera -> h264, one clock) as an apk, built without gradle
# (aapt2 + javac + d8 + zipalign).
#
#   nix-build android/fp6-record -o result-fp6rec
#   result-fp6rec/bin/fp6rec-install     # sign with ~/.android/debug.keystore, adb install -g
#   result-fp6rec/bin/fp6rec NAME        # record over adb until ctrl+c, then pull
#
# not part of the phone's nixos config: it lives outside packages/ so editing
# it never touches the system closure.
{
  pkgs ? let
    lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  in
    import (builtins.fetchTree lock.nodes.nixpkgs-unstable.locked) {
      config = {
        android_sdk.accept_license = true;
        allowUnfree = true;
      };
    },
}: let
  inherit (pkgs) lib;
  api = "35";
  targetApi = "34"; # 35 would force edge-to-edge drawing on android 15+
  btVersion = "35.0.0";
  version = "0.3";
  sdk =
    (pkgs.androidenv.composeAndroidPackages {
      platformVersions = [api];
      buildToolsVersions = [btVersion];
      includeEmulator = false;
      includeSystemImages = false;
      includeNDK = false;
    }).androidsdk;
  root = "${sdk}/libexec/android-sdk";
  bt = "${root}/build-tools/${btVersion}";
  androidJar = "${root}/platforms/android-${api}/android.jar";
  jdk = pkgs.jdk17_headless;
in
  pkgs.stdenvNoCC.mkDerivation {
    pname = "fp6-record-android";
    inherit version;

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./AndroidManifest.xml ./src ./fp6rec.sh ./fp6rec-install.sh];
    };

    nativeBuildInputs = [jdk pkgs.zip pkgs.makeWrapper];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild
      ${bt}/aapt2 link -o base.apk -I ${androidJar} --manifest AndroidManifest.xml \
        --min-sdk-version 30 --target-sdk-version ${targetApi} \
        --version-code 3 --version-name ${version}
      mkdir classes dex
      # -source 8: plain StringBuilder concat, lambdas left for d8 to desugar
      javac -encoding UTF-8 -source 8 -target 8 -Xlint:-options \
        -bootclasspath ${androidJar}:${bt}/core-lambda-stubs.jar \
        -d classes $(find src -name '*.java')
      ${bt}/d8 --release --min-api 30 --lib ${androidJar} --output dex $(find classes -name '*.class')
      cp base.apk unaligned.apk
      chmod u+w unaligned.apk
      (cd dex && zip -q -X ../unaligned.apk classes.dex)
      ${bt}/zipalign -f 4 unaligned.apk fp6-record-unsigned.apk
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm644 fp6-record-unsigned.apk $out/share/fp6-record/fp6-record-unsigned.apk
      install -Dm755 fp6rec.sh $out/bin/fp6rec
      install -Dm755 fp6rec-install.sh $out/bin/fp6rec-install
      substituteInPlace $out/bin/fp6rec-install \
        --replace-fail @apk@ $out/share/fp6-record/fp6-record-unsigned.apk \
        --replace-fail @apksigner@ ${bt}/apksigner
      # adb itself comes from PATH: a second adb of another version would
      # keep killing the running adb server
      wrapProgram $out/bin/fp6rec-install --prefix PATH : ${lib.makeBinPath [jdk]}
      runHook postInstall
    '';

    meta = {
      description = "Android port of fp6-record: accel, gyro, gps and h264 camera video on one clock";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
    };
  }
