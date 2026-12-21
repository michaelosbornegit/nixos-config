# Home Manager configuration for stratus. The lazy GUI app launchers live in
# lazy-apps.nix, the Roblox launchers in roblox.nix and the cu doop service in
# cu-doop.nix.
{
  inputs,
  pkgs,
  user,
  ...
}: let
  gamemoderun = "${pkgs.gamemode}/bin/gamemoderun";
in {
  imports = [
    inputs.slippi.homeManagerModules.default
    {
      # Point the launcher at your local Melee ISO; adjust if stored elsewhere.
      slippi-launcher.isoPath = "/home/${user}/Documents/Super Smash Bros. Melee (v1.02).iso";
    }
    ./lazy-apps.nix
    ./roblox.nix
    ./osadmit.nix
    ./cu-doop.nix
  ];

  home = {
    homeDirectory = "/home/${user}";

    packages = with pkgs; [
      # packages
      gh
      esptool # for interacting with esp32 boards
      sox # audio recording for Claude Code's /voice mode
      # The Desk Buddy window (agent count over Game of Life), run on demand.
      # Just the package: deskbuddy.enable would also start the serial bridge.
      inputs.aut.packages.${pkgs.stdenv.hostPlatform.system}.deskbuddy-emulator
      # apps
      # prusa-slicer
      # mongodb-compass
      # code-cursor
      # windsurf
      appimage-run
      # Default browser (mimeapps.list points at google-chrome.desktop), so a
      # normal package rather than a lazy app: links open without a build.
      google-chrome
      # games/fun
      # ollama-cuda # takes forever to install, so not included in normal builds
      vlc
      ghostty
      gnomeExtensions.just-perfection
      gnomeExtensions.quick-settings-audio-panel
      gnomeExtensions.notification-timeout
    ];

    file = {
      ".config/mimeapps.list".source = ../../dotfiles/.config/mimeapps.list;
      ".config/mimeapps.list".force = true;
    };
  };

  # Nicely reload system units when changing configs
  systemd.user.startServices = "sd-switch";

  programs = {
    # personal email
    git.settings.user.email = "resonatortune@gmail.com";

    zsh.shellAliases = {
      melee = "${gamemoderun} nix run github:lytedev/slippi-nix#slippi-launcher";
      gopher64 = "flatpak install -y flathub io.github.gopher64.gopher64 && \
                  ${gamemoderun} flatpak run io.github.gopher64.gopher64";
    };
  };

  gtk = {
    enable = true;
    gtk4.theme = null;
    iconTheme = {
      package = pkgs.papirus-icon-theme;
      name = "Papirus";
    };
  };

  dconf.settings = {
    "org/gnome/shell" = {
      disable-user-extensions = false;
      enabled-extensions = [
        "just-perfection-desktop@just-perfection"
        # Retrying with upstream v103 after v102 triggered a GNOME Shell 50.2
        # libgvc crash. Remove this UUID first if the login crash returns.
        "quick-settings-audio-panel@rayzeq.github.io"
        "notification-timeout@chlumskyvaclav.gmail.com"
      ];
    };

    "org/gnome/shell/keybindings".show-screenshot-ui = [
      "Print"
      "<Super><Shift>s"
    ];

    "org/gnome/shell/extensions/just-perfection" = {
      animation = 4;
      double-super-to-appgrid = false;
    };

    # GNOME keeps banners up while idle and never times out critical ones;
    # hide every banner after a few seconds regardless.
    "org/gnome/shell/extensions/notification-timeout" = {
      timeout = 5000;
      ignore-idle = true;
      always-normal = true;
    };

    # GNOME turns the screen back on for every notification that shows on the
    # lock screen, so overnight agent runs kept waking the monitor. Keep
    # notifications off the lock screen; they still collect in the tray.
    "org/gnome/desktop/notifications".show-in-lock-screen = false;

    "org/gnome/desktop/interface" = {
      enable-animations = true;
      icon-theme = "Papirus";
    };
  };
}
