-- Applies the settings declared in nixos-config (dotfiles/koreader) at every KOReader
-- start, before reader.lua opens its settings files. Installed by `koreader-settings
-- install`; edit it in the repo, not here.
--
-- In <koreader>/declared-settings/:
--   declared.lua  what the repo wants (written by the install)
--   applied.lua   what this patch last applied. A value that is neither declared nor
--                 last applied was changed on the device, in KOReader's menus
--   pending.lua   those changes, saved before they are overwritten, until
--                 `koreader-settings capture` has shown them
-- All three: { ["settings.reader.lua"] = { ["footer/time"] = { value = true } } }.
-- A "/" goes one table down; { unset = true } stands for a key that isn't there.

local DataStorage = require("datastorage")
local dump = require("dump")
local ffiUtil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local data_dir = DataStorage:getDataDir()
local state_dir = data_dir .. "/declared-settings"
local FILES = { "settings.reader.lua", "settings/gestures.lua" }

-- Reads a `return { … }` file as data: it gets no globals to call. nil unless it
-- parses to a table.
local function readTable(path)
    if lfs.attributes(path, "mode") ~= "file" then return nil end
    local chunk = loadfile(path)
    if not chunk then return nil end
    setfenv(chunk, {})
    local ok, data = pcall(chunk)
    return ok and type(data) == "table" and data or nil
end

local function equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not equal(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

-- Writes next to the file, reads it back, then renames over it: a crash or a full disk
-- leaves the old file as it was.
local function writeTable(path, data)
    local tmp = path .. ".declared-tmp"
    local file = io.open(tmp, "wb")
    if not file then return false end
    local ok = file:write("-- ", path, "\nreturn ", dump(data, nil, true), "\n")
    ok = ok and file:flush()
    if ok then ffiUtil.fsyncOpenedFile(file) end
    ok = file:close() and ok
    local written = ok and readTable(tmp)
    if not written or not equal(written, data) or not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    ffiUtil.fsyncDirectory(path)
    return true
end

-- The table that holds a "a/b/c" path and its last key; nil if a table on the way is
-- missing. Those are never created: KOReader fills in its own defaults only when the
-- whole table is absent, so a partial one would lose them.
local function locate(data, path)
    local parent, key = data, path
    while key:find("/", 1, true) do
        local head, rest = key:match("^([^/]+)/(.+)$")
        parent, key = parent[head], rest
        if type(parent) ~= "table" then return nil end
    end
    return parent, key
end

local function matches(entry, value)
    if entry.unset then return value == nil end
    return equal(entry.value, value)
end

local declared = readTable(state_dir .. "/declared.lua")
if not declared then
    logger.info("declared-settings: nothing declared")
    return
end
local applied = readTable(state_dir .. "/applied.lua") or {}
local pending = readTable(state_dir .. "/pending.lua") or {}
local new_applied, new_data = {}, {}
local pending_changed = false

for _, name in ipairs(FILES) do
    local data = declared[name] and readTable(data_dir .. "/" .. name)
    new_applied[name] = applied[name]
    if declared[name] and not data then
        logger.warn("declared-settings: left alone, missing or not readable:", name)
    elseif data then
        local last, now, changed = applied[name] or {}, {}, false
        for path, want in pairs(declared[name]) do
            local parent, key = locate(data, path)
            if parent then
                local have = parent[key]
                if not matches(want, have) then
                    -- Before the first run nothing was applied: keep what was set then too.
                    local by_user
                    if last[path] then
                        by_user = not matches(last[path], have)
                    else
                        by_user = have ~= nil
                    end
                    if by_user then
                        pending[name] = pending[name] or {}
                        pending[name][path] = have == nil and { unset = true } or { value = have }
                        pending_changed = true
                    end
                    parent[key] = want.value
                    changed = true
                    logger.info("declared-settings: applying", path, by_user and "(was changed here, saved)" or "")
                end
                now[path] = want
            else
                now[path] = last[path]
            end
        end
        new_applied[name] = now
        if changed then new_data[name] = data end
    end
end

-- Order matters: the changes made here first, and nothing overwritten if that fails.
if pending_changed and not writeTable(state_dir .. "/pending.lua", pending) then
    logger.warn("declared-settings: can't save the changes made here, applying nothing")
    return
end
for _, name in ipairs(FILES) do
    if new_data[name] and not writeTable(data_dir .. "/" .. name, new_data[name]) then
        logger.warn("declared-settings: can't write", name)
        new_applied[name] = applied[name]
    end
end
if not equal(new_applied, applied) then
    writeTable(state_dir .. "/applied.lua", new_applied)
end
