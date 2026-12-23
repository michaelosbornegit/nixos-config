-- Test only: a user patch that test_sync_sources.py puts next to the real ones. It opens
-- the popups of each case in a real KOReader, takes screenshots, presses a button and
-- writes down what happened. The cases come from <koreader>/cases.json.
local DataStorage = require("datastorage")
local Device = require("device")
local JSON = require("json")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local userpatch = require("userpatch")

local home = DataStorage:getDataDir()
local function read(name)
    local file = assert(io.open(home .. "/" .. name))
    local data = JSON.decode(file:read("*a"))
    file:close()
    return data
end
local function write(name, data)
    local file = assert(io.open(home .. "/" .. name .. ".tmp", "w"))
    file:write(JSON.encode(data))
    file:close()
    os.rename(home .. "/" .. name .. ".tmp", home .. "/" .. name)
end

local cases, results, started = read("cases.json"), {}, false

local function seconds(since) return time.to_s(time.now() - since) end

local function press(widget, text)
    local found
    local function walk(w, depth)
        if found or type(w) ~= "table" or depth > 12 then return end
        if w.text == text and w.callback then found = w return end
        for _, child in ipairs(w) do walk(child, depth + 1) end
    end
    walk(widget, 0)
    assert(found, "no button " .. text)
    found.callback()
end

local function percentAt(ui, xpointer)
    local here = ui.document:getXPointer()
    ui.rolling:onGotoXPointer(xpointer)
    local percent = ui.kosync:getLastPercent()
    ui.rolling:onGotoXPointer(here)
    return percent
end

local function run(ui, index)
    local case = cases[index]
    if not case then
        write("results.json", results)
        UIManager:quit(0)
        return
    end
    local doc, kosync = ui.document, ui.kosync
    local pages = doc:getPageCount()
    local function xpointer(percent) return doc:getPageXPointer(math.floor(pages * percent / 100 + 0.5)) end
    ui.rolling:onGotoXPointer(xpointer(case.here))
    kosync.last_page_turn_timestamp = case.newer and os.time() + 1000 or 0
    write("answer.json", {
        name = case.name, reply = case.reply, details = case.details, slow = case.slow,
        progress = { percentage = case.arrive and percentAt(ui, xpointer(case.new)) or case.new / 100, progress = xpointer(case.new), device = "Example Bridge",
            device_id = "bridge", timestamp = os.time() },
    })
    local result = { name = case.name }
    results[index] = result
    local start = time.now()
    kosync:getProgress(false, case.by_hand)
    result.blocked = seconds(start)
    result.moved_at_once = math.floor(kosync:getLastPercent() * 100 + 0.5)
    result.pulled = kosync.pull_timestamp ~= 0
    if case.arrive then ui.rolling:onGotoXPointer(xpointer(case.new)) end
    if case.turn then ui.rolling:onGotoViewRel(1) end
    local before = kosync:getLastPercent()

    local function look()
        local widget = UIManager:getTopmostVisibleWidget()
        if not (widget and widget.modal and widget.text) then
            if seconds(start) > 8 or (case.close or case.arrive) and seconds(start) > 1.5 then
                result.shown = false
                kosync.pull_timestamp = 0
                run(ui, index + 1)
                return
            end
            UIManager:scheduleIn(0.05, look)
            return
        end
        result.shown, result.after, result.text = true, seconds(start), widget.text
        result.question = widget.ok_callback ~= nil
        if case.again and not result.first then -- a second pull while the first popup is open
            result.first = widget
            kosync.pull_timestamp = 0
            kosync:getProgress(false, false)
            result.first_still_open = UIManager:isWidgetShown(result.first)
            UIManager:scheduleIn(0.05, look)
            return
        elseif case.again then
            if widget == result.first then
                assert(seconds(start) < 8, "no second popup")
                UIManager:scheduleIn(0.05, look)
                return
            end
            result.first = nil
        end
        UIManager:forceRePaint()
        Device.screen:shot(home .. "/" .. case.name .. ".png")
        if result.question then
            press(widget, case.press or "Cancel")
        else
            UIManager:close(widget)
        end
        result.moved = kosync:getLastPercent() ~= before
        result.percent = math.floor(kosync:getLastPercent() * 100 + 0.5)
        kosync.pull_timestamp = 0
        UIManager:scheduleIn(0.1, run, ui, index + 1)
    end
    if case.close then kosync:onCloseWidget() end
    UIManager:scheduleIn(0.05, look)
end

userpatch.registerPatchPluginFunc("kosync", function(KOSync)
    if started then return end
    started = true
    local onReaderReady = KOSync.onReaderReady
    KOSync.onReaderReady = function(self, ...)
        if onReaderReady then onReaderReady(self, ...) end
        assert(self.sync_sources_patched, "the patch isn't applied")
        UIManager:scheduleIn(1, function()
            local widget = UIManager:getTopmostVisibleWidget()
            while widget and widget.modal do -- first-start messages
                UIManager:close(widget)
                widget = UIManager:getTopmostVisibleWidget()
            end
            run(self.ui, 1)
        end)
    end
end)
