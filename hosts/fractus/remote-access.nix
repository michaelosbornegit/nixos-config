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

  # nix-darwin links /etc/resolver/ts.net into the store, and tailscaled refuses
  # to follow a link out of that directory ("path escapes from parent"), so it
  # fails to set DNS. tailscaled writes its own resolver files; leave it to them.
  environment.etc."resolver/ts.net".enable = false;
}
