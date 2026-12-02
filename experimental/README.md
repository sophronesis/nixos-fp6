# experimental

things that are not part of the nixos config. nothing in `flake.nix`,
`hosts/` or `modules/` imports this folder. nothing here is built,
installed or run on boot.

| folder | what | state |
|---|---|---|
| [`boot_n2a/`](boot_n2a/) | switch nixos (slot A) -> android (slot B) from the running nixos by redoing abl's `SetActiveSlot` (partition tables on 4 luns + UFS boot lun), then reboot to the bootloader | prototype. read-only parts tested, **write path never run**. EDL risk, read its README first |
