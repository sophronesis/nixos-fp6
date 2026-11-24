# agenix recipient map - `agenix -e sim-pin.age` uses this
# recipients: fp6-nixos ssh host key + sph@sphFW16Nixos user key
let
  fp6-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfVYcKMqX+Ts3jdNFLuyeBWnzHfrD3k/jF2qlHEFtfz root@fp6-nixos";
  sph = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1";
in {
  "sim-pin.age".publicKeys = [fp6-host sph];
}
