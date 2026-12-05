# SSH in from the other machines (macOS Remote Login), keys only, and
# Tailscale for reaching stratus from anywhere.
{user, ...}: let
  keys = import ../ssh-keys.nix;
in {
  services.openssh = {
    enable = true;
    extraConfig = ''
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PermitRootLogin no
    '';
  };

  users.users.${user}.openssh.authorizedKeys.keys = builtins.attrValues keys.users;

  # Open-source tailscaled (CLI, no menu-bar app). Log in once with
  # `sudo tailscale up`; it stays joined after that.
  services.tailscale.enable = true;
}
