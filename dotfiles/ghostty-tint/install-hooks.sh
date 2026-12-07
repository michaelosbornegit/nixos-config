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
# left alone. The file is replaced by rename, so a read-only symlink becomes a
# regular file instead of failing.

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

if [ -e "$file" ]; then
  jq -e . "$file" > /dev/null 2>&1 || {
    echo "refusing to touch $file -- it is not valid JSON. Fix it first." >&2
    exit 1
  }
  current="$(cat "$file")"
else
  current='{}'
fi

# Claude's groups carry an empty matcher; Codex's carry none.
merged=$(printf '%s' "$current" | jq --slurpfile d "$desired" --arg tool "$tool" '
  def tint: (.command // "") | test("ghostty-bg");
  def group($h): (if $tool == "claude" then {matcher: ""} else {} end) + {hooks: [$h]};
  # Already exactly right: keep the order other tools left the file in.
  ((.hooks // {}) | map_values(map(select(any(.hooks[]?; tint)))) | with_entries(select(.value | length > 0)))
    as $have
  | ($d[0] | map_values([group(.)])) as $want
  | if $have == $want then . else
  .hooks = (
    (.hooks // {})
    | map_values(map(.hooks = ((.hooks // []) | map(select(tint | not)))) | map(select(.hooks | length > 0)))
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

if [ ! -L "$file" ] && [ "$(printf '%s' "$merged" | jq -S .)" = "$(printf '%s' "$current" | jq -S .)" ]; then
  echo "tint ($tool): unchanged: $file"
  exit 0
fi

mkdir -p "$(dirname "$file")"
note=""
if [ -e "$file" ]; then
  cp -f "$file" "$file.tint-bak" && chmod 644 "$file.tint-bak"
  note=" (previous copy in $(basename "$file").tint-bak)"
fi
tmp="$(mktemp "$(dirname "$file")/.tint.XXXXXX")"
printf '%s\n' "$merged" > "$tmp"
chmod 644 "$tmp"
mv -f "$tmp" "$file"
echo "tint ($tool): updated: $file$note"
