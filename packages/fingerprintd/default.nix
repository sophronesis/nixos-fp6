# fingerprintd: catcrafts' daemon for the FP6's FocalTech FT9391. The sensor
# sits on a TrustZone-owned SPI bus and all capture/matching happens in the
# proprietary `focal64` QTEE trustlet; the daemon powers the rails over
# gpiochip, holds the QTEE session (/dev/tee0 via libqcomtee), serves QTEE's
# storage callbacks (SFS files + UFS RPMB) and speaks fprintd's D-Bus API
# (net.reactivated.Fprint), so pam_fprintd and Plasma work unmodified.
#
# upstream builds with Crafter.Build (a flatpak, not in nixpkgs). the build is
# small enough to do by hand: C++26 named modules on clang + libc++, where
# libc++ ships std.cppm. module graph: 8 partitions (Engine imports Ta,
# Actions imports Store) + the primary interface, then two mains.
#
# 0001: --gid-for-uid=UID:GID (verify a linux user against android's group 0)
# and a read-only store refuses deletes outright (see modules/fingerprint.nix).
{
  lib,
  llvmPackages,
  fetchgit,
  pkg-config,
  glib,
  libqcomtee,
}:
llvmPackages.libcxxStdenv.mkDerivation (finalAttrs: {
  pname = "fingerprintd";
  version = "0.2.6";

  src = fetchgit {
    url = "https://forgejo.catcrafts.net/Catcrafts/fingerprintd.git";
    rev = "a4d5ed687749776fb0ef9cebe0de015bc2f8653b";
    hash = "sha256-S4tGr3DTIIkd+upxhdiDrJXPzhZWc3U4rE7mBpTJ0qM=";
  };

  patches = [./0001-gid-for-uid-and-read-only-delete.patch];

  strictDeps = true;
  __structuredAttrs = true;

  nativeBuildInputs = [pkg-config];
  buildInputs = [glib libqcomtee];

  # glibc's _FORTIFY_SOURCE wraps printf & co. in internal-linkage inlines,
  # which libc++'s std.cppm cannot re-export ("using declaration referring
  # to 'printf' with internal linkage cannot be exported")
  hardeningDisable = ["fortify" "fortify3"];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    flags=(-std=c++26 -O2)
    mod=(-fprebuilt-module-path=build)
    mkdir -p build

    # the std module, from libc++'s own sources
    $CXX "''${flags[@]}" -Wno-reserved-module-identifier --precompile \
      ${llvmPackages.libcxx}/share/libc++/v1/std.cppm -o build/std.pcm
    $CXX "''${flags[@]}" -c build/std.pcm -o build/std.o

    # fingerprintd-core: partitions in dependency order, then the interface
    for m in Sfs Rpmb Ta Store Tee Sensor Engine Actions; do
      $CXX "''${flags[@]}" "''${mod[@]}" --precompile \
        interfaces/Fingerprintd-$m.cppm -o build/Fingerprintd-$m.pcm
      $CXX "''${flags[@]}" "''${mod[@]}" -c build/Fingerprintd-$m.pcm -o build/Fingerprintd-$m.o
    done
    $CXX "''${flags[@]}" "''${mod[@]}" --precompile \
      interfaces/Fingerprintd.cppm -o build/Fingerprintd.pcm
    $CXX "''${flags[@]}" "''${mod[@]}" -c build/Fingerprintd.pcm -o build/Fingerprintd.o
    $AR rcs build/libfingerprintd-core.a build/*.o

    read -ra gio_cflags <<< "$($PKG_CONFIG --cflags gio-2.0 gio-unix-2.0)"
    read -ra gio_libs <<< "$($PKG_CONFIG --libs gio-2.0 gio-unix-2.0)"

    $CXX "''${flags[@]}" "''${mod[@]}" "''${gio_cflags[@]}" \
      -c implementations/main.cpp -o build/main.o
    $CXX build/main.o build/libfingerprintd-core.a -lqcomtee \
      "''${gio_libs[@]}" -lpthread -o build/fingerprintd

    $CXX "''${flags[@]}" "''${mod[@]}" "''${gio_cflags[@]}" \
      -c implementations/agent.cpp -o build/agent.o
    $CXX build/agent.o build/libfingerprintd-core.a \
      "''${gio_libs[@]}" -o build/fingerprintd-agent

    runHook postBuild
  '';

  # the core's unit tests: pure wire formats and state machines, no hardware
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    for t in tests/*/; do
      t=$(basename "$t")
      $CXX "''${flags[@]}" "''${mod[@]}" tests/$t/main.cpp \
        build/libfingerprintd-core.a -o build/test-$t
      echo ">> test $t"
      ./build/test-$t
    done
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/fingerprintd build/fingerprintd-agent -t $out/bin
    install -Dm644 packaging/fingerprintd.json -t $out/share/fingerprintd
    install -Dm644 packaging/net.reactivated.Fprint.conf -t $out/share/dbus-1/system.d
    install -Dm644 packaging/net.reactivated.fprint.device.policy -t $out/share/polkit-1/actions
    # bus activation hands off to the systemd unit (modules/fingerprint.nix)
    install -Dm644 packaging/net.reactivated.Fprint.service -t $out/share/dbus-1/system-services
    substituteInPlace $out/share/dbus-1/system-services/net.reactivated.Fprint.service \
      --replace-fail /usr/bin/fingerprintd $out/bin/fingerprintd
    install -Dm644 packaging/fingers.conf.example packaging/actions.conf.example \
      -t $out/share/doc/fingerprintd
    runHook postInstall
  '';

  meta = {
    description = "Fingerprint daemon for the Fairphone 6 (FocalTech FT9391 behind QTEE)";
    homepage = "https://forgejo.catcrafts.net/Catcrafts/fingerprintd";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
    mainProgram = "fingerprintd";
  };
})
