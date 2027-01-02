-- Test only: a user patch that test_sync_sources.py puts next to the real ones. It opens
-- the sheets of each case in a real KOReader, takes screenshots, answers them and writes
-- down what happened. The cases come from <koreader>/cases.json.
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

local function yes() return true end
local size = read("size.json").size
if size == "kindle" then Device.isKindle = yes end
if size == "phone" then Device.isAndroid = yes end

-- The texts under a widget, in reading order.
local function texts(widget)
    local found = {}
    local function walk(w, depth)
        if type(w) ~= "table" or depth > 14 then return end
        if type(w.text) == "string" and #w == 0 then table.insert(found, w.text) end
        for _, child in ipairs(w) do walk(child, depth + 1) end
    end
    walk(widget[1], 0)
    return found
end

local function tap(x, y)
    local Geom = require("ui/geometry")
    UIManager:sendEvent(require("ui/event"):new("Gesture", { ges = "tap", pos = Geom:new{ x = x, y = y, w = 0, h = 0 }, time = 0 }))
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
    local function page(percent) return math.floor(pages * percent / 100 + 0.5) end
    local function progress(percent)
        return ui.paging and page(percent) or doc:getPageXPointer(page(percent))
    end
    local function go(percent)
        if ui.paging then ui.paging:onGotoPage(page(percent)) else ui.rolling:onGotoXPointer(progress(percent)) end
    end
    local function turn(pages_on) (ui.paging or ui.rolling):onGotoViewRel(pages_on) end
    local function theirs(percent)
        return { percentage = percent / 100, progress = case.nowhere and "/body/nowhere[7]" or progress(percent),
            device = "Example Bridge", device_id = "bridge", timestamp = os.time() }
    end
    local function answer(percent)
        write("answer.json", { name = case.name, reply = case.reply, details = case.details, slow = case.slow, progress = theirs(percent) })
    end
    local title = ui.doc_props.display_title
    ui.doc_props.display_title = case.title or title
    kosync.settings.sync_forward, kosync.settings.sync_backward = case.forward or 1, case.backward or 1
    go(case.here)
    if case.scrolled then turn(1) end
    local function at() return ui.paging and ui.paging:getTopPage() or ui:getCurrentPage() end
    local function exactly() return ui.paging and ui.paging:getTopPosition() or kosync:getLastProgress() end
    local start_at = { exactly(), at() }
    local turned = case.newer and os.time() + 1000 or 0
    kosync.last_page_turn_timestamp = turned
    if case.night then Device.screen:toggleNightMode() end
    kosync.move_ask_first = case.ask_first
    answer(case.new)
    local result = { name = case.name, pages = pages, from = start_at[2] }
    results[index] = result
    local start = time.now()
    kosync:getProgress(false, case.by_hand)
    kosync.move_ask_first = nil
    result.blocked = seconds(start)
    result.moved_at_once = math.floor(kosync:getLastPercent() * 100 + 0.5)
    result.pulled = kosync.pull_timestamp ~= 0
    if case.back_by_hand then go(case.here) end
    if case.turn then turn(1) end

    local function done()
        result.percent = math.floor(kosync:getLastPercent() * 100 + 0.5)
        result.exactly_back = exactly() == start_at[1] and at() == start_at[2]
        result.turned_kept = kosync.last_page_turn_timestamp == turned
        result.pending = kosync:currentMove() ~= nil
        if case.night then Device.screen:toggleNightMode() end
        ui.doc_props.display_title = title
        kosync.pull_timestamp = 0
        UIManager:scheduleIn(0.1, run, ui, index + 1)
    end
    local function look()
        local widget = UIManager:getTopmostVisibleWidget()
        if not (widget and widget.modal and widget.text) then
            if seconds(start) > (case.quiet and 1.5 or 8) then
                result.shown = false
                return done()
            end
            UIManager:scheduleIn(0.05, look)
            return
        end
        if case.again and not result.first then -- pulls while the sheet is open
            result.first = widget
            for _, percent in ipairs({ case.new, case.again }) do
                answer(percent)
                kosync.pull_timestamp = 0
                kosync:getProgress(false, false)
                if percent == case.new then result.same_leaves_it = UIManager:isWidgetShown(widget) end
            end
            result.first_still_open = UIManager:isWidgetShown(widget)
            UIManager:scheduleIn(0.05, look)
            return
        end
        result.first = nil
        result.shown, result.after, result.text = true, seconds(start), widget.text
        result.sheet = widget.move ~= nil
        UIManager:forceRePaint()
        Device.screen:shot(home .. "/" .. case.name .. ".png")
        if not result.sheet then
            UIManager:close(widget)
            return done()
        end
        local frame = widget.frame.dimen
        result.texts = texts(widget)
        result.fits = frame.x >= 0 and frame.y >= 0 and frame.x + frame.w <= Device.screen:getWidth()
            and frame.y + frame.h <= Device.screen:getHeight()
        result.now, result.to = at(), widget.move.to.page
        widget.move.held = widget.move.held or case.held
        if case.press == "beside" then
            tap(5, 5)
            result.still_open = UIManager:isWidgetShown(widget)
            if result.still_open then widget.keep_button.callback() end
        elseif case.press == "on it" then
            tap(frame.x + math.floor(frame.w / 2), frame.y + 30)
            result.still_open = UIManager:isWidgetShown(widget)
            widget.back_button.callback()
        elseif case.press == "gone" then
            UIManager:close(widget)
        else
            local button = (case.press == "Keep" and widget.keep_button or widget.back_button).frame.dimen
            tap(button.x + math.floor(button.w / 2), button.y + math.floor(button.h / 2))
        end
        UIManager:scheduleIn(0.3, done)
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
