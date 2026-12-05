# Rex server on stratus: your personal server, running as you (a systemd user
# service), so the Rex app on a Mac can open sessions here that survive
# disconnects. Nothing listens on the network: the app reaches it over SSH
# (Add Remote Host… → ssh://stratus, or ssh://stratus.local at home).
{
  inputs,
  user,
  ...
}: {
  # Keep the user service (and its sessions) running at boot and after
  # logout, instead of only while you're logged in at the desk.
  users.users.${user}.linger = true;

  home-manager.users.${user} = {
    imports = [inputs.rex.homeManagerModules.default];

    programs.rex = {
      enable = true;
      # The guard lives in ~/.ssh/config through home-manager's programs.ssh,
      # which this config doesn't use. Off, so it doesn't warn.
      sshGuard = false;
    };

    services.rex.enable = true;
  };
}
