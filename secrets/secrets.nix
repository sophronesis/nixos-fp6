# agenix recipient map - `agenix -e <name>.age` uses this
# recipients: fp6-nixos ssh host key + sph@sphFW16Nixos user key
let
  fp6-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPTi+iPV8I2B6/FPQmxlzkS50vD+Ow6N20tAOOkwR8qG root@fp6-nixos";
  sph = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1";
in {
  "sim-pin.age".publicKeys = [fp6-host sph];
  # NetworkManager env file: WLAN_SSID, WLAN_SSID_5G, WLAN_PSK
  "wifi.age".publicKeys = [fp6-host sph];
  # sph's password hash (mkpasswd -m yescrypt) for hashedPasswordFile
  "sph-password.age".publicKeys = [fp6-host sph];
}
