# osadmit / osrevoke: add or remove a machine in one step, from stratus (the
# machine holding the admin age key).
#
#   osadmit [--group g]... [user@]host  a machine reached over SSH; each
#                                       --group lets it open groups/<g>.yaml
#                                       (personal machines: --group personal)
#   osadmit --outbound-only <name>      mackerel-style: may SSH out, nothing
#                                       SSHes in, no secrets; paste its key
#   osrevoke <name>                     also drops it from every group
#   ospushkeys                          rewrite authorized_keys on machines
#                                       that can't run this config (cirrus);
#                                       osadmit and osrevoke run it too
#
# A machine's secrets key is its SSH host key (converted with ssh-to-age), so
# admitting needs only public keys from it. Both scripts edit and push the
# private nix-secrets repo, and edit and commit (not push) nixos-config.
{pkgs, ...}: let
  common = ''
    CONFIG="''${NIXOS_CONFIG_DIR:-$HOME/development/repos/nixos-config}"
    SECRETS="''${NIX_SECRETS_DIR:-$HOME/development/repos/nix-secrets}"
    KEYS="$CONFIG/hosts/ssh-keys.json"

    die() { echo "$(basename "$0"): $*" >&2; exit 1; }
    step() { echo "→ $*"; }

    check_name() {
      [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "bad machine name: $1"
    }

    # Neither repo may have unrelated changes in the files this touches.
    preflight() {
      git -C "$SECRETS" diff --quiet HEAD -- || die "$SECRETS has uncommitted changes"
      git -C "$SECRETS" pull -q --ff-only || die "couldn't pull $SECRETS"
      git -C "$CONFIG" diff --quiet HEAD -- hosts/ssh-keys.json flake.lock \
        || die "hosts/ssh-keys.json or flake.lock in $CONFIG has uncommitted changes"
    }

    # .sops.yaml is generated from recipients.txt: people open everything,
    # each machine opens hosts/<machine>.yaml, each group's members open
    # groups/<group>.yaml, release/ is people only.
    gen_sops_yaml() {
      local people
      people=$(awk '$1 == "person" { printf "%s*%s", sep, $2; sep = ", " }' "$SECRETS/recipients.txt")
      {
        echo "# Generated from recipients.txt by osadmit/osrevoke. Edit that file, not this."
        echo "keys:"
        awk '$1 == "person" || $1 == "machine" { print "  - &" $2 " " $3 }' "$SECRETS/recipients.txt"
        echo "creation_rules:"
        awk '$1 == "machine" { print $2 }' "$SECRETS/recipients.txt" | while read -r m; do
          printf '  - path_regex: ^hosts/%s\\.yaml$\n    key_groups:\n      - age: [%s, *%s]\n' "$m" "$people" "$m"
        done
        awk '$1 == "group" && NF > 2 {
          members = ""
          for (i = 3; i <= NF; i++) members = members ", *" $i
          print $2 "\t" members
        }' "$SECRETS/recipients.txt" | while IFS=$'\t' read -r g members; do
          printf '  - path_regex: ^groups/%s\\.yaml$\n    key_groups:\n      - age: [%s%s]\n' "$g" "$people" "$members"
        done
        echo "  # App release signing keys: people only, never decrypted on a machine."
        printf '  - path_regex: ^release/\n    key_groups:\n      - age: [%s]\n' "$people"
      } > "$SECRETS/.sops.yaml"
    }

    # Re-wrap every encrypted file for the current recipients. With "rotate",
    # also replace each file's data key, so a removed machine that saw the old
    # one can't read future versions.
    reencrypt() {
      local f
      while IFS= read -r -d "" f; do
        (cd "$SECRETS" && sops updatekeys -y "$f" >/dev/null)
        if [ "''${1:-}" = rotate ]; then
          (cd "$SECRETS" && sops rotate -i "$f")
        fi
      done < <(cd "$SECRETS" && find hosts groups release -type f -print0 2>/dev/null)
    }

    # Group membership lines: "group <name> <member>...".
    group_add() { # group_add <group> <machine>
      awk -v g="$1" -v m="$2" '
        $1 == "group" && $2 == g {
          found = 1
          for (i = 3; i <= NF; i++) if ($i == m) { print; next }
          print $0 " " m; next
        }
        { print }
        END { if (!found) printf "group     %-9s %s\n", g, m }
      ' "$SECRETS/recipients.txt" > "$SECRETS/recipients.txt.new"
      mv "$SECRETS/recipients.txt.new" "$SECRETS/recipients.txt"
    }
    group_remove_everywhere() { # group_remove_everywhere <machine>
      awk -v m="$1" '
        $1 == "group" {
          line = sprintf("group     %-9s", $2)
          for (i = 3; i <= NF; i++) if ($i != m) line = line " " $i
          print line; next
        }
        { print }
      ' "$SECRETS/recipients.txt" > "$SECRETS/recipients.txt.new"
      mv "$SECRETS/recipients.txt.new" "$SECRETS/recipients.txt"
    }

    push_secrets() {
      git -C "$SECRETS" add -A
      git -C "$SECRETS" commit -q -m "$1"
      git -C "$SECRETS" push -q
    }

    commit_config() {
      nix flake update nix-secrets --flake "$CONFIG" 2>/dev/null
      git -C "$CONFIG" add hosts/ssh-keys.json flake.lock
      git -C "$CONFIG" commit -q -m "$1" -- hosts/ssh-keys.json flake.lock
    }

    set_key() { # set_key hosts|users <name> <key>
      local tmp
      tmp=$(mktemp)
      jq --arg n "$2" --arg k "$3" ".$1[\$n] = \$k" "$KEYS" > "$tmp" && mv "$tmp" "$KEYS"
    }
  '';

  # ospushkeys: machines that can't run this config get their authorized_keys
  # written from the users list in ssh-keys.json, replacing whatever was
  # there. Each is tried as <name> (Tailscale) and then <name>.local (LAN).
  ospushkeys = pkgs.writeShellApplication {
    name = "ospushkeys";
    runtimeInputs = with pkgs; [jq openssh diffutils gawk];
    text = ''
      CONFIG="''${NIXOS_CONFIG_DIR:-$HOME/development/repos/nixos-config}"
      KEYS="$CONFIG/hosts/ssh-keys.json"
      die() { echo "ospushkeys: $*" >&2; exit 1; }
      step() { echo "→ $*"; }

      # name|account|authorized_keys path
      targets=(
        "cirrus|root|/boot/config/ssh/root/authorized_keys"
      )

      keys=$(jq -r '.users[]' "$KEYS")
      [ -n "$keys" ] || die "no user keys in $KEYS"
      own=$(cut -d' ' -f1-2 "$HOME/.ssh/id_ed25519.pub")
      grep -qF "$own" <<<"$keys" || die "this machine's key isn't in $KEYS, so pushing would lock it out"

      ok=0
      for t in "''${targets[@]}"; do
        IFS='|' read -r name account path <<<"$t"
        dest=""
        for h in "$name" "$name.local"; do
          if ssh -n -o BatchMode=yes -o ConnectTimeout=5 "$account@$h" true 2>/dev/null; then dest="$account@$h"; break; fi
        done
        if [ -z "$dest" ]; then echo "skipped $name: can't log in to it" >&2; ok=1; continue; fi

        old=$(ssh -n "$dest" "cat '$path' 2>/dev/null" || true)
        if [ "$old" = "$keys" ]; then step "$name: already up to date"; continue; fi
        diff <(awk '{ print $NF }' <<<"$old" | sort) <(awk '{ print $NF }' <<<"$keys" | sort) \
          | awk -v n="$name" '/^[<>]/ { print "  " n ": " ($1 == "<" ? "remove " : "add    ") $2 }' || true
        # Keep the previous file as .prev, swap the new one in atomically.
        # shellcheck disable=SC2029 # $path is meant to expand here
        ssh "$dest" "f='$path'; cat > \"\$f.new\" && chmod 600 \"\$f.new\" && { [ ! -f \"\$f\" ] || cp -p \"\$f\" \"\$f.prev\"; } && mv \"\$f.new\" \"\$f\"" <<<"$keys"
        ssh -n -o BatchMode=yes "$dest" true || die "$name: can't log in after the push. The old file is at $path.prev"
        step "$name: authorized_keys updated ($(wc -l <<<"$keys") keys)"
      done
      exit "$ok"
    '';
  };

  osadmit = pkgs.writeShellApplication {
    name = "osadmit";
    runtimeInputs = with pkgs; [git jq openssh sops ssh-to-age gawk findutils];
    text = ''
      ${common}
      outbound=0
      groups=()
      while [ $# -gt 0 ]; do
        case "$1" in
          --outbound-only) outbound=1; shift ;;
          --group) [ $# -ge 2 ] || die "--group needs a name"; check_name "$2"; groups+=("$2"); shift 2 ;;
          -*) die "unknown option: $1" ;;
          *) break ;;
        esac
      done
      target="''${1:-}"
      [ -n "$target" ] || die "usage: osadmit [--group <g>]... [user@]host | osadmit --outbound-only <name>"
      [ "$outbound" = 0 ] || [ ''${#groups[@]} -eq 0 ] || die "--outbound-only machines get no secrets, so no --group"
      name="''${target#*@}"
      check_name "$name"
      preflight

      if [ "$outbound" = 1 ]; then
        echo "On $name, print its public key (creating one if it has none):"
        echo "  [ -f ~/.ssh/id_ed25519.pub ] || ssh-keygen -t ed25519; cat ~/.ssh/id_ed25519.pub"
        read -r -p "Paste it here: " userkey
        [[ "$userkey" =~ ^(ssh-ed25519|ecdsa-sha2-|sk-|ssh-rsa) ]] || die "that doesn't look like an SSH public key"
        read -r -p "Let $name log in to your machines (and nothing more)? [y/N] " ok
        [ "$ok" = y ] || die "cancelled"
        set_key users "$name" "$userkey"
        commit_config "feat: admit $name (outbound only)"
        ${ospushkeys}/bin/ospushkeys || echo "Run ospushkeys once those machines are reachable."
        step "committed in nixos-config. Next: push, then osupgrade on stratus and fractus."
        exit 0
      fi

      kh=$(mktemp)
      trap 'rm -f "$kh"' EXIT
      step "connecting to $name…"
      ssh-keyscan -T 10 -t ed25519 "$name" 2>/dev/null > "$kh" || true
      [ -s "$kh" ] || die "can't reach $name on port 22. Is it on Tailscale (sudo tailscale up) with osupgrade done?"
      hostkey=$(awk '!/^#/ { print $2 " " $3; exit }' "$kh")
      step "host key fingerprint: $(ssh-keygen -lf "$kh" | awk '{ print $2 }')"

      # stratus's key is authorized on every personal machine by osupgrade, so
      # this works before the new machine is admitted.
      # shellcheck disable=SC2016 # expanded on the remote side
      userkey=$(ssh -n -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$kh" "$target" \
        'f="$HOME/.ssh/id_ed25519"; [ -f "$f.pub" ] || ssh-keygen -q -t ed25519 -N "" -C "$(whoami)@$(hostname -s)" -f "$f"; cat "$f.pub"') \
        || die "couldn't log in to $target. Has it run osupgrade with this config?"
      agekey=$(printf '%s\n' "$hostkey" | ssh-to-age)
      step "user key:    $userkey"
      step "secrets key: $agekey"
      opens="hosts/$name.yaml"
      for g in "''${groups[@]}"; do opens="$opens, groups/$g.yaml"; done
      read -r -p "Admit $name? It can then log in to your machines and open $opens. [y/N] " ok
      [ "$ok" = y ] || die "cancelled"

      awk -v n="$name" '!($1 == "machine" && $2 == n)' "$SECRETS/recipients.txt" > "$SECRETS/recipients.txt.new"
      printf 'machine   %-9s %s\n' "$name" "$agekey" >> "$SECRETS/recipients.txt.new"
      mv "$SECRETS/recipients.txt.new" "$SECRETS/recipients.txt"
      for g in "''${groups[@]}"; do group_add "$g" "$name"; done
      gen_sops_yaml
      reencrypt
      push_secrets "Admit $name"
      step "nix-secrets: $name added as a recipient, pushed"

      set_key hosts "$name" "$hostkey"
      set_key users "$name" "$userkey"
      commit_config "feat: admit $name"
      ${ospushkeys}/bin/ospushkeys || echo "Run ospushkeys once those machines are reachable."
      step "nixos-config: keys added, nix-secrets bumped, committed (not pushed)"
      echo "Next: push, then osupgrade on every machine (at least stratus and $name)."
    '';
  };

  osrevoke = pkgs.writeShellApplication {
    name = "osrevoke";
    runtimeInputs = with pkgs; [git jq sops gawk findutils];
    text = ''
      ${common}
      name="''${1:-}"
      [ -n "$name" ] || die "usage: osrevoke <name>"
      check_name "$name"
      [ "$name" != stratus ] || die "refusing to revoke stratus, the admin machine"
      preflight
      read -r -p "Revoke $name? It loses SSH access and can't open new versions of secrets. [y/N] " ok
      [ "$ok" = y ] || die "cancelled"

      if awk -v n="$name" '$1 == "machine" && $2 == n { found = 1 } END { exit !found }' "$SECRETS/recipients.txt"; then
        awk -v n="$name" '!($1 == "machine" && $2 == n)' "$SECRETS/recipients.txt" > "$SECRETS/recipients.txt.new"
        mv "$SECRETS/recipients.txt.new" "$SECRETS/recipients.txt"
        group_remove_everywhere "$name"
        gen_sops_yaml
        reencrypt rotate
        push_secrets "Revoke $name"
        step "nix-secrets: $name removed, every file re-encrypted with a new data key, pushed"
      fi

      tmp=$(mktemp)
      jq --arg n "$name" 'del(.hosts[$n], .users[$n])' "$KEYS" > "$tmp" && mv "$tmp" "$KEYS"
      commit_config "feat: revoke $name"
      ${ospushkeys}/bin/ospushkeys || echo "Run ospushkeys once those machines are reachable."
      step "nixos-config: keys removed, committed (not pushed)"
      echo "Next: push, then osupgrade on the machines you still have."
      echo "$name still has any secrets it already decrypted: change the ones that matter."
    '';
  };
in {
  home.packages = [osadmit osrevoke ospushkeys];
}
