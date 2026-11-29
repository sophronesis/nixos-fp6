{pkgs, ...}:
# neovim like on fw16: the AstroNvim config itself is synced from fw16's
# ~/.config/nixos/stow/.config/nvim into /home/sph/.config/nvim (lazy.nvim
# fetches the plugins on first start). this provides the tools it expects -
# the same set fw16's modules/pkgs.nix carries "for nvim".
{
  programs.neovim = {
    enable = true;
    defaultEditor = true;
  };
  environment.systemPackages = with pkgs; [
    ripgrep # telescope / grep pickers
    fd # file pickers
    gcc # nvim-treesitter compiles its parsers
    gdu # AstroNvim's disk-usage toggle
    bottom # AstroNvim's process-viewer toggle
    marksman # markdown LSP (mason binaries don't run on NixOS)
  ];
}
