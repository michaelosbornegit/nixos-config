# Agent status lines

Claude Code uses `../statusline-command.sh`. Codex CLI uses `provider.py`, a
local MCP status-line provider. `configure.py` merges its registration and
selection into `~/.codex/config.toml` on Home Manager activation. Restart Codex
after changing its configuration or provider. A recent Codex CLI with custom
MCP status-line support is required.

Both display the directory, Git branch and changes, context, session name,
model, and five-hour and weekly allowance remaining when the CLI supplies them.
Missing usage windows are omitted, as with API keys and some gateway accounts.
The provider receives the current thread snapshot locally and makes no network
requests. Git status is refreshed at most once every three seconds.
