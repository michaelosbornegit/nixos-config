# Personal machines only (stratus, fractus), never mackerel. Secrets here come
# from groups/personal.yaml in nix-secrets, which only machines admitted with
# `osadmit --group personal` can open. Works on NixOS and nix-darwin; the host
# imports its own sops-nix module (see <host>/secrets.nix).
{
  config,
  inputs,
  pkgs,
  user,
  ...
}: let
  personal = "${inputs.nix-secrets}/groups/personal.yaml";
  cloudflareToken = config.sops.secrets.cloudflare-api-token.path;
  doopKey = config.sops.secrets.doop-key.path;
in {
  sops.secrets.cloudflare-api-token = {
    sopsFile = personal;
    owner = user;
  };

  # Exported to every zsh as DOOP_KEY, on purpose: local scripts read it from
  # the environment, and agents run them in non-interactive shells, which skip
  # .zshrc. Open shells keep the old value after a rotation.
  sops.secrets.doop-key = {
    sopsFile = personal;
    owner = user;
  };

  home-manager.users.${user} = {
    imports = [./koreader.nix];

    home.packages = [
      # Cloudflare CLI. The API token is handed to wrangler alone, not exported
      # to the shell. With no token yet, wrangler falls back to `wrangler login`.
      (pkgs.writeShellApplication {
        name = "wrangler";
        runtimeInputs = [pkgs.nodejs_24];
        text = ''
          if [ -s ${cloudflareToken} ]; then
            CLOUDFLARE_API_TOKEN="$(cat ${cloudflareToken})"
            export CLOUDFLARE_API_TOKEN
          fi
          exec npx --yes wrangler@latest "$@"
        '';
      })
    ];

    # .zshenv, so it runs for every zsh: keep it quiet and cheap.
    # The file always wins over an inherited DOOP_KEY, so a rotation reaches
    # every new shell; to try another key, export it inside the zsh.
    programs.zsh.envExtra = ''
      if [[ -s ${doopKey} ]]; then
        export DOOP_KEY="$(<${doopKey})"
      fi
    '';
  };
}
