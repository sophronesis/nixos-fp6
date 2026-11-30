# libqcomtee: Qualcomm's BSD-3 userspace client for QTEE (/dev/tee0, the
# upstream qcomtee driver). Only what fingerprintd needs, built the way its
# packaging/make-libqcomtee.sh does: the two C files of the object layer, no
# QCBOR (the CBOR-based IClientEnv helpers are not on fingerprintd's path).
# Pinned to the commit fingerprintd 0.2.6 pins.
{
  lib,
  stdenv,
  fetchFromGitHub,
}:
stdenv.mkDerivation {
  pname = "libqcomtee";
  version = "0-unstable-2026-07-25";

  src = fetchFromGitHub {
    owner = "quic";
    repo = "quic-teec";
    rev = "736419e25a2036aac3292a10a93e394a90750ca3";
    hash = "sha256-HVtw2RT3LxwcRifzX9XT7nNsWPCJesVbuAhjPSgscus=";
  };

  strictDeps = true;
  __structuredAttrs = true;

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    for f in src/qcomtee_object.c src/objects/mem_obj.c; do
      $CC -O2 -Wall -fPIC -Ilibqcomtee/include -Ilibqcomtee/src \
        -c "libqcomtee/$f" -o "$(basename "$f" .c).o"
    done
    $AR rcs libqcomtee.a qcomtee_object.o mem_obj.o
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm644 libqcomtee.a -t $out/lib
    install -Dm644 libqcomtee/include/*.h -t $out/include
    runHook postInstall
  '';

  meta = {
    description = "Qualcomm QTEE userspace object client (static, no QCBOR)";
    homepage = "https://github.com/quic/quic-teec";
    license = lib.licenses.bsd3;
    platforms = lib.platforms.linux;
  };
}
