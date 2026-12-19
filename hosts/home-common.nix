# This is your home-manager configuration file
# Use this to configure your home environment (it replaces ~/.config/nixpkgs/home.nix)
{
  lib,
  config,
  pkgs,
  inputs,
  user,
  stateVersion,
  ...
}: let
  # Path to dotfiles in the repo - symlinks point here so edits flow back to git
  dotfilesPath = "${config.home.homeDirectory}/development/repos/nixos-config/dotfiles";

  # VS Code extensions. Also installed on any host opened over Remote-SSH
  # (remote.SSH.defaultExtensions), since that server keeps its own extension
  # folder (~/.vscode-server/extensions) separate from the desktop app's.
  vscodeExtensions = with pkgs.vscode-extensions; [
    ms-azuretools.vscode-containers
    ms-vscode-remote.remote-ssh
    ms-vscode-remote.remote-containers
    jnoortheen.nix-ide
    ms-python.python
    mechatroner.rainbow-csv
    github.vscode-pull-request-github
    dbaeumer.vscode-eslint
    eamodio.gitlens
    johnpapa.vscode-peacock
    mkhl.direnv
    ms-python.vscode-pylance
    anthropic.claude-code
  ];
  # Remote-* extensions run on the local machine only, so they're not sent to remotes.
  vscodeRemoteExtensions =
    map (e: e.vscodeExtUniqueId)
    (lib.filter (e: e.vscodeExtPublisher != "ms-vscode-remote") vscodeExtensions);

  # Skills published from this (public) repo. Each is linked individually so
  # ~/.claude/skills and ~/.codex/skills stay real directories: anything tools
  # write there (skill sync, Codex .system/, work skills) never lands in git.
  # To publish a skill, move it into dotfiles/skills/ and add it here and to
  # the .gitignore allowlist. Retired skills live in dotfiles/skills-archive/,
  # which is never linked anywhere.
  publicSkills = [ ];
  skillLinks = dir:
    lib.listToAttrs (map (name: {
        name = "${dir}/${name}";
        value.source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/skills/${name}";
      })
      publicSkills);

  # Puts every tool's hooks into ~/.claude/settings.json and ~/.codex/hooks.json,
  # one installer after another. Each merges only its own entries, so they share
  # both files, and each comes from the tool itself, so hooks follow the latest
  # aut, Rex and tint without a copy kept here. Runs on every switch (see
  # activation.agentHooks) and by hand. One failing installer doesn't stop the rest.
  agentHooksSync = pkgs.writeShellApplication {
    name = "agent-hooks-sync";
    runtimeInputs = [config.services.aut.package pkgs.jq pkgs.coreutils];
    text = ''
      failed=0
      step() {
        local name="$1"
        shift
        if ! "$@"; then
          echo "agent-hooks-sync: $name failed, carrying on" >&2
          failed=1
        fi
      }

      # aut first: it also turns a hooks.json that nix used to link, read-only,
      # into a regular file the others can write.
      hook="${config.xdg.dataHome}/aut/bin/aut-hook"
      step "aut (Claude)" aut install-hooks claude "$hook"
      step "aut (Codex)" aut install-hooks codex "$hook"

      tint="${dotfilesPath}/ghostty-tint/install-hooks.sh"
      step "Ghostty tint (Claude)" "$tint" claude
      step "Ghostty tint (Codex)" "$tint" codex

      # Rex comes from Homebrew on Macs and from its Home Manager module on
      # stratus; machines without it are skipped. Session naming is off: Cumulus
      # names its own tabs, and the instruction would rename its shared sessions.
      rex="$(PATH="$PATH:/opt/homebrew/bin:$HOME/.nix-profile/bin:/etc/profiles/per-user/$(id -un)/bin" command -v rex || true)"
      if [ -n "$rex" ]; then
        step "Rex" "$rex" --autostart=false --color=never skill setup --session-naming=false
      else
        echo "agent-hooks-sync: rex not installed, skipping its hooks"
      fi

      exit "$failed"
    '';
  };

  # Subset of ~/.claude/settings.json managed from here, deep-merged on every
  # switch. The file itself stays unmanaged so Claude Code can keep writing it;
  # keys that change often (model, effort level) and anything work-specific
  # (org plugin marketplaces) are deliberately left out. Plugins are only ever
  # switched on here, never off.
  claudeSettings = {
    theme = "light";
    tui = "fullscreen";
    alwaysThinkingEnabled = true;
    autoCompactEnabled = true;
    voiceEnabled = true;
    voice = {
      enabled = true;
      mode = "hold";
    };
    statusLine = {
      type = "command";
      command = "bash ${config.home.homeDirectory}/.claude/statusline-command.sh";
    };
    extraKnownMarketplaces = {
      claude-plugins-official.source = {
        source = "github";
        repo = "anthropics/claude-plugins-official";
      };
      local-mods.source = {
        source = "directory";
        path = "${dotfilesPath}/claude-mods";
      };
    };
    enabledPlugins = {
      "skill-creator@claude-plugins-official" = true;
      "activity-indicator@local-mods" = true;
    };
  };

  # Keeps dotfiles/rex/host-suffix.lua running against this machine's Rex server: it
  # appends "@<host>" to every session label, so the Rex window title names the
  # machine a session runs on. Rex has no session hook in init.lua (rex.on only works
  # in `rex do` scripts), so a launchd agent / systemd user service keeps it alive.
  # It acts on Rex events, plus one session.list a minute to catch misses and notice a
  # restarted server. Host: osupgrade's host file on the
  # Macs, else the short hostname. --autostart=false: never start a Rex server itself.
  rexHostSuffix = pkgs.writeShellScript "rex-host-suffix" ''
    # launchd appends stderr to this log forever: start it afresh once it passes 1 MB.
    log="$HOME/Library/Logs/rex-host-suffix.log"
    if [ -f "$log" ] && [ "$(${pkgs.coreutils}/bin/stat -c %s "$log")" -gt 1048576 ]; then : > "$log"; fi
    # A systemd user unit or launchd agent starts with a bare PATH: name rex's homes outright.
    export PATH="$PATH:/opt/homebrew/bin:$HOME/.nix-profile/bin:/etc/profiles/per-user/${config.home.username}/bin"
    if [ -r "$HOME/.config/nixos-config/host" ]; then
      host="$(<"$HOME/.config/nixos-config/host")"
    else
      host="$(${pkgs.coreutils}/bin/uname -n)"; host="''${host%%.*}"
    fi
    exec rex --autostart=false do ${dotfilesPath}/rex/host-suffix.lua --all host="$host"
  '';
  hasRex = pkgs.stdenv.hostPlatform.isDarwin || (config.programs ? rex && config.programs.rex.enable);
