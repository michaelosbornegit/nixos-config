"""Merge the statusline provider into Codex's writable user configuration."""
import os
from pathlib import Path
import sys
import tempfile
import tomlkit

config_path = Path(sys.argv[1]).expanduser()
python = sys.argv[2]
provider = sys.argv[3]
config_path.parent.mkdir(parents=True, exist_ok=True)
doc = tomlkit.parse(config_path.read_text() if config_path.exists() else "")
features = doc.setdefault("features", tomlkit.table())
features["tui_extensions_statusline"] = True
servers = doc.setdefault("mcp_servers", tomlkit.table())
server = servers.setdefault("local_statusline", tomlkit.table())
server["command"] = python
server["args"] = ["-u", provider]
tui = doc.setdefault("tui", tomlkit.table())
selection = tomlkit.inline_table()
selection.update({"server": "local_statusline", "tool": "statusline"})
tui["status_line_provider"] = selection
output = tomlkit.dumps(doc)
if not config_path.exists() or config_path.read_text() != output:
    fd, name = tempfile.mkstemp(dir=config_path.parent, prefix=".statusline-")
    try:
        if config_path.exists(): os.fchmod(fd, config_path.stat().st_mode & 0o777)
        with os.fdopen(fd, "w") as file: file.write(output)
        os.replace(name, config_path)
    finally:
        if os.path.exists(name): os.unlink(name)
