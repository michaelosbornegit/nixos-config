# Ghostty state tint

The terminal background signals whether Claude Code or Codex is busy or waiting: faint green
while working (including subagents and workflows), faint rose the moment it wants input.
It works by writing an OSC 11 escape sequence to the tty from Claude Code and Codex hooks.

This was a skill; it is plain scripts now so it stays out of every agent's skill list.
`agent-hooks-sync` (hosts/home-common.nix) runs `install-hooks.sh` for both tools on every
`osupgrade`, so a working setup needs nothing by hand.

## The moving parts

Knowing which part is broken is most of the work, because they fail in different ways.

| Part | Where | Notes |
|---|---|---|
| the script | `dotfiles/ghostty-bg` | POSIX sh, writes OSC 11. Takes `start`/`end` (counted), `working`, `idle`, `attention`, or `reset` |
| the colours | `dotfiles/ghostty-bg.conf` | sourced by the script; the script also carries identical built-in defaults as a fallback |
| the symlinks | `hosts/home-common.nix` | `home.file` + `mkOutOfStoreSymlink` puts both at `~/.claude/`, so edits flow back to git |
| Claude hooks | `~/.claude/settings.json` | not nix-managed; `install-hooks.sh claude` merges `claude-hooks.json` in |
| Codex hooks | `~/.codex/hooks.json` | not nix-managed; `install-hooks.sh codex` merges `codex-hooks.json` in; trust them in Codex with `/hooks` |

Both hooks files are shared with aut and Rex, which merge their own entries in the same way,
so each installer touches only its own entries. Nix no longer writes either file: when it
wrote `~/.codex/hooks.json` read-only, `rex skill setup` couldn't add Rex's hook.

Because `~/.claude/ghostty-bg` is a **symlink into the repo**, editing it edits the repo
file. There is no separate local copy.

## Diagnosing

```bash
dotfiles/ghostty-tint/check.sh
```

It verifies the environment, both files, the symlink target, every hook event, path
portability, and then actually fires the script and confirms it resolved a tty. Exit 0 means
there is nothing to fix. Run it from inside the Ghostty session being diagnosed, since several
checks read the calling process's environment and tty.

It leaves the background in the `working` tint, which is correct mid-turn — the `Stop` hook
restores `idle` when the turn ends.

## Fixing what it reports

**Hooks not wired**, or wired with an absolute path from another machine:

```bash
agent-hooks-sync                                    # everything: aut, the tint, Rex
dotfiles/ghostty-tint/install-hooks.sh claude       # just the tint; or codex; DRY_RUN=1 to preview
```

Idempotent, and it merges per event rather than replacing `.hooks`, so unrelated hooks
survive. It backs up to `<file>.tint-bak` when it changes something and refuses to touch
malformed JSON.

**Hooks wired but nothing fires.** Claude Code's settings watcher may not have reloaded.
Tell the user to open `/hooks` once or restart. In Codex, `/hooks` is also where non-managed
hooks must be reviewed and trusted; untrusted hooks are skipped by design. Confirm by
`touch ~/.claude/ghostty-bg.debug`, doing anything that runs a tool, then reading
`~/.claude/ghostty-bg.log`. Remove the flag afterwards so the log stops growing.

**Files missing or the symlink dangles.** Either the repo isn't cloned at
`~/development/repos/nixos-config` (`dotfilesPath` hardcodes that path, so every symlink
dangles otherwise), or home-manager hasn't been rebuilt since the declaration was added.
Rebuild with `osupgrade`. As a stopgap you can create
the symlinks by hand — `backupFileExtension = "hm-bak"` is set on both hosts, so activation
will move them aside rather than abort.

**Script not executable.** The hooks exec it directly, so `chmod +x` the repo file. Check
`git ls-files -s` shows `100755`; if the mode bit is lost in git it will break on the next
clone.

**`NO-TTY` in the log.** The ancestor walk found no controlling terminal. Hooks run detached
(`/dev/tty` is "device not configured"), which is why the script walks up the process tree to
the ancestor that still owns one — normally the `claude` process — and writes to that device
directly. If this fails, check `ps -o ppid=,tty= -p <pid>` works on this system.

**A tint stuck after a crash.** `~/.claude/ghostty-bg reset`. `SessionEnd` handles clean
exits, but a killed session leaves whatever was last set.

**Nothing happens at all, and check.sh said NOTE not FAIL.** Under a non-Ghostty terminal or
inside tmux/zellij the script exits 0 without writing, by design — tinting a multiplexer
would colour the whole window instead of the pane. Also check for `~/.claude/no-bg-tint`,
the deliberate off switch. `reset` ignores that switch on purpose, so turning tinting off
can still clear a tint that is already on screen.

## The event map

`claude-hooks.json` is Claude's desired state;
`codex-hooks.json` is Codex's. The colour intent is the same, but the available
events differ:

| Intent | Claude Code | Codex | State |
|---|---|---|---|
| turn begins | `UserPromptSubmit` | `UserPromptSubmit` | working (`start`) |
| subagent begins / ends | `SubagentStart` / `SubagentStop` | `SubagentStart` / `SubagentStop` | `start` / `end` |
| tool ran; re-assert green after a pause | `PostToolUse`, `PostToolUseFailure` | `PostToolUse` | working, `async` |
| permission/question waiting | `Notification` | `PermissionRequest` | attention |
| turn over, including errored/interrupted | `Stop`, `StopFailure` | `Stop`, `Interrupt` | idle (`end`) |
| fresh/resumed session | `SessionStart` | `SessionStart` | idle |
| clean session exit | `SessionEnd` | `SessionEnd` | reset |

`start` and `end` are reference-counted per tty, so the main turn and every subagent each
open and close one bracket. Several active subagents keep the green tint until the last
bracket closes, rather than flashing rose when one finishes. The aut usage tracker registers
its own hook on the same events, as separate entries.

Codex has no Claude-style `Notification` or `StopFailure`; `PermissionRequest` and
`Interrupt` are the closest events. The permission hook is synchronous and deliberately
does not run the aut hook, so it cannot delay or interfere with the permission decision.

Two known boundaries worth stating rather than debugging: Claude interrupting with Esc may
not fire `Stop`, so green can linger until `Notification` trips on idle; and `SessionEnd`
cannot be verified from inside a live session. Codex hook trust must also be accepted in
`/hooks` after the config changes before those events can fire.

## Changing the colours

Edit `ghostty-bg.conf`. Keep the script's built-in defaults in sync — they are the fallback
if the conf goes missing, and a silent mismatch is confusing later. The background is
`#f9f9f9` (Ghostty's Atom One Light theme), and the intent is **barely-there** tints — only
a hue cast off white, never a visible wash. Start subtler than instinct suggests; the usual
mistake is overshooting, and a tint that reads as "coloured" rather than "faintly lit" is
too strong.

For a neutral terminal when merely idle, with rose only when Claude actually needs
something, set `BG_IDLE='#f9f9f9'` and leave `BG_ATTENTION` tinted. That is a one-line
change and needs no hook edits.

## Cross-platform notes

Written for macOS and Linux; the tty naming differs and both are handled — macOS `ps` prints
`ttys005` and `??` for none, Linux prints `pts/3` and a single `?`. Hook commands use
`"$HOME/.claude/ghostty-bg"` in shell form rather than the exec form, because exec form does
not expand `~` or `$HOME` and would hardcode one machine's home directory.

The flash/sound hook on `Stop` is macOS-only (`afplay`), but it ends in `|| true`, so
it fails harmlessly elsewhere and is not the tint's problem.
