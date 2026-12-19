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

  # A Doop agent key, exported to interactive shells as DOOP_KEY for scripts
  # that push to Doop from a local checkout (CI has its own copy).
  sops.secrets.doop-key = {
    sopsFile = personal;
    owner = user;
  };

  home-manager.users.${user} = {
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

    programs.zsh.initContent = ''
      if [[ -s ${doopKey} ]]; then
        export DOOP_KEY="$(<${doopKey})"
      fi
    '';
  };
}
