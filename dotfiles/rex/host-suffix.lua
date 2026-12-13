-- Appends "@<host>" to every session label on this machine's Rex server, so the Rex
-- window title ("<pane title> - <session label>") says which machine a session runs on.
-- Rex runs event handlers only in `rex do` scripts, never from init.lua, so home-common.nix
-- keeps this running as a launchd agent (Macs) or systemd user service (stratus).
-- Run by hand: rex do host-suffix.lua --all host=<name> [only=<label prefix>] [dry=true]
-- (labels already ending in any "@<name>" are left alone; dry=true lists once and exits)
local host = tostring(rex.args.host or "")
assert(host:match("^[%w._-]+$"), "host=<name> is required: letters, digits, '.', '_' or '-'")
local suffix = "@" .. host
local only = rex.args.only ~= nil and tostring(rex.args.only) or nil
local dry = rex.args.dry == true or rex.args.dry == "true"
local MAX = 128 -- longest label Rex accepts

-- The first n bytes of s, without splitting a UTF-8 character (Rex's Lua is 5.1: no utf8 lib).
local function cut(s, n)
  if #s <= n then return s end
  while n > 0 do
    local b = s:byte(n + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end -- s[n+1] starts a character
    n = n - 1
  end
  return s:sub(1, n)
end

local failed = {} -- labels the server refused, so a sweep doesn't retry them forever

-- `rex do --all` may only set_label on sessions created after it subscribed; the server
-- refuses the rest ("stream is not attached to session"). The CLI can rename any session,
-- so fall back to it; rex.exec takes an argv, so a label can hold anything.
local function rename(id, label)
  local r, err = rex.call("session.set_label", { session_id = id, label = label })
  if r ~= nil then return true end
  local ok, res = pcall(rex.exec, { "rex", "--autostart=false", "session", "rename", id, label })
  if ok and type(res) == "table" and res.ok then return true end
  local why = ok and type(res) == "table" and (res.stderr or ""):gsub("%s+$", "") or tostring(res)
  return false, tostring(err) .. "; rex session rename: " .. why
end

local function fix(s)
  local label = s.label or ""
  -- Ours, or any trailing "@<name>": a second copy with another host= (a by-hand run)
  -- would otherwise rename back and forth with this one forever.
  if label == "" or label:sub(-#suffix) == suffix or label:match("@[%w._-]+$") then return end
  if only and label:sub(1, #only) ~= only then return end
  local new = cut(label, MAX - #suffix) .. suffix
  if dry then
    print(("would rename %q -> %q"):format(label, new))
  elseif failed[s.session_id] ~= label then
    local ok, err = rename(s.session_id, new)
    if not ok then
      failed[s.session_id] = label
      io.stderr:write(("rename %q failed: %s\n"):format(label, err))
    end
  end
end

-- One list call covers creates and renames alike; our own rename fires
-- session_label_changed again, which then finds nothing to do. Returns false only when
-- the call failed (an empty server lists no sessions, which is fine).
local function sweep()
  local ok, r = pcall(rex.call, "session.list")
  if not ok or type(r) ~= "table" then return false end
  for _, s in ipairs(r.sessions or {}) do fix(s) end
  return true
end

-- The server this copy subscribed to; a different one means Rex restarted underneath us.
local function instance()
  local ok, r = pcall(rex.call, "server.status")
  return ok and type(r) == "table" and r.instance_id or nil
end

sweep()
if dry then return end
local started = instance()
rex.on("session_created", sweep)
rex.on("session_label_changed", sweep)
-- Once a minute: catch anything the events missed, and exit when the server stops
-- answering or is a new one (Rex quit, updated or restarted), so launchd/systemd start a
-- fresh copy subscribed to the server that is running now.
rex.every(60, function()
  if not sweep() or instance() ~= started then rex.stop(1) end
end)
