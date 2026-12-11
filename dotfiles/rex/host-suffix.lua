-- Appends "@<host>" to every session label on this machine's Rex server, so the Rex
-- window title ("<pane title> - <session label>") says which machine a session runs on.
-- Rex runs event handlers only in `rex do` scripts, never from init.lua, so home-common.nix
-- keeps this running as a launchd agent (Macs) or systemd user service (stratus).
-- Run by hand: rex do host-suffix.lua --all host=<name> [only=<label prefix>] [dry=true]
local host = rex.args.host
assert(host and host ~= "", "host=<name> is required")
local suffix = "@" .. host
local only = rex.args.only
local dry = rex.args.dry == true or rex.args.dry == "true"
local MAX = 128 -- longest label Rex accepts

local function fix(s)
  local label = s.label or ""
  if label == "" or label:sub(-#suffix) == suffix then return end
  if only and label:sub(1, #only) ~= only then return end
  local new = label:sub(1, MAX - #suffix) .. suffix
  if dry then
    print(("would rename %q -> %q"):format(label, new))
  else
    rex.call("session.set_label", { session_id = s.session_id, label = new })
  end
end

-- A sweep of every session is cheap (one list call) and covers creates and renames alike;
-- our own rename fires session_label_changed again, which then finds nothing to do.
local function sweep()
  for _, s in ipairs(rex.call("session.list").sessions or {}) do fix(s) end
end

sweep()
rex.on("session_created", sweep)
rex.on("session_label_changed", sweep)
