# Archived skills

Retired skills, kept for reference. Nothing in this folder is linked into
`~/.claude/skills` or `~/.codex/skills`, so none of them load.

To bring one back:

1. `git mv dotfiles/skills-archive/<name> dotfiles/skills/`
2. Add `<name>` to `publicSkills` in `hosts/home-common.nix`.
3. Add `!dotfiles/skills/<name>/` to the allowlist in `.gitignore`.
4. Rebuild.

Archived 2026-12-08: all skills (az-database-update, codex, create-doc,
entertainment-scout, find-skills, glab, pr-review, pr-watcher, sim-debug,
spawn-claude-subagent, status-sweep, todo).
