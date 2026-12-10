# imsd - catcrafts' userspace IMS/VoLTE daemon (forgejo.catcrafts.net/Catcrafts/imsd),
# repackaged from the release APKs.
#
# why binaries: imsd is C++23 modules built with catcrafts' own Crafter.Build
# toolchain (a flatpak with its own clang/libc++), which nixpkgs does not
# have. the release binaries are aarch64 musl + LLVM libc++ (built against an
# alpine edge sysroot), so they ship here with their own musl runtime: the
# alpine v3.24 libraries below, pinned by hash. every C++ symbol the four
# binaries import exists in v3.24's libc++ 22 (checked 2026-12-02: 135
# symbols, only __cxa_atexit/__cxa_finalize come from musl itself).
#
# the binaries get the bundled ld-musl as interpreter and the bundled lib dirs
# as rpath; the bundled libraries get the same rpath, so their own NEEDED
# entries (glib -> libmount -> libblkid ...) resolve inside the bundle and
# nothing touches the glibc system. imsd-media dlopens the AMR codecs, which
# musl resolves through the main program's rpath.
#
# imsd runs mmcli/qmicli/ip/pw-play/pw-record as separate processes - those
# are the normal nixos tools, found via the service's PATH (modules/volte.nix).
# imsd has /usr/libexec/imsd-media compiled in: the module links it.
{
  fetchurl,
  lib,
  patchelf,
  stdenvNoCC,
}: let
  version = "1.2.5";

  forgejo = file: id: hash:
    fetchurl {
      name = file;
      url = "https://forgejo.catcrafts.net/Catcrafts/-/packages/alpine/${lib.removeSuffix "-${version}-r0.apk" file}/${version}-r0/files/${toString id}";
      inherit hash;
    };
  imsdApk = forgejo "imsd-${version}-r0.apk" 611 "sha256-jvjJEAaT663Z/NRe3aEjvbSCCnGGzn+Ng6E4EkZvSXg=";
  imsdSystemdApk = forgejo "imsd-systemd-${version}-r0.apk" 615 "sha256-4StrWmXaCp1NRXW69kgTT0iSRJ1kUgzEFwJLYDtcAZw=";

  # the runtime closure of imsd's NEEDED + dlopen'd libraries in alpine
  # v3.24 aarch64 (resolved from APKINDEX; musl provides ld-musl + libc)
  alpine = map (p:
    fetchurl {
      url = "https://dl-cdn.alpinelinux.org/alpine/v3.24/${p.repo}/aarch64/${p.name}-${p.version}.apk";
      inherit (p) hash;
    }) [
    { repo = "main"; name = "musl"; version = "1.2.6-r3"; hash = "sha256-LheGQQInjZBJw6VvG87tnozyhwZWF+V5MlEjRD2u2KU="; }
    { repo = "main"; name = "libc++"; version = "22.1.3-r0"; hash = "sha256-uAzwi7xbA99zzt4XMgppBBsqB8YwfR2kyHYuCxGL2v0="; }
    { repo = "main"; name = "llvm-libunwind"; version = "22.1.3-r0"; hash = "sha256-fkqsJ9mr5E2PEG2q54WC8+jZ7mml25l8PMDwDXag+FA="; }
    { repo = "main"; name = "libgcc"; version = "15.2.0-r5"; hash = "sha256-Npqqbp0JmnN7rW3T5sL+e7FUfKJtIrlO4EESKPcJtAM="; }
    { repo = "main"; name = "glib"; version = "2.88.4-r0"; hash = "sha256-BgWkgxnzzKFLPQJhdf18QaKMhUYyzaSPwS0aExirWRk="; }
    { repo = "main"; name = "libffi"; version = "3.8.2-r0"; hash = "sha256-Ix14lXsmByvuF96rbPwmxq0zNqtSQ19HmtY6KvHm0dQ="; }
    { repo = "main"; name = "pcre2"; version = "10.49-r0"; hash = "sha256-A+/Qsp9/ON6xCpzLVPVuGWg+t6wn6x80fm29LlnqAA0="; }
    { repo = "main"; name = "libintl"; version = "1.0-r0"; hash = "sha256-0QahPj5oED06ghdAaq5hhiibrzUtDz0Q/CGTjS3YrbE="; }
    { repo = "main"; name = "libmount"; version = "2.42.3-r1"; hash = "sha256-oqb8aqt6WccOwGD1+4yVC+QtGgF5NL8y5d1phOqrFcw="; }
    { repo = "main"; name = "libblkid"; version = "2.42.3-r1"; hash = "sha256-nQ8kl2xXXFPBJSa24Hjt80yYDBU7yOXxwQU8vs5bjPo="; }
    { repo = "main"; name = "libeconf"; version = "0.8.3-r0"; hash = "sha256-zwiZ1J3tCmiR483xs3iH8uzXcpOv4djzy4k3djyD8YM="; }
    { repo = "main"; name = "zlib"; version = "1.4-r0"; hash = "sha256-0+MNASo0RSIrC0oo8dTZfOZzh/i0hWGSERFpbaF08N4="; }
    { repo = "community"; name = "opencore-amr"; version = "0.1.6-r1"; hash = "sha256-GLTj6xgt/Cm60/yM1xnQxmY6MFn0YXDzMg7IkhZKL90="; }
    { repo = "community"; name = "vo-amrwbenc"; version = "0.1.3-r3"; hash = "sha256-/Vn5V0M3P+P2purJ0Ve2+7aBZNqwv22t+wfpSRnUP1Y="; }
  ];
