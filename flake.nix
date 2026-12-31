{
  description = "Michael's NixOS and nix-darwin configurations";

  inputs = {
    # Primary package set: unstable by default on every host.
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    slippi = {
      url = "github:lytedev/slippi-nix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    beammp = {
      url = "github:michaelosbornegit/beammp-nixos-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Official Claude Desktop Linux beta, packaged for Nix. Pinned to the audited
    # commit: the flake auto-bumps hourly with no review, so update deliberately.
    claude-desktop = {
      url = "github:poeck/claude-desktop-nix-flake/55ba585546fe222bf18f391a98c1ee60f79684d2";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    aut = {
      url = "git+https://github.com/wxr-station/aut?ref=main";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    tam = {
      # Not main: its version number is a placeholder. Each release, with its real
      # version, is the tip of released.
      url = "git+https://github.com/wxr-station/tam?ref=released";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Secrets: sops-nix decrypts them at activation into /run/secrets. The
    # encrypted files live in the private nix-secrets repo, which osupgrade
    # fetches as you before the root rebuild (same as aut).
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-secrets = {
      url = "git+https://github.com/michaelosbornegit/nix-secrets?ref=main";
      flake = false;
    };

    # Rex (Superlogical): prebuilt release binary plus a home-manager module.
    # The channel URL always serves the newest stable release, but flake.lock
    # records that release's own fixed URL, so `nix flake update rex` is what
    # moves it.
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Track Home Manager master with nixos-unstable; release branches are only
    # for stable Nixpkgs channels.
    home-manager = {
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Darwin
    nix-darwin = {
      url = "github:LnL7/nix-darwin/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Installs and manages Homebrew itself, so casks need no manual brew install.
    nix-homebrew.url = "github:zhaofengli/nix-homebrew";
    # Pinned Homebrew taps. brew reads these instead of its online package
    # list, so a cask that evaluates here also installs. homebrew-cask is also
    # read at eval time to check every cask self-updates. Add a new cask with
    # `nix flake update homebrew-cask`.
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };
  };

  outputs = {
    nixpkgs,
    nix-darwin,
    ...
  } @ inputs: let
    systems = [
      "aarch64-linux"
      "x86_64-linux"
      "aarch64-darwin"
      "x86_64-darwin"
    ];
    forAllSystems = nixpkgs.lib.genAttrs systems;
  in {
    # Formatter for your nix files, available through 'nix fmt'
    formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.alejandra);

    nixosConfigurations = {
      stratus = nixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit inputs;
          user = "resonatortune";
          stateVersion = "25.05";
        };
        modules = [
          ./hosts/stratus/configuration.nix
        ];
      };
      vm = nixpkgs.lib.nixosSystem {
        specialArgs = {
          inherit inputs;
          user = "resonatortune";
          stateVersion = "25.05";
        };
        modules = [
          ./hosts/vm/configuration.nix
        ];
      };
    };

    darwinConfigurations = {
      # work MacBook
      mackerel = nix-darwin.lib.darwinSystem {
        specialArgs = {
          inherit inputs;
          flakeHost = "mackerel";
          user = "mosborne";
          stateVersion = 6;
          homeStateVersion = "25.05";
        };
        modules = [
          ./hosts/mackerel/configuration.nix
        ];
      };
      # personal MacBook
      fractus = nix-darwin.lib.darwinSystem {
        specialArgs = {
          inherit inputs;
          flakeHost = "fractus";
          user = "resonatortune";
          stateVersion = 6;
          homeStateVersion = "26.05";
        };
        modules = [
          ./hosts/fractus/configuration.nix
        ];
      };
    };
  };
}
