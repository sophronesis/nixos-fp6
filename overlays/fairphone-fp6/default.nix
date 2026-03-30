final: prev: {
  pil-squasher = final.callPackage ../../packages/pil-squasher {};
  firmware-fairphone-fp6 = final.callPackage ../../packages/firmware {};
  kernel-fairphone-fp6 = final.callPackage ../../packages/kernel {};
  pd-mapper = final.callPackage ../../packages/qrtr/pd-mapper.nix {};
  qmic = final.callPackage ../../packages/qrtr/qmic.nix {};
  qrtr = final.callPackage ../../packages/qrtr/qrtr.nix {};
  rmtfs = final.callPackage ../../packages/qrtr/rmtfs.nix {};
  tqftpserv = final.callPackage ../../packages/qrtr/tqftpserv.nix {};
  bootmac = final.callPackage ../../packages/bootmac {};
}