in
  stdenvNoCC.mkDerivation {
    pname = "imsd";
    inherit version;
    dontUnpack = true;
    nativeBuildInputs = [patchelf];

    installPhase = ''
      runHook preInstall
      # an APK is concatenated gzip'd tar segments (signature, control, data)
      unapk() { tar -xzf "$1" -C "$2" --exclude='.*' --warning=no-unknown-keyword; }

      sysroot=$out/lib/imsd/sysroot
      mkdir -p $sysroot
      for apk in ${lib.concatStringsSep " " alpine}; do unapk "$apk" $sysroot; done
      # only libraries are wanted from the sysroot
      rm -rf $sysroot/etc $sysroot/usr/share $sysroot/usr/bin $sysroot/bin $sysroot/sbin $sysroot/usr/sbin

      pkg=$(mktemp -d)
      unapk ${imsdApk} $pkg
      unapk ${imsdSystemdApk} $pkg

      install -Dm755 $pkg/usr/bin/imsd $out/bin/imsd
      install -Dm755 $pkg/usr/bin/imsd-dialerd $out/bin/imsd-dialerd
      install -Dm755 $pkg/usr/libexec/imsd-media $out/libexec/imsd/imsd-media
      install -Dm755 $pkg/usr/libexec/imsd-pcscf $out/libexec/imsd/imsd-pcscf
      install -Dm755 $pkg/usr/libexec/ims-pdn-up.sh $out/libexec/imsd/ims-pdn-up.sh
      install -Dm755 $pkg/usr/libexec/imsd-handover.sh $out/libexec/imsd/imsd-handover.sh
      install -Dm644 $pkg/usr/share/dbus-1/system.d/net.catcrafts.IMS1.conf -t $out/share/dbus-1/system.d
      install -Dm644 $pkg/usr/share/polkit-1/actions/net.catcrafts.IMS1.policy -t $out/share/polkit-1/actions
      # upstream's unit, for reference only - modules/volte.nix defines the real one
      install -Dm644 $pkg/usr/lib/systemd/system/imsd.service $out/share/doc/imsd/imsd.service.upstream
      install -Dm644 $pkg/etc/xdg/autostart/imsd-dialerd.desktop -t $out/etc/xdg/autostart

      # store paths instead of /usr in the scripts + the dialerd autostart
      for f in $out/libexec/imsd/*.sh $out/etc/xdg/autostart/imsd-dialerd.desktop; do
        substituteInPlace "$f" \
          --replace-quiet /usr/libexec/imsd-pcscf $out/libexec/imsd/imsd-pcscf \
          --replace-quiet /usr/libexec/imsd-handover.sh $out/libexec/imsd/imsd-handover.sh \
          --replace-quiet /usr/libexec/ims-pdn-up.sh $out/libexec/imsd/ims-pdn-up.sh \
          --replace-quiet /usr/bin/imsd-dialerd $out/bin/imsd-dialerd \
          --replace-quiet /usr/bin/imsd $out/bin/imsd
      done

      # musl runtime: interpreter + rpath for the binaries, rpath for every
      # bundled library except the loader (= musl libc) itself
      rpath=$sysroot/usr/lib:$sysroot/lib
      for b in $out/bin/imsd $out/bin/imsd-dialerd $out/libexec/imsd/imsd-media $out/libexec/imsd/imsd-pcscf; do
        patchelf --set-interpreter $sysroot/lib/ld-musl-aarch64.so.1 --set-rpath $rpath "$b"
      done
      find $sysroot -type f -name '*.so*' ! -name 'ld-musl-*' | while read -r so; do
        patchelf --set-rpath $rpath "$so"
      done
      runHook postInstall
    '';

    # the musl binaries must stay as they are - no glibc-side fixups
    dontPatchELF = true;
    dontStrip = true;

    meta = {
      description = "Userspace IMS/VoLTE daemon (catcrafts), release binaries with a bundled musl runtime";
      homepage = "https://forgejo.catcrafts.net/Catcrafts/imsd";
      license = lib.licenses.gpl3Only;
      platforms = ["aarch64-linux"];
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
    };
  }