in {
  imports = [inputs.aut.homeManagerModules.default];

  launchd.agents.rex-host-suffix = lib.mkIf (pkgs.stdenv.hostPlatform.isDarwin && hasRex) {
    enable = true;
    config = {
      ProgramArguments = ["${rexHostSuffix}"];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30; # Rex not up yet (login, update): retry every 30 s
      ProcessType = "Background";
      StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/rex-host-suffix.log";
    };
  };
  systemd.user.services.rex-host-suffix = lib.mkIf (pkgs.stdenv.hostPlatform.isLinux && hasRex) {
    Unit = {
      Description = "Append @<host> to Rex session labels";
      After = ["rex.service"];
      PartOf = ["rex.service"]; # a restarted Rex server restarts this too
    };
    Service = {
      ExecStart = "${rexHostSuffix}";
      Restart = "always";
      RestartSec = 30;
    };
    Install.WantedBy = ["default.target"];
  };

  # aut (github.com/michaelosbornegit/aut) records Claude Code and Codex
  # sessions and turns into ~/.local/share/aut/aut.db. The module runs the
  # collector and installs the hook script; agent-hooks-sync registers it.
  services.aut = {
    enable = true;
    claude.registerHooks = false;
  };

  home = {
    username = "${user}";
    sessionPath = ["$HOME/.local/bin"];

    file =
      {
        # mkOutOfStoreSymlink rather than a store copy so theme and keybind tweaks
        # take effect on Ghostty reload and flow back to git, with no rebuild.
        ".config/ghostty/config".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/.config/ghostty/config";
        # Rex keybinds, read by the Rex server on each machine. Out-of-store so
        # edits apply on `rex config reload` with no rebuild. App-only settings
        # (Settings > Terminal > Colors, etc.) live in macOS defaults instead:
        # see darwin-common/defaults.nix.
        ".config/rex/init.lua".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/.config/rex/init.lua";
        # AI coding assistant instructions - using mkOutOfStoreSymlink so edits flow back to git
        ".claude/CLAUDE.md".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/AGENTS.md";
        ".codex/AGENTS.md".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/AGENTS.md";
        ".gitlab/duo/AGENTS.md".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/AGENTS.md";
        # Tints the Ghostty background to show Claude Code and Codex state: green
        # while it works, rose while it waits on you. agent-hooks-sync installs its
        # hooks; see dotfiles/ghostty-tint/README.md. Colours are tuned in the .conf;
        # edits flow back to git.
        ".claude/ghostty-bg".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/ghostty-bg";
        ".claude/ghostty-bg.conf".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/ghostty-bg.conf";
        # cu, from the cumulus clone. Out-of-store so it follows the clone with no
        # rebuild; ~/.local/bin comes before macOS's own /usr/bin/cu.
        ".local/bin/cu".source = config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/development/repos/cumulus/bin/cu";
        # Claude Code status line (settings.json's statusLine.command points here).
        ".claude/statusline-command.sh".source = config.lib.file.mkOutOfStoreSymlink "${dotfilesPath}/statusline-command.sh";
      }
      // skillLinks ".claude/skills"
      // skillLinks ".codex/skills";

    packages = with pkgs; [
      zsh-forgit # zsh forgit integration
      zsh-fzf-tab # zsh fzf tab completion
      ripgrep # for searching
      ripgrep-all # for searching all file types
      fd # for file finding
      bat # for file previewing
      wget # for wgetting
      jq # used by the Claude status line script
      agentHooksSync
      nodejs_24
      pnpm
      bun
      (writeShellApplication {
        name = "vercel";
        runtimeInputs = [nodejs_24];
        text = ''
          exec npx --yes vercel@latest "$@"
        '';
      })
      # wrangler (Cloudflare CLI) is personal-only, with its token: ./personal.nix
      # Open Search and open files by contents in VSCode
      (writeShellApplication {
        name = "textsearch";
        runtimeInputs = [ripgrep-all fzf bat vscode];
        text = ''
          RG_PREFIX="rga --column --line-number --no-heading --color=always --smart-case"
          INITIAL_QUERY="''${*:-}"
          fzf --ansi --disabled --query "$INITIAL_QUERY" \
              --bind "start:reload:$RG_PREFIX {q}" \
              --bind "change:reload:sleep 0.1; $RG_PREFIX {q} || true" \
              --delimiter : \
              --preview 'bat --color=always {1} --highlight-line {2}' \
              --preview-window 'right,50%,border-left,+{2}+3/3,~3' \
              --bind 'enter:become(code --goto {1}:{2})'
        '';
      })
      # Search and open files by name in VSCode
      (writeShellApplication {
        name = "filesearch";
        runtimeInputs = [fd fzf vscode];
        text = ''
          INITIAL_QUERY="''${*:-}"
          result=$(fd | fzf --query "$INITIAL_QUERY")
          if [ -n "$result" ]; then
            code "$result"
          fi
        '';
      })
    ];

    sessionVariables = {
      # Suppress zoxide's doctor warning — it complains about not being last in .zshrc,
      # but home-manager controls the order and nothing after it overrides the cd function.
      _ZO_DOCTOR = "0";
      npm_config_yes = "true";
    };

    activation.claudeSettings = lib.hm.dag.entryAfter ["writeBoundary"] ''
      settings="$HOME/.claude/settings.json"
      run mkdir -p "$HOME/.claude"
      [ -s "$settings" ] || run sh -c "echo '{}' > '$settings'"
      tmp="$(mktemp)"
      if ${pkgs.jq}/bin/jq --argjson managed ${lib.escapeShellArg (builtins.toJSON claudeSettings)} '. * $managed' "$settings" > "$tmp"; then
        run cp "$tmp" "$settings"
      else
        echo "claudeSettings: $settings is not valid JSON, leaving it untouched" >&2
      fi
      rm -f "$tmp"
    '';

    # Keep Codex configuration writable while merging just the status-line settings.
    activation.codexStatusLine = lib.hm.dag.entryAfter ["writeBoundary"] ''
      run ${pkgs.python3.withPackages (ps: [ps.tomlkit])}/bin/python \
        ${dotfilesPath}/codex-statusline/configure.py \
        "$HOME/.codex/config.toml" ${pkgs.python3}/bin/python \
        ${dotfilesPath}/codex-statusline/provider.py
    '';

    # After linkGeneration, so a hooks.json nix used to link is already gone.
    # Never fails the switch: a broken installer only warns.
    activation.agentHooks = lib.hm.dag.entryAfter ["linkGeneration" "claudeSettings"] ''
      run ${agentHooksSync}/bin/agent-hooks-sync || echo "agent-hooks-sync: some hooks weren't installed; run agent-hooks-sync to retry" >&2
    '';

    # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
    inherit stateVersion;
  };

  # PROGRAMS
  programs = {
    # System info summary (neofetch's upstream is archived).
    fastfetch.enable = true;

    starship = {
      enable = true;
      enableZshIntegration = true;
      settings = {
        add_newline = true;
        command_timeout = 500;
        # Explicit modules avoid scanning for unrelated language and cloud tools.
        # Keep the first line left-aligned so terminal resizing can reflow it.
        format = "$time$username$hostname$directory$git_branch$git_status$nodejs$python$cmd_duration$status$jobs$nix_shell$direnv$line_break$character";
        username = {
          format = "[ $user@]($style)";
          style_user = "fg:#ffffff bg:#30343b";
          style_root = "fg:#ffffff bg:#30343b";
        };
        hostname = {
          ssh_only = true;
          format = "[$hostname ]($style)";
          style = "fg:#ffffff bg:#30343b";
        };
        directory = {
          format = "[ $path ]($style)";
          style = "fg:#ffffff bg:#086fe0";
        };
        git_branch = {
          format = "[ $branch ]($style)";
          style = "fg:#ffffff bg:#28743d";
        };
        git_status = {
          format = "[($all_status$ahead_behind )]($style)";
          style = "fg:#ffffff bg:#28743d";
          modified = "!$count";
          staged = "+$count";
          untracked = "?$count";
          deleted = "x$count";
          ahead = "^$count";
          behind = "v$count";
          diverged = "^\${ahead_count}v$behind_count";
        };
        nodejs = {
          symbol = "node ";
          format = "[ $symbol$version ]($style)";
          style = "fg:#ffffff bg:#488254";
        };
        python = {
          symbol = "py ";
          format = "[ $symbol$version( $virtualenv) ]($style)";
          style = "fg:#ffffff bg:#7652bf";
        };
        time = {
          disabled = false;
          time_format = "%I:%M:%S %p";
          format = "[ $time ]($style)";
          style = "fg:#ffffff bg:#70767f";
        };
        cmd_duration = {
          min_time = 2000;
          format = "[ $duration ]($style)";
          style = "fg:#ffffff bg:#a14580";
        };
        status = {
          disabled = false;
          format = "[ exit $status ]($style)";
          style = "fg:#ffffff bg:#a63131";
        };
        jobs = {
          symbol = "jobs ";
          format = "[ $symbol$number ]($style)";
          style = "fg:#ffffff bg:#2b7e9e";
        };
        nix_shell = {
          symbol = "nix ";
          format = "[ $symbol$state( $name) ]($style)";
          style = "fg:#ffffff bg:#5b798f";
        };
        direnv = {
          disabled = false;
          format = "[ direnv $loaded/$allowed ]($style)";
          style = "fg:#ffffff bg:#c1560e";
        };
        character = {
          success_symbol = "[>](bold green)";
          error_symbol = "[>](bold red)";
        };
      };
    };

    zsh = {
      enable = true;
      enableCompletion = true;
      autosuggestion.enable = true;
      syntaxHighlighting.enable = true;

      shellAliases = {
        osupdate = "(cd ~/development/repos/nixos-config && git pull && nix flake update)";
        # osupdate moves flake.lock; osupgrade builds exactly what it pins. The
        # locked inputs are fetched first as you, never updated, because the
        # private inputs (aut, tam, nix-secrets) need git credentials and the root
        # rebuild has none. Offline, the rebuild still goes ahead with what's
        # already in the store. Flatpak apps (Sober, gopher64) sit outside Nix,
        # so they're updated here too.
        # Macs get a script instead (darwin-common/osupgrade.nix).
        osupgrade = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin) "(cd ~/development/repos/nixos-config && (nix flake archive --no-update-lock-file >/dev/null || true) && sudo nixos-rebuild switch --flake .#$(hostname) && { ! command -v flatpak >/dev/null || flatpak update -y; })";
        osclean = "sudo nix-collect-garbage -d && nix-collect-garbage -d";
        osoptimize = "sudo nix-store --optimize";
        # Agents in yolo mode. `co` shadows RCS's check-out command, which
        # none of these hosts install; `command co` still reaches it if needed.
        cl = "claude --dangerously-skip-permissions";
        co = "codex";
      };

      initContent = lib.mkMerge [
        (lib.mkOrder 500 ''
          # Child shells can inherit Home Manager's "already sourced" guard vars
          # without inheriting the updated PATH, so restore user-local binaries here.
          path=("$HOME/.local/bin" $path)
        '')
        (lib.mkOrder 550 ''
          # Use official fzf history widget for Up-arrow to preserve multiline entries.
          if [[ -n ''${terminfo[kcuu1]} ]]; then
            bindkey ''${terminfo[kcuu1]} fzf-history-widget
          fi
          bindkey '^[[A' fzf-history-widget
          bindkey '^[OA' fzf-history-widget
        '')
        (lib.mkOrder 600 ''
          # codex ships no standalone binary; expose it as a function rather than
          # an alias so other shell functions (codex-vercel in
          # vercel-ai-gateway.nix) can call it normally.
          codex() {
            npx @openai/codex@latest --yolo "$@"
          }

          # In a remote Rex pane, open a directory or file in VS Code on the
          # client that owns the pane. Keep normal code semantics outside that case.
          code() {
            local rex_owner rex_client rex_host rex_target rex_url
            if [[ -n ''${REX_BLOCK:-} && ''${TERM_PROGRAM:-} == rex && -z ''${VSCODE_IPC_HOOK_CLI:-} && $# -le 1 ]]; then
              rex_target="''${1:-.}"
              if [[ -d "$rex_target" || -f "$rex_target" ]]; then
                if [[ -r "$HOME/.config/nixos-config/host" ]]; then
                  rex_host="$(<"$HOME/.config/nixos-config/host")"
                else
                  rex_host="$(hostname -s)"
                fi
                rex_owner="$(command rex block call -b "$REX_BLOCK" size 2>/dev/null | ${pkgs.jq}/bin/jq -r '.owner // empty' 2>/dev/null)"
                if [[ -n "$rex_owner" ]]; then
                  rex_client="$(command rex client ls --json 2>/dev/null | ${pkgs.jq}/bin/jq -r --arg id "$rex_owner" '.clients[] | select(.client_id == $id and .info.kind == "app") | .info.label // empty' 2>/dev/null)"
                  # Recognize the configured machines only; unknown clients fall
                  # back to the ordinary code command instead of guessing.
                  case "$rex_host:$rex_client" in
                    stratus:mackerel|stratus:fractus|fractus:mackerel|fractus:stratus|mackerel:fractus|mackerel:stratus)
                      rex_target="''${rex_target:A}"
                      # VS Code opens a vscode-remote link as a folder unless its path
                      # ends in :line, so directories end in a slash and files get :1.
                      rex_url="$(${pkgs.python3}/bin/python3 -c 'import os, sys, urllib.parse; p = sys.argv[2]; p = p.rstrip("/") + "/" if os.path.isdir(p) else p + ":1"; print("vscode://vscode-remote/ssh-remote+" + urllib.parse.quote(sys.argv[1], safe="") + urllib.parse.quote(p, safe="/"))' "$rex_host" "$rex_target")" || return
                      command rex -C "$rex_owner" open "$rex_url"
                      return $?
                      ;;
                  esac
                fi
              fi
            fi
            command code "$@"
          }
        '')
        ''
          # Prevent zsh-hist from rewriting multiline history into literal \n.
          zstyle ':hist:*' auto-format no
          source ${pkgs.zsh-fzf-tab}/share/fzf-tab/fzf-tab.zsh
          source ${pkgs.zsh-forgit}/share/zsh/zsh-forgit/forgit.plugin.zsh
        ''
      ];
    };

    fzf.enable = true;

    zoxide = {
      enable = true;
      options = ["--cmd cd"];
    };

    eza = {
      enable = true;
      colors = "always";
      icons = "never";
      extraOptions = ["--classify"];
    };

    vscode = {
      enable = true;
      profiles.default = {
        extensions = vscodeExtensions;
        userSettings = {
          "update.mode" = "none";
          "workbench.colorTheme" = "Light Modern";
          "terminal.integrated.defaultProfile.linux" = "zsh";
          "terminal.integrated.defaultProfile.osx" = "zsh";
          "terminal.integrated.fontFamily" = "MesloLGS NF";
          # trust all files
          "security.workspace.trust.untrustedFiles" = "open";
          # commit all changes when there are no staged changes
          "git.enableSmartCommit" = true;
          # periodically fetch
          "git.autofetch" = true;
          # no confirm dialog when clicking sync
          "git.confirmSync" = false;
          # format on save if possible
          "editor.formatOnSave" = true;
          # copilot settings
          "chat.agent.maxRequests" = 100;
          # auto approve chat responses (yolo mode)
          "chat.tools.global.autoApprove" = true;
          # don't prompt when opening files via file:// protocol
          "security.promptForLocalFileProtocolHandling" = false;
          # same for remote (vscode-remote://) links, e.g. from `code` in a Rex pane
          "security.promptForRemoteFileProtocolHandling" = false;
          # install the same extensions on hosts opened over Remote-SSH
          "remote.SSH.defaultExtensions" = vscodeRemoteExtensions;
          # Nix IDE: use the nixd language server, formatting with alejandra
          "nix.enableLanguageServer" = true;
          "nix.serverPath" = "${pkgs.nixd}/bin/nixd";
          "nix.serverSettings".nixd.formatting.command = ["${pkgs.alejandra}/bin/alejandra"];
        };
      };
    };

    git = {
      enable = true;
      ignores = ["**/.claude/settings.local.json" ".claude/worktrees/"];
      settings = {
        user.name = "Michael Osborne";
        credential = {
          "https://github.com".helper = "!${pkgs.gh}/bin/gh auth git-credential";
          "https://gist.github.com".helper = "!${pkgs.gh}/bin/gh auth git-credential";
        };
      };
    };

    direnv = {
      enable = true;
      enableBashIntegration = true;
      enableZshIntegration = true;
      nix-direnv.enable = true;
    };
  };
}
