# PIA's own Mac app, logged in from the same sops credentials stratus uses
# (groups/personal.yaml in nix-secrets), so it never asks for a password.
# The first launch still needs macOS's one-time approval of PIA's network
# extension; nothing can click that for you.
{
  config,
  inputs,
  lib,
  user,
  ...
}: let
  personal = "${inputs.nix-secrets}/groups/personal.yaml";
  # piactl's login file: username on line 1, password on line 2.
  loginFile = config.sops.templates."pia-login".path;
  piactl = "/usr/local/bin/piactl";
in {
  homebrew.casks = ["private-internet-access"];

  sops.secrets.pia-username.sopsFile = personal;
  sops.secrets.pia-password.sopsFile = personal;
  sops.templates."pia-login" = {
    owner = user;
    mode = "0400";
    content = ''
      ${config.sops.placeholder.pia-username}
      ${config.sops.placeholder.pia-password}
    '';
  };

  # After sops writes the login file (its install script is mkAfter in
  # postActivation). The PIA daemon keeps the login, so this only does work
  # the first time or after a logout. Never fails the rebuild.
  system.activationScripts.postActivation.text = lib.mkOrder 2000 ''
    if [ -x ${piactl} ] && [ -r ${loginFile} ]; then
      if out="$(sudo -u ${user} ${piactl} login ${loginFile} 2>&1)"; then
        echo "PIA: logged in"
      else
        case "$out" in
          *"Already logged"*) ;;
          *) echo "PIA: login skipped: $out" >&2 ;;
        esac
      fi
    fi
  '';
}
