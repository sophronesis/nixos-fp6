# TODO

## reboot-to-bootloader (userspace)

enable `reboot bootloader` / `systemctl --reboot-argument=bootloader reboot` to drop straight into fastboot without BCB misc writes.

**kernel config** (add to `packages/kernel/default.nix` sed patches):
- `CONFIG_NVMEM_REBOOT_MODE=y`
- `CONFIG_NVMEM_SPMI_SDAM=y`

**how it works**: reboot(2) syscall with cmd "bootloader" -> kernel reboot_mode_notify writes 0x02 to SDAM nvmem cell -> XBL reads SDAM at boot, drops to fastboot. instant, no 18-60s BCB delay.

**DTS**: already wired in `pmk8550.dtsi` (reboot-mode node with mode-bootloader = <0x02>, nvmem-cells = <&reboot_reason>). no patches needed.

**deploy steps** (risk: new kernel hash):
1. re-add the two sed lines in `packages/kernel/default.nix`
2. `nix build .#boot-image-minimal` on laptop
3. back up current boot_b via adb/magisk dd
4. `./update-boot.sh` to flash new boot.img to boot_b
5. reboot, test `reboot bootloader` from NixOS
6. rollback plan: `fastboot flash boot_b nixos-images/boot-v3-fixed.img`

**why not now**: pmos also disables these configs (fp6 users use volume keys or BCB). current BCB approach works in 18s once BCB-primed. not urgent.
