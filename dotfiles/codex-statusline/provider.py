"""Local MCP provider for the Codex terminal status line."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

URI = "ui://local-statusline/footer"
TOOL = {"name": "statusline", "title": "Starship blocks", "description": "Local terminal status line", "inputSchema": {"type": "object", "properties": {}}, "_meta": {"openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": URI}]}}}
_git_cache = {}


def git_info(cwd):
    now = time.monotonic()
    if cwd in _git_cache and now - _git_cache[cwd][0] < 3:
        return _git_cache[cwd][1]
    def git(*args):
        try:
            return subprocess.check_output(["git", "-C", cwd, "-c", "core.fsmonitor=false", *args], stderr=subprocess.DEVNULL, text=True, timeout=1, env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"}).rstrip("\n")
        except (OSError, subprocess.SubprocessError):
            return ""
    branch = git("symbolic-ref", "--short", "HEAD") or git("rev-parse", "--short", "HEAD")
    flags = []
    if branch:
        status = git("status", "--porcelain").splitlines()
        for marker, count in (("+", sum(s[0] in "MADRC" for s in status)), ("!", sum(len(s) > 1 and s[1] in "MD" for s in status)), ("?", sum(s.startswith("??") for s in status))):
            if count:
                flags.append(f"{marker}{count}")
        counts = git("rev-list", "--left-right", "--count", "@{upstream}...HEAD").split()
        if len(counts) == 2:
            behind, ahead = counts
            if ahead != "0": flags.append(f"^{ahead}")
            if behind != "0": flags.append(f"v{behind}")
    result = " ".join([branch, *flags]).strip()
    _git_cache[cwd] = (now, result)
    return result


def block(label, color):
    return {"type": "row", "props": {"gap": 0, "background": color}, "children": [{"type": "text", "props": {"color": "#ffffff", "preserveWhitespace": True}, "children": [f" {label} "]}]}


def render(state):
    thread = state.get("thread") or {}
    cwd = (thread.get("workspace") or {}).get("cwd") or ""
    home = str(Path.home())
    short = "~" + cwd[len(home):] if cwd == home or cwd.startswith(home + "/") else cwd
    first = []
    if short: first.append(block(short, "#086fe0"))
    branch = git_info(cwd) if cwd else ""
    if branch: first.append(block(branch, "#28743d"))
    second = []
    used = ((thread.get("usage") or {}).get("context") or {}).get("used_percentage")
    if isinstance(used, (int, float)):
        color = "#a63131" if used >= 80 else "#95701e" if used >= 50 else "#488254"
        second.append(block(f"ctx {used:g}%", color))
    if thread.get("name"): second.append(block(thread["name"], "#2b7e9e"))
    model = (thread.get("model") or {}).get("display_name")
    if model: second.append(block(model, "#70767f"))
    limits = (state.get("account") or {}).get("rate_limits") or []
    snapshot = next((item for item in limits if item.get("limit_id") == "codex"), None)
    if snapshot:
        windows = [snapshot.get("primary_limit") or {}, snapshot.get("secondary_limit") or {}]
        for minutes, label in ((300, "5h"), (10080, "weekly")):
            window = next((w for w in windows if w.get("window_minutes") == minutes), {})
            used = window.get("used_percent")
            if isinstance(used, (int, float)):
                remaining = max(0, min(100, 100 - used))
                second.append(block(f"{label} {remaining:.0f}% left", "#95701e"))
    rows = [{"type": "row", "props": {"gap": 0, "wrap": "wrap"}, "children": line} for line in (first, second) if line]
    return {"type": "col", "props": {"gap": 0}, "children": rows}


def respond(method, params):
    if method == "initialize": return {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}, "resources": {}}, "serverInfo": {"name": "local-statusline", "version": "1.0"}}
    if method == "ping": return {}
    if method == "tools/list": return {"tools": [TOOL]}
    if method == "tools/call" and params.get("name") == TOOL["name"]: return {"content": [{"type": "text", "text": f"The statusline resource is {URI}."}]}
    if method == "resources/list": return {"resources": [{"name": "footer", "uri": URI, "mimeType": "application/json"}]}
    if method == "resources/templates/list": return {"resourceTemplates": []}
    if method == "resources/read" and params.get("uri") == URI:
        state = params.get("_meta", {}).get("com.openai/codex-statusline-state", {})
        return {"contents": [{"uri": URI, "mimeType": "application/json", "text": json.dumps(render(state), ensure_ascii=False)}]}
    raise KeyError(method)


for line in sys.stdin.buffer:
    reply = {"jsonrpc": "2.0", "id": None}
    try:
        request = json.loads(line)
        if not isinstance(request, dict) or not isinstance(request.get("method"), str):
            reply["error"] = {"code": -32600, "message": "Invalid request"}
        elif "id" not in request:
            continue
        else:
            reply["id"] = request["id"]
            reply["result"] = respond(request["method"], request.get("params", {}))
    except json.JSONDecodeError:
        reply["error"] = {"code": -32700, "message": "Parse error"}
    except KeyError:
        reply["error"] = {"code": -32601, "message": "Method not found"}
    except (TypeError, ValueError, AttributeError):
        reply["error"] = {"code": -32602, "message": "Invalid parameters"}
    print(json.dumps(reply), flush=True)
