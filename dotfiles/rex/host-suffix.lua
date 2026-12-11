-- Appends "@<host>" to every session label on this machine's Rex server, so the Rex
-- window title ("<pane title> - <session label>") says which machine a session runs on.
-- Rex runs event handlers only in `rex do` scripts, never from init.lua, so home-common.nix
-- keeps this running as a launchd agent (Macs) or systemd user service (stratus).
-- Run by hand: rex do host-suffix.lua --all host=<name> [only=<label prefix>] [dry=true]
-- (labels already ending in any "@<name>" are left alone)
local host = rex.args.host
assert(host and host ~= "", "host=<name> is required")
local suffix = "@" .. host
local only = rex.args.only
local dry = rex.args.dry == true or rex.args.dry == "true"
local MAX = 128 -- longest label Rex accepts

local function fix(s)
  local label = s.label or ""
  -- Any trailing "@<name>" counts as suffixed, not only ours: a second copy with another
  -- host= (a by-hand run) would otherwise rename back and forth with this one forever.
  if label == "" or label:match("@[%w._-]+$") then return end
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
  local ok, r = pcall(rex.call, "session.list")
  if not ok or type(r) ~= "table" or r.sessions == nil then return false end
  for _, s in ipairs(r.sessions) do fix(s) end
  return true
end

sweep()
rex.on("session_created", sweep)
rex.on("session_label_changed", sweep)
-- Once a minute: catch anything the events missed, and exit when the server stops answering
-- (Rex quit or updated) so launchd/systemd start a fresh copy against the new server.
rex.every(60, function()
  if not sweep() then rex.stop(1) end
end)
