# Every Mac and NixOS host trusts the other machines' host keys, so SSH
# between them never prompts. Names cover Tailscale MagicDNS (`stratus`) and
# the LAN (`stratus.local`).
{lib, ...}: let
  keys = import ./ssh-keys.nix;
  # The account on every personal machine. mackerel's own user is different
  # (mosborne), so without this `ssh stratus` from there sends the wrong name.
  loginUser = "resonatortune";
  names = name: [name "${name}.local"];
in {
  programs.ssh = {
    knownHosts =
      lib.mapAttrs (name: key: {
        hostNames = names name;
        publicKey = key;
      })
      keys.hosts;

    extraConfig = lib.concatMapStrings (name: ''
      Host ${lib.concatStringsSep " " (names name)}
        User ${loginUser}
    '') (builtins.attrNames keys.hosts);
  };
}
