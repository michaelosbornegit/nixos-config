# Every Mac and NixOS host trusts the other machines' host keys, so SSH
# between them never prompts. Names cover Tailscale MagicDNS (`stratus`) and
# the LAN (`stratus.local`).
{lib, ...}: let
  keys = import ./ssh-keys.nix;
in {
  programs.ssh.knownHosts =
    lib.mapAttrs (name: key: {
      hostNames = [name "${name}.local"];
      publicKey = key;
    })
    keys.hosts;
}
