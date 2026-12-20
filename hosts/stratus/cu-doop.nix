# cu doop: Cumulus's Doop watcher, as a systemd user service on stratus only
# (one machine may run it). It turns @cu comments on Doop into tasks, which
# open as tabs through the Rex server here. Running as a service, it outlives
# any terminal tab and starts again after a reboot (linger is on, rex.nix).
#
# Log:      journalctl --user -u cu-doop -f
# Restart:  systemctl --user restart cu-doop
#
# It runs straight from the main cumulus clone, so a pull there (cu merge does
# one) changes its code. cu-doop-reload watches the clone's main branch and
# restarts the watcher when it moves, so a merged change runs at once. A
# restart that comes before bun install finishes fails and is retried.
{
  config,
  pkgs,
  ...
}: let
  home = config.home.homeDirectory;
  clone = "${home}/development/repos/cumulus";
in {
  systemd.user.services.cu-doop = {
    Unit = {
      Description = "Cumulus Doop watcher (cu doop)";
      # New tasks open as Rex tabs, so it wants the Rex server up first.
      After = ["rex.service"];
      Wants = ["rex.service"];
      # Keep retrying however often it fails (no network yet, Rex restarting).
      StartLimitIntervalSec = 0;
    };
    Service = {
      WorkingDirectory = clone;
      ExecStart = "${clone}/bin/cu doop";
      # A unit starts with a bare PATH, and the watcher hands its own PATH on to
      # every task tab it opens: give it the login shell's (bun, cu, claude,
      # git, gh, rex). Set outright, as the user manager's own PATH is only
      # filled in once the desktop session starts.
      Environment = [
        "PATH=${home}/.local/bin:/run/wrappers/bin:${home}/.nix-profile/bin:/etc/profiles/per-user/${config.home.username}/bin:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"
      ];
      # It is the user's own watcher, never a task's.
      UnsetEnvironment = ["CU_TASK" "CU_APP" "CU_HARNESS" "CU_REX"];
      Restart = "always";
      RestartSec = 30;
    };
    Install.WantedBy = ["default.target"];
  };

  # Restarts the watcher when the clone's main branch moves (a pull), so it
  # runs the new code. try-restart: does nothing if it was stopped by hand.
  systemd.user.paths.cu-doop-reload = {
    Unit.Description = "Restart cu doop when the cumulus clone's main moves";
    Path.PathChanged = "${clone}/.git/refs/heads/main";
    Install.WantedBy = ["default.target"];
  };
  systemd.user.services.cu-doop-reload = {
    Unit.Description = "Restart cu doop after a pull";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl --user try-restart cu-doop.service";
    };
  };
}
