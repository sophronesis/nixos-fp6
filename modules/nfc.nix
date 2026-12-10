# NFC reading: the Samsung S3NRN4V on i2c1 (kernel batch K1: s3fwrn5 driver +
# dts node + NFC/NCI config) driven by neard (2026-12-02). no card emulation
# or payments - linux has no wallet stack for that.
{pkgs, ...}: {
  services.neard = {
    enable = true;
    # power the adapter when it appears, so tags read without a manual
    # `nfctool -1 -p`; polling only runs while something asks for it
    settings.General.DefaultPowered = true;
  };
  # nfctool (adapter list/poll/power) for testing
  environment.systemPackages = [pkgs.neard];
}
