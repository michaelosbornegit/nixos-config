# mackerel: work MacBook.
{user, ...}: {
  imports = [../darwin-common/configuration.nix];

  # No networking names here: IT names this Mac (Jamf Setup Manager template),
  # and renaming a managed machine is theirs to do. osupgrade finds this config
  # through ~/.config/nixos-config/host instead (see darwin-common/osupgrade.nix).

  system.defaults.dock.persistent-apps = [
    {app = "/Applications/Google Chrome.app";}
    {app = "/Applications/Slack.app";}
    {app = "/Applications/ChatGPT.app";}
    {app = "/Applications/Claude.app";}
    {app = "/Applications/Granola.app";}
    {app = "/Applications/Spotify.app";}
  ];

  # Work-only apps, on top of the shared casks in darwin-common/homebrew.nix
  # (same rule: self-updating casks only).
  homebrew.casks = ["notion"];

  # Tailscale, outbound only, so the personal machines are reachable away from
  # home (`ssh stratus`; .local names only resolve on the home LAN). Join once with
  #   sudo tailscale up --shields-up --advertise-tags=tag:work
  # Shields-up refuses every incoming connection on this Mac, and the tailnet
  # policy lets tag:work reach SSH on the personal machines and nothing else,
  # with nothing allowed to reach tag:work. To cut it off: remove the device in
  # the Tailscale admin console (and drop this line).
  services.tailscale.enable = true;

  home-manager.users.${user}.imports = [
    ./home.nix
    ./vercel-ai-gateway.nix
    ./vercel-ai-gateway-toggle.nix
  ];
}
