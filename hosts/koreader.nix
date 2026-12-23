# koreader-settings: compares, captures and installs the KOReader settings kept in
# dotfiles/koreader (see its README). Runs from the checkout, because capture
# writes there.
{
  config,
  pkgs,
  ...
}: {
  home.packages = [
    (pkgs.writeShellApplication {
      name = "koreader-settings";
      runtimeInputs = [pkgs.python3 pkgs.android-tools];
      text = ''
        repo="''${NIXOS_CONFIG_REPO:-${config.home.homeDirectory}/development/repos/nixos-config}"
        exec python3 "$repo/dotfiles/koreader/koreader-settings.py" "$@"
      '';
    })
  ];
}
