# SSH in from the other machines, over the LAN or Tailscale only. Keys only:
# no passwords, no root login.
{user, ...}: let
  keys = import ../ssh-keys.nix;
in {
  services.openssh = {
    enable = true;
    # Not open on every interface; the firewall rules below pick which.
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  users.users.${user}.openssh.authorizedKeys.keys = builtins.attrValues keys.users;

  # Log in once with `sudo tailscale up`; it stays joined after that.
  services.tailscale = {
    enable = true;
    # Opens Tailscale's UDP port so peers connect directly, not via relays.
    openFirewall = true;
  };

  # Answers to stratus.local on the LAN, so machines off Tailscale (mackerel)
  # can still reach it at home. Macs do this out of the box.
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    settings.publish = {
      disable-publishing = false;
      publish-addresses = true;
    };
  };

  # LAN: SSH only. Tailscale: every port, so the tailnet policy is the one gate
  # (it lets tag:work, i.e. mackerel, in; see hosts/mackerel/configuration.nix).
  networking.firewall = {
    interfaces.enp4s0.allowedTCPPorts = [22];
    trustedInterfaces = ["tailscale0"];
  };
}
