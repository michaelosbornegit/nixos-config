-- Shows where the new place came from in the popup in which kosync asks whether to sync,
-- and in the message after a pull by hand. Installed by `koreader-settings install`; edit
-- it in the repo (dotfiles/koreader), not here.
--
-- kosync names only the device that sent the place last, and a server that syncs other
-- apps too can put its own name there. So ask the server (kosync's custom_server):
--   GET /reading-sources?document=<the book's kosync digest>
--   { "current": { "percent": 31.4, "source": <id in sources, or null> },
--     "sources": [ { "id", "app", "device", "deviceId", "at": <epoch s, or null>, "percent" } ] }
--
-- kosync still decides whether to ask, and Cancel and OK are its own. This patch holds back
-- the finished popup while a subprocess asks the server, for TIMEOUT seconds at most, and
-- changes only its text. Reading goes on meanwhile. Without an answer the popup keeps
-- kosync's text, plus a line that says so.

local Device = require("device")
local Font = require("ui/font")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local logger = require("logger")
local time = require("ui/time")
local userpatch = require("userpatch")
local C = ffi.C

local TIMEOUT = 4        -- seconds to wait for the server, all in all
local STEP = 0.2         -- seconds between looks at the subprocess
local MAX_BYTES = 32768  -- fits in the pipe, so the subprocess never waits for us
local MAX_OTHERS = 4     -- other places listed
local TOLERANCE = 3      -- points between kosync's percentage and the server's for one place
local FONT_SIZE = 20     -- of the details (KOReader's popups use 24), so most lines fit
local MESSAGE_TIME = 10  -- seconds the message after a pull by hand stays

local UNAVAILABLE = "Details of where it came from aren't available."

-- Text --------------------------------------------------------------------------------

-- JSON null can be a function or userdata, so go by type.
local function str(v) return type(v) == "string" and v ~= "" and v or nil end
local function num(v) return type(v) == "number" and v == v and math.abs(v) < 1e11 and v or nil end

local NBSP = "\u{00A0}" -- a time and its percentage stay on one line

local function clock(at)
    if G_reader_settings:nilOrFalse("twelve_hour_clock") then return os.date("%H:%M", at) end
    return (os.date("%I:%M" .. NBSP .. "%p", at):gsub("^0", ""))
end

local function when(at, now)
    local date, today = os.date("*t", at), os.date("*t", now)
    -- Days between the two dates; noon, so that a clock change doesn't matter.
    local function noon(d) return os.time({ year = d.year, month = d.month, day = d.day, hour = 12 }) end
    local days = math.floor((noon(today) - noon(date)) / 86400 + 0.5)
    if days == 0 then return "today " .. clock(at) end
    if days == 1 then return (date.hour >= 18 and "last night " or "yesterday ") .. clock(at) end
    if days > 1 and days < 7 then return os.date("%A ", at) .. clock(at) end
    local day = os.date("%b ", at) .. date.day
    if date.year ~= today.year then return day .. ", " .. date.year end
    return day .. ", " .. clock(at)
end

-- Two percentages, with decimals only if they would look the same without.
local function percents(a, b)
    for _, format in ipairs({ "%.0f%%", "%.1f%%" }) do
        local x, y = format:format(a), format:format(b)
        if x ~= y or a == b then return x, y end
    end
    return ("%.2f%%"):format(a), ("%.2f%%"):format(b)
end

local function name(source, device_id)
    local app, device = str(source.app), str(source.device)
    if device == "Phone" and app then device = "phone" end
    local text
    if app == "KOReader" and device == "Kindle" then
        text = device -- nothing else reports from there
    elseif app and device then
        text = app .. " on " .. device
    else
        text = app or device or "Unknown app"
    end
    if device_id and source.deviceId == device_id then text = text .. " (this device)" end
    return text
end

-- The lines about the sources, or nil if the answer makes no sense.
local function describe(answer, new, device_id, now)
    if type(answer) ~= "table" or type(answer.current) ~= "table" or type(answer.sources) ~= "table" then
        return nil
    end
    local sources = {}
    for _, source in ipairs(answer.sources) do
        if type(source) == "table" then table.insert(sources, source) end
    end
    table.sort(sources, function(a, b) return (num(a.at) or 0) > (num(b.at) or 0) end)

    -- The server's place may have moved on since kosync asked. Then its source isn't the
    -- source of the place on offer.
    local id, percent = answer.current.source, num(answer.current.percent)
    if not (type(id) == "string" or type(id) == "number") or not percent or math.abs(percent - new) > TOLERANCE then
        id = nil
    end
    local from, others = nil, {}
    for _, source in ipairs(sources) do
        if id and not from and source.id == id then from = source else table.insert(others, source) end
    end

    local function at(source)
        return num(source.at) and when(source.at, now) or "time unknown"
    end
    local lines = {}
    if from then
        table.insert(lines, "From: " .. name(from, device_id) .. ", " .. at(from))
    else
        table.insert(lines, "Where it came from is unknown.")
    end
    if #others > 0 then table.insert(lines, "") end
    for i, source in ipairs(others) do
        if i > MAX_OTHERS then break end
        local line = name(source, device_id) .. ": " .. at(source)
        if num(source.percent) then line = line .. ("," .. NBSP .. "%.0f%%"):format(source.percent) end
        table.insert(lines, line)
    end
    return table.concat(lines, "\n")
end

local function bold(text)
    return TextBoxWidget.PTF_HEADER .. TextBoxWidget.PTF_BOLD_START .. text .. TextBoxWidget.PTF_BOLD_END
end

local function question(kosync_text, new, old, details)
    local to, here = percents(new, old)
    if details then
        local move = new < old and "Move BACK to %s?" or "Move to %s?"
        return bold(move:format(to)) .. "\nYou are at " .. here .. " here.\n\n" .. details
    end
    local place = new < old and "This moves you BACK: you are at %s here." or "You are at %s here."
    return kosync_text .. "\n\n" .. place:format(here) .. "\n" .. UNAVAILABLE
end

local function message(kosync_text, new, old, details)
    local to, here = percents(new, old)
    local moved = (new < old and "Moved BACK to %s." or "Moved to %s."):format(to)
    local from = "\nYou were at " .. here .. ".\n\n"
    if details then return bold(moved) .. from .. details end
    return kosync_text .. "\n\n" .. moved .. from .. UNAVAILABLE
end

-- Asking the server -------------------------------------------------------------------

-- In the subprocess. Returns the body of a 200, else nil. Through ssl.https like kosync's
-- own requests, so a patch that adds headers to those covers this one too.
local function request(server, digest)
    local socketutil = require("socketutil")
    local url = server:gsub("/+$", "") .. "/reading-sources?document=" .. require("socket.url").escape(digest)
    local http = url:match("^https:") and require("ssl.https") or require("socket.http")
    local chunks = {}
    socketutil:set_timeout(TIMEOUT, TIMEOUT)
    local ok, code = http.request({
        url = url,
        method = "GET",
        headers = { ["accept"] = "application/json" },
        sink = socketutil.table_sink(chunks),
    })
    if ok and code == 200 then return table.concat(chunks) end
    print("sync-sources: no details:", code)
end

local function collect(pid)
    if not ffiUtil.isSubProcessDone(pid) then UIManager:scheduleIn(1, collect, pid) end
end

-- Calls done(answer or nil) once, later. Returns a function that calls it off.
local function ask(kosync, digest, done)
    local server = kosync.settings.custom_server
    local pid, fd
    if type(server) == "string" and server:match("^https?://") then
        pid, fd = ffiUtil.runInSubProcess(function(_, child_fd)
            local body = request(server, digest)
            ffiUtil.writeToFD(child_fd, body and #body <= MAX_BYTES and body or "", true)
        end, true)
        if not pid then logger.warn("sync-sources:", fd) end
    end
    local deadline

    local function finish()
        if not pid then return "" end
        local exited = ffiUtil.isSubProcessDone(pid)
        local body = ""
        if exited or ffiUtil.getNonBlockingReadSize(fd) ~= 0 then
            body = ffiUtil.readAllFromFD(fd) or ""
        else
            ffiUtil.terminateSubProcess(pid)
            C.close(fd)
        end
        if not exited then collect(pid) end
        pid = nil
        return body
    end
    local function look()
        -- Not before the first look: UIManager's clock stands still during a task, and kosync's
        -- requests may have taken seconds of this one.
        deadline = deadline or UIManager:getElapsedTimeSinceBoot() + time.s(TIMEOUT - STEP)
        if pid and ffiUtil.getNonBlockingReadSize(fd) == 0 and not ffiUtil.isSubProcessDone(pid)
                and UIManager:getElapsedTimeSinceBoot() < deadline then
            UIManager:scheduleIn(STEP, look)
            return
        end
        local body = finish()
        local ok, answer = pcall(require("json").decode, body)
        done(ok and answer or nil)
    end
    UIManager:scheduleIn(pid and STEP or 0, look)
    return function()
        UIManager:unschedule(look)
        finish()
    end
end

-- Holding back the popup --------------------------------------------------------------

local cancel_pending -- calls off the popup that is waiting for its details
local function cancelPending()
    if cancel_pending then cancel_pending() end
    cancel_pending = nil
end

local shown -- the last popup, which may still be open
local function closeShown()
    if shown and UIManager:isWidgetShown(shown) then UIManager:close(shown) end
    shown = nil
end

local function changeText(widget, text, details)
    widget.text = text
    if details then widget.face = Font:getFace("infofont", FONT_SIZE) end
    -- Reading went on until now: don't take a page turn for an answer.
    widget.flush_events_on_show = true
    widget:free()
    widget:init()
end

local function showWithDetails(kosync, digest, widget, new, old, moved)
    cancelPending()
    closeShown() -- OK on it would move to an outdated place
    local function show(answer)
        if Device.screen_saver_mode then -- asleep again: after the wake
            UIManager:scheduleIn(2, show, answer)
            cancel_pending = function() UIManager:unschedule(show) end
            return
        end
        cancel_pending = nil
        -- Pages turned meanwhile may have led to the very place: nothing left to ask.
        if not moved and kosync:getLastPercent() * 100 == new then return end
        local ok, err = pcall(function()
            local details = describe(answer, new, kosync.device_id, os.time())
            if moved then
                widget.timeout = MESSAGE_TIME
                changeText(widget, message(widget.text, new, old, details), details)
            else
                changeText(widget, question(widget.text, new, kosync:getLastPercent() * 100, details), details)
            end
        end)
        if not ok then logger.warn("sync-sources:", err) end
        shown = widget
        UIManager:show(widget)
    end
    cancel_pending = ask(kosync, digest, show)
end

-- Runs kosync's own handling of the server's answer and catches the one widget we want: the
-- question, or the message after a pull by hand has moved the place.
local function handle(kosync, interactive, digest, callback, ok, body)
    local old = kosync:getLastPercent() * 100
    local moved, caught = false, nil
    local show, syncToProgress = UIManager.show, rawget(kosync, "syncToProgress")
    kosync.syncToProgress = function(self, ...)
        self.syncToProgress = syncToProgress
        local result = self:syncToProgress(...)
        moved = true
        return result
    end
    UIManager.show = function(self, widget, ...)
        if not caught and type(widget) == "table" and (interactive and moved or not interactive and widget.ok_callback) then
            caught = widget
            return
        end
        return show(self, widget, ...)
    end
    local done, err = pcall(callback, ok, body)
    UIManager.show, kosync.syncToProgress = show, syncToProgress
    if caught then
        local asked, problem = pcall(showWithDetails, kosync, digest, caught, body.percentage * 100, old, moved)
        if not asked then
            logger.warn("sync-sources:", problem)
            UIManager:show(caught)
        end
    end
    if not done then error(err, 0) end
end

userpatch.registerPatchPluginFunc("kosync", function(KOSync)
    if KOSync.sync_sources_patched then return end
    KOSync.sync_sources_patched = true

    local getProgress = KOSync.getProgress
    KOSync.getProgress = function(self, ensure_networking, interactive, ...)
        -- The digest and the answer pass through the client, so wrap it for this call.
        local Client = require("KOSyncClient")
        local get_progress = Client.get_progress
        Client.get_progress = function(client, user, key, digest, callback)
            return get_progress(client, user, key, digest, function(ok, body)
                return handle(self, interactive, digest, callback, ok, body)
            end)
        end
        local ok, result = pcall(getProgress, self, ensure_networking, interactive, ...)
        Client.get_progress = get_progress
        if not ok then error(result, 0) end
        return result
    end

    local onCloseWidget = KOSync.onCloseWidget
    KOSync.onCloseWidget = function(self, ...)
        cancelPending()
        closeShown()
        return onCloseWidget(self, ...)
    end
end)
