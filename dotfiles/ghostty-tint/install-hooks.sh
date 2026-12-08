#!/usr/bin/env bash
# Idempotently merge the Ghostty tint's hooks into Claude Code's or Codex's hooks file.
#
#   install-hooks.sh claude [file]     # default: ~/.claude/settings.json
#   install-hooks.sh codex  [file]     # default: ~/.codex/hooks.json
#   DRY_RUN=1 install-hooks.sh claude  # print the result, write nothing
#
# agent-hooks-sync (hosts/home-common.nix) runs both on every switch. Safe to run
# repeatedly: every existing ghostty-bg hook is removed and the ones in
# <tool>-hooks.json are re-added, each in its own group, so a stale entry (an
# absolute /Users/... path, an event that was dropped) is repaired rather than
# duplicated. Hooks belonging to anything else (aut, Rex, a sound on Stop) are
# left alone, and so is a file of the wrong shape (with a message, exit 1).

set -euo pipefail

tool="${1:-}"
case "$tool" in
  claude) default="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" ;;
  codex) default="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
  *) echo "usage: install-hooks.sh claude|codex [file]" >&2; exit 2 ;;
esac
file="${2:-$default}"
desired="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$tool-hooks.json"

command -v jq > /dev/null || { echo "jq is required (nix-shell -p jq)" >&2; exit 1; }
[ -f "$desired" ] || { echo "missing canonical hooks: $desired" >&2; exit 1; }

# A link into the Nix store (left by an earlier managed hooks.json) or to a file
# that can't be written is replaced by a regular file; any other link, say into
# a dotfiles repo, is kept and the file it points to is written instead.
dest="$file"
replace_link=0
if [ -L "$file" ]; then
  real="$(realpath "$file" 2> /dev/null || true)"
  case "$real" in
    "" | /nix/store/*) replace_link=1 ;;
    *) if [ -w "$real" ]; then dest="$real"; else replace_link=1; fi ;;
  esac
fi

current='{}'
if [ -e "$file" ] && grep -q '[^[:space:]]' "$file"; then
  current="$(cat "$file")"
fi
# Refuse a file of the wrong shape rather than guess; junk inside an event's
# list of groups is someone else's and is kept as is.
problem=$(printf '%s' "$current" | jq -r '
  if type != "object" then "the top level is not a JSON object"
  elif (.hooks | . != null and type != "object") then "\"hooks\" is not a JSON object"
  else [(.hooks // {}) | to_entries[] | select(.value | type != "array") | "\"hooks.\(.key)\" is not a list"] | first // empty
  end' 2> /dev/null) || problem="it is not valid JSON"
if [ -n "$problem" ]; then
  echo "tint ($tool): left $file alone: $problem. Fix it, then run this again." >&2
  exit 1
fi

# Claude's groups carry an empty matcher; Codex's carry none. A hook is the
# tint's when its program (the command's first word) is ghostty-bg, so another
# tool's command that merely mentions it is left alone.
merged=$(printf '%s' "$current" | jq --slurpfile d "$desired" --arg tool "$tool" '
  def tint: type == "object" and ((.command | type) == "string")
    and (.command | test("^\\s*\"?([^\"\\s]*/)?ghostty-bg\"?(\\s|$)"));
  def tint_group: type == "object" and ((.hooks | type) == "array") and any(.hooks[]; tint);
  def group($h): (if $tool == "claude" then {matcher: ""} else {} end) + {hooks: [$h]};
  .hooks = (.hooks // {})
  # Already exactly right: keep the order other tools left the file in.
  | (.hooks | map_values(map(select(tint_group))) | with_entries(select(.value | length > 0))) as $have
  | ($d[0] | map_values([group(.)])) as $want
  | if $have == $want then . else
  .hooks = (
    .hooks
    | map_values(
        map(if tint_group then .hooks |= map(select(tint | not)) else . end)
        | map(select((type == "object" and (.hooks | type) == "array" and (.hooks | length) == 0) | not))
      )
    | with_entries(select(.value | length > 0))
  )
  | reduce ($d[0] | to_entries[]) as $e (.;
      .hooks[$e.key] += [group($e.value)]
    )
  end
')

if [ "${DRY_RUN:-}" = "1" ]; then
  printf '%s\n' "$merged"
  exit 0
fi

if [ "$replace_link" = 0 ] && [ "$(printf '%s' "$merged" | jq -S .)" = "$(printf '%s' "$current" | jq -S .)" ]; then
  echo "tint ($tool): unchanged: $file"
  exit 0
fi

mkdir -p "$(dirname "$dest")"
note=""
if [ -e "$dest" ]; then
  cp -f "$dest" "$dest.tint-bak" && chmod 644 "$dest.tint-bak"
  note=" (previous copy in $(basename "$dest").tint-bak)"
fi
tmp="$(mktemp "$(dirname "$dest")/.tint.XXXXXX")"
printf '%s\n' "$merged" > "$tmp"
chmod 644 "$tmp"
mv -f "$tmp" "$dest"
echo "tint ($tool): updated: $dest$note"
