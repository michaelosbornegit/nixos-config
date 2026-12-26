-- Progress sync that moves first and asks after. When kosync wants to ask whether to go to
-- another device's place, and after a pull by hand, the book goes there at once, and a sheet
-- at the bottom shows which device moved it, how far and where to: "Keep" stays, "Go back"
-- returns to the exact place from before. Installed by `koreader-settings install`; edit it
-- in the repo (dotfiles/koreader), not here.
--
-- kosync names only the device that sent the place last, and a server that syncs other
-- apps too can put its own name there. So ask the server (kosync's custom_server):
--   GET /reading-sources?document=<the book's kosync digest>
--   { "current": { "percent": 31.4, "source": <id in sources, or null> },
--     "sources": [ { "id", "app", "device", "deviceId", "at": <epoch s, or null>, "percent" } ] }
--
-- kosync still decides whether to move: "Never" doesn't, "Silently" moves with kosync's own
-- message. The sheet waits for the server, for TIMEOUT seconds at most, while a subprocess
-- asks it. Reading goes on meanwhile, and a page turned isn't an answer. Without details the
-- sheet comes all the same, and says so.
--
-- 20-offline-sync.lua hooks in with these methods of kosync:
--   moveBegins(move)       before the book moves. May set move.held: the place from before
--                          still has to be sent, so a tap beside the sheet doesn't answer
--   moveEnds(move, answer) "keep", "back" or nil: no answer, then the book is back too, or
--                          (move.closing) it is being closed
--   move_ask_first, move_turned  set while kosync handles a place: to ask, and move only on
--                          a yes; and when the last page was really turned

local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Button = require("ui/widget/button")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local FocusManager = require("ui/widget/focusmanager")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local OverlapGroup = require("ui/widget/overlapgroup")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local logger = require("logger")
local time = require("ui/time")
local userpatch = require("userpatch")
local util = require("util")
local _ = require("gettext")
local C = ffi.C
local Screen = Device.screen

local TIMEOUT = 4        -- seconds to wait for the server, all in all
local STEP = 0.2         -- seconds between looks at the subprocess
local MAX_BYTES = 32768  -- fits in the pipe, so the subprocess never waits for us
local TOLERANCE = 3      -- points between kosync's percentage and the server's for one place
local APART = 0.5        -- points from which another device is at a different place
local MAX_NAME = 48      -- characters of a device's name

-- Text --------------------------------------------------------------------------------

-- JSON null can be a function or userdata, so go by type.
local function str(v) return type(v) == "string" and v ~= "" and v or nil end
local function num(v) return type(v) == "number" and v == v and math.abs(v) < 1e11 and v or nil end

local NBSP = "\u{00A0}" -- keeps what belongs together on one line

local function clock(at)
    if G_reader_settings:nilOrFalse("twelve_hour_clock") then return os.date("%H:%M", at) end
    return (os.date("%I:%M" .. NBSP .. "%p", at):gsub("^0", ""))
end

local function when(at, now)
    local date, today = os.date("*t", at), os.date("*t", now)
    -- Days between the two dates; noon, so that a clock change doesn't matter.
    local function noon(d) return os.time({ year = d.year, month = d.month, day = d.day, hour = 12 }) end
    local days = math.floor((noon(today) - noon(date)) / 86400 + 0.5)
    local day
    if days == 0 then
        day = "today"
    elseif days == 1 then
        day = "yesterday"
    elseif days > 1 and days < 7 then
        day = os.date("%A", at)
    else
        day = os.date("%b ", at) .. date.day
        if date.year ~= today.year then day = day .. ", " .. date.year end
    end
    return day .. " at " .. clock(at)
end

-- Two percentages, with decimals only if they would look the same without.
local function percents(a, b)
    for _, format in ipairs({ "%.0f%%", "%.1f%%" }) do
        local x, y = format:format(a), format:format(b)
        if x ~= y or a == b then return x, y end
    end
    return ("%.2f%%"):format(a), ("%.2f%%"):format(b)
end

local function name(source)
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
    local chars = util.splitToChars(text)
    if #chars > MAX_NAME then text = table.concat(chars, "", 1, MAX_NAME - 1) .. "…" end
    return text
end

-- Like "38 pages back", on one line.
local function pages(n, way) return n .. NBSP .. (n == 1 and "page" or "pages") .. NBSP .. way end

-- What the sheet says: { headline, note, also }. `answer` is the server's, or nil.
local function describe(move, answer, now)
    local device_id, new = move.kosync.device_id, move.theirs.percentage * 100
    local from, also
    local note = "Couldn't load which device moved it."
    if type(answer) == "table" and type(answer.current) == "table" and type(answer.sources) == "table" then
        note = "The server doesn't know which device moved it."
        -- The server's place may have moved on since kosync asked. Then its source isn't the
        -- source of this one.
        local id, percent = answer.current.source, num(answer.current.percent)
        if not (type(id) == "string" or type(id) == "number") or not percent or math.abs(percent - new) > TOLERANCE then
            id = nil
        end
        local function apart(percentage, place) return math.abs(percentage - place.percentage * 100) >= APART end
        for _, source in ipairs(answer.sources) do
            if type(source) ~= "table" then
                source = {}
            elseif id and not from and source.id == id then
                from = source
            elseif num(source.percent) and not (device_id and source.deviceId == device_id)
                    and apart(source.percent, move.from) and apart(source.percent, move.to)
                    and (not also or (num(source.at) or 0) > (num(also.at) or 0)) then
                also = source -- the latest one that is somewhere else
            end
        end
    end
    if from then note = num(from.at) and when(from.at, now):gsub("^%l", string.upper) or nil end
    if also then
        also = ("Also: %s,%s%.0f%%"):format(name(also), NBSP, also.percent)
            .. (num(also.at) and ", " .. when(also.at, now) or "")
    end
    local who = from and not (device_id and from.deviceId == device_id) and name(from) or nil
    local forward = move.to.page > move.from.page
    local far = math.abs(move.to.page - move.from.page)
    local headline
    if move.ask_first then
        headline = (who or "Your place") .. " is " .. pages(far, forward and "ahead" or "back")
    else
        headline = (who and who .. " moved you " or "Your place moved ") .. pages(far, forward and "forward" or "back")
    end
    return { headline = headline, note = note, also = also }
end

-- The sheet ---------------------------------------------------------------------------

local function thisDevice()
    return Device:isAndroid() and "This phone" or Device:isKindle() and "This Kindle" or "This device"
end

-- The whole book with the old and the new place. `s` scales sizes. Returns the picture and
-- where the two markers are.
local function drawTrack(from, to, width, s)
    local inset = s(5)
    local function X(place) return inset + math.max(0, math.min(1, place.percentage)) * (width - 2 * inset) end
    local a, b = X(from), X(to)
    local left, right = math.min(a, b), math.max(a, b)
    local has_arrow = right - left >= s(24) -- between markers that touch it would be a blot
    local top, bar = has_arrow and s(48) or s(14), s(12)
    local height, middle = top + bar + s(12), top + bar / 2
    local function rect(x, y, w, h, radius, color)
        return ('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" rx="%.1f" fill="%s"/>'):format(x, y, w, h, radius, color)
    end
    local svg = {
        ('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">'):format(width, height, width, height),
        rect(0, 0, width, height, 0, "#fff"),
        rect(0, top, width, bar, bar / 2, "#ddd"),
        rect(0, top, math.max(left, bar), bar, bar / 2, "#aaa"),
        rect(left, top, right - left, bar, 0, "#555"),
        rect(a - s(3), middle - s(11), s(5), s(22), s(2), "#777"),
        rect(b - s(4), middle - s(15), s(8), s(30), s(4), "#000"),
    }
    if has_arrow then
        local way = b > a and 1 or -1
        local lift = math.min((right - left) / 4, s(16))
        local start, tip, peak = top - s(10), top - s(14), s(2)
        table.insert(svg, ('<path d="M%.1f %.1f C%.1f %.1f %.1f %.1f %.1f %.1f M%.1f %.1f L%.1f %.1f L%.1f %.1f" fill="none" stroke="#000" stroke-width="%.1f" stroke-linecap="round" stroke-linejoin="round"/>'):format(
            a, start, a + way * lift, peak, b - way * lift, peak, b, tip,
            b - way * s(9), tip - s(5), b, tip, b + way * s(3), tip - s(10), s(3)))
    end
    table.insert(svg, "</svg>")
    local path = DataStorage:getDataDir() .. "/move-sheet.svg"
    local file = assert(io.open(path, "w"))
    file:write(table.concat(svg))
    file:close()
    local image = ImageWidget:new{
        file = path, file_do_cache = false, width = width, height = height,
        original_in_nightmode = false, -- turns dark with the rest
    }
    image:getSize() -- reads the file
    os.remove(path)
    return image, a, b
end

-- move, words (see describe), answer("keep" or "back"), gone()
local Sheet = FocusManager:extend{ modal = true }

function Sheet:init()
    self.screen_w, self.screen_h = Screen:getWidth(), Screen:getHeight()
    -- Smaller where it doesn't fit, as on a phone held sideways.
    for _, scale in ipairs({ 1, 0.85, 0.7, 0.55, 0.45 }) do
        if self[1] then self[1]:free() end
        self:build(scale)
        if self.frame:getSize().h <= self.screen_h * 0.96 then break end
    end
    self.dimen = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    self.ges_events = { TapBeside = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    if Device:hasKeys() then self.key_events.Dismiss = { { Device.input.group.Back } } end
end

function Sheet:build(scale)
    local move, words = self.move, self.words
    local function s(n) return math.max(1, Screen:scaleBySize(n * scale)) end
    local function face(font, size) return Font:getFace(font, math.max(8, math.floor(size * scale + 0.5))) end
    local GRAY, BLACK = Blitbuffer.COLOR_GRAY_4, Blitbuffer.COLOR_BLACK
    local SERIF, SANS = "NotoSerif-Regular.ttf", "cfont"
    local outer, padding, border = s(10), s(20), Size.border.window
    local width = self.screen_w - 2 * (outer + padding + border)

    local function line(text, font, size, color, bold)
        return TextWidget:new{ text = text, face = face(font, size), fgcolor = color, bold = bold, max_width = width }
    end
    local function box(text, font, size, color, line_height)
        return TextBoxWidget:new{ text = text, face = face(font, size), fgcolor = color, width = width, line_height = line_height }
    end
    local function gap(n) return VerticalSpan:new{ width = s(n) } end

    local old_percent, new_percent = percents(move.from.percentage * 100, move.to.percentage * 100)
    local function label(title, percent, place, strong)
        local color = strong and BLACK or GRAY
        local where = "Page " .. place.page .. (place.chapter and " · " .. place.chapter or "")
        local group = VerticalGroup:new{
            align = "left",
            line(title, SANS, 15, color, strong),
            line(percent, SANS, strong and 25 or 21, BLACK, strong),
            TextWidget:new{ text = where, face = face(SANS, 15), fgcolor = color, max_width = math.floor(width / 2) - s(8) },
        }
        return group
    end
    local track, a, b = drawTrack(move.from, move.to, width, s)
    local first = label(move.ask_first and "Here" or thisDevice(), old_percent, move.from)
    local second = label(move.ask_first and "There" or "Now", new_percent, move.to, true)
    if b < a then first, second = second, first end
    local first_w, second_w = first:getSize().w, second:getSize().w
    local second_x = math.min(math.max(math.max(a, b) - s(4), first_w + s(16)), width - second_w)
    local first_x = math.max(0, math.min(math.min(a, b) - s(4), second_x - s(16) - first_w))
    first.overlap_offset, second.overlap_offset = { math.floor(first_x), 0 }, { math.floor(second_x), 0 }
    local labels = OverlapGroup:new{
        dimen = Geom:new{ w = width, h = math.max(first:getSize().h, second:getSize().h) },
        allow_mirroring = false,
        first, second,
    }

    local button_w = math.floor((width - s(10)) / 2)
    local function button(text, answer, dark)
        local made = Button:new{
            text = text, width = button_w, radius = s(24), padding_v = s(11), bordersize = s(1.5),
            text_font_size = math.max(8, math.floor(20 * scale + 0.5)),
            show_parent = self,
            callback = function() self.answer(answer) end,
        }
        if dark then
            made.frame.background, made.label_widget.fgcolor = BLACK, Blitbuffer.COLOR_WHITE
            if made.label_widget.update then
                made.label_widget.bgcolor = BLACK
                made.label_widget:update() -- a label on two lines is drawn already
            end
        end
        return made
    end
    self.back_button = button(move.ask_first and "Stay at " .. old_percent or "Go back", "back")
    self.keep_button = button(move.ask_first and "Go to " .. new_percent or "Keep", "keep", true)
    self.layout = { { self.back_button, self.keep_button } }

    local content = VerticalGroup:new{ align = "left" }
    local function add(...) for _, widget in ipairs({ ... }) do table.insert(content, widget) end end
    if move.title then add(line(move.title, SERIF, 17, GRAY), gap(2)) end
    add(box(words.headline, SERIF, 27, BLACK, 0.15))
    if words.note then add(gap(4), box(words.note, SANS, 18, GRAY, 0.15)) end
    add(gap(6), track, gap(4), labels)
    if words.also then add(gap(12), line(words.also, SANS, 15, GRAY)) end
    add(gap(18), HorizontalGroup:new{ self.back_button, HorizontalSpan:new{ width = s(10) }, self.keep_button })

    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE, bordersize = border, radius = s(22), padding = padding, content,
    }
    self[1] = BottomContainer:new{ dimen = Geom:new{ w = self.screen_w, h = self.screen_h - outer }, self.frame }
end

function Sheet:paintTo(...)
    if Screen:getWidth() ~= self.screen_w or Screen:getHeight() ~= self.screen_h then self:init() end -- turned
    return FocusManager.paintTo(self, ...)
end

function Sheet:onShow()
    UIManager:setDirty(self, function() return "ui", self.frame.dimen end)
    -- Reading went on until now: don't take a page turn for an answer.
    Device.input:inhibitInputUntil(true)
    return true
end

function Sheet:onCloseWidget()
    UIManager:setDirty(nil, function() return "ui", self.frame.dimen end)
    self.gone()
end

-- Like Voice: leaving the sheet is Keep. Not if a place of ours is waiting for the answer.
function Sheet:onDismiss()
    if not self.move.held then self.answer("keep") end
    return true
end

function Sheet:onTapBeside(_, ges)
    if ges.pos:notIntersectWith(self.frame.dimen) then self:onDismiss() end
    return true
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

-- Moving ------------------------------------------------------------------------------

local rawSync -- kosync's own syncToProgress, which only goes there
local moving -- the move that isn't answered yet: its sheet is open, or waits for the server

local function chapterAt(ui, page)
    local ok, title = pcall(function() return ui.toc:getTocTitleByPage(page) end)
    return ok and str(title) or nil
end

-- Where the open book is.
local function spot(kosync)
    local ui, progress, percentage = kosync.ui, kosync:getLastProgress(), kosync:getLastPercent()
    local page = ui:getCurrentPage()
    if ui.paging then -- with several pages in view that is the last one, and progress the first
        page, percentage = progress, progress / ui.document:getPageCount()
    end
    return {
        progress = progress,
        percentage = percentage,
        page = page,
        chapter = chapterAt(ui, page),
        location = ui.paging and ui.paging:getBookLocation(), -- the part of the page, too
    }
end

-- Where kosync's place is, without going there. nil if this book has no such place.
local function spotOf(kosync, theirs)
    local ui = kosync.ui
    local page = ui.paging and tonumber(theirs.progress)
        or not ui.paging and ui.document:getPageFromXPointer(theirs.progress)
    if type(page) ~= "number" then return nil end
    return { progress = theirs.progress, percentage = theirs.percentage, page = page, chapter = chapterAt(ui, page) }
end

local function goBack(move)
    local kosync, from = move.kosync, move.from
    if from.location then kosync.ui:handleEvent(Event:new("RestoreBookLocation", from.location)) end
    if not from.location or kosync:getLastProgress() ~= from.progress then rawSync(kosync, from.progress) end
    kosync.last_page_turn_timestamp = move.turned -- that wasn't reading
end

local function closeSheet(move)
    if move.cancel then move.cancel() end
    move.cancel = nil
    local sheet = move.sheet
    move.sheet = nil
    if sheet and UIManager:isWidgetShown(sheet) then UIManager:close(sheet) end
end

-- answer: "keep", "back", or nil if there was none
local function finish(move, answer, closing)
    if moving ~= move then return end
    moving, move.closing = nil, closing
    closeSheet(move)
    if move.ask_first then
        if answer == "keep" then
            rawSync(move.kosync, move.theirs.progress)
            move.to = spot(move.kosync)
        end
    elseif answer ~= "keep" and not closing then
        goBack(move)
    end
    move.kosync:moveEnds(move, answer)
end

local function showSheet(move, answer)
    if move.ask_first then move.from = spot(move.kosync) end -- pages may have been turned
    -- The way back was found without the sheet, or there is nothing to choose.
    local at = move.ask_first and move.to or spot(move.kosync)
    if at.page == move.from.page then return finish(move) end
    local words = describe(move, answer, os.time())
    local function done(choice) finish(move, choice) end
    -- Closed by something else, such as KOReader itself. Later: it may be closing the book.
    local function gone()
        UIManager:nextTick(function() finish(move) end)
    end
    local ok, sheet = pcall(Sheet.new, Sheet, { move = move, words = words, answer = done, gone = gone })
    if not ok then
        logger.warn("sync-sources:", sheet)
        sheet = ConfirmBox:new{
            text = words.headline,
            ok_text = move.ask_first and "Go there" or "Keep", ok_callback = function() done("keep") end,
            cancel_text = move.ask_first and "Stay" or "Go back", cancel_callback = function() done("back") end,
            dismissable = false, flush_events_on_show = true,
        }
    else
        sheet.text = table.concat({ words.headline, words.note or "", words.also or "" }, "\n") -- for the tests
    end
    move.sheet = sheet
    UIManager:show(sheet)
end

-- Goes to the place that kosync got, and lets the sheet follow. With kosync.move_ask_first the
-- sheet asks before, and the book stays where it is until then.
local function offer(kosync, digest, theirs, by_hand)
    local before = moving
    if before then -- a newer place while the last one isn't answered: back is still back
        moving = nil
        closeSheet(before)
        if before.kosync ~= kosync then before = nil end
    end
    local move = {
        kosync = kosync, digest = digest, by_hand = by_hand,
        theirs = { progress = theirs.progress, percentage = theirs.percentage, timestamp = theirs.timestamp },
        title = kosync.ui.doc_props and str(kosync.ui.doc_props.display_title),
        held = kosync.move_ask_first, ask_first = kosync.move_ask_first,
    }
    if move.ask_first then
        if before and not before.ask_first then -- it had moved: first back to where it was
            moving = before
            finish(before)
        end
        move.from, move.to = spot(kosync), spotOf(kosync, theirs)
        if not move.to then return end
        moving = move
    else
        if before and not before.ask_first then
            for _, key in ipairs({ "from", "held", "turned", "scrolled" }) do move[key] = before[key] end
        else
            move.from, move.turned = spot(kosync), kosync.move_turned or kosync.last_page_turn_timestamp
            kosync:moveBegins(move)
        end
        moving = move
        local ok, err = pcall(rawSync, kosync, theirs.progress)
        if not ok then logger.warn("sync-sources:", err) end
        move.to = spot(kosync)
        if move.to.page == move.from.page then
            -- The same page, only named otherwise; or a place that this book doesn't have.
            local near = math.max(0.005, 1.5 / kosync.ui.document:getPageCount())
            finish(move, math.abs(theirs.percentage - move.from.percentage) <= near and "keep" or nil)
            if by_hand then
                UIManager:show(InfoMessage:new{ text = _("The progress has already been synchronized."), timeout = 3 })
            end
            return
        end
    end
    local function show(answer)
        if moving ~= move then return end
        if Device.screen_saver_mode then -- asleep again: after the wake
            UIManager:scheduleIn(2, show, answer)
            move.cancel = function() UIManager:unschedule(show) end
            return
        end
        move.cancel = nil
        local ok, err = pcall(showSheet, move, answer)
        if not ok then
            logger.warn("sync-sources:", err)
            finish(move)
        end
    end
    move.cancel = ask(kosync, digest, show)
end

-- Runs kosync's own handling of the server's answer, and takes over where it wants to ask, or
-- to move after a pull by hand.
local function handle(kosync, interactive, digest, callback, ok, body)
    local caught = false
    local show, syncToProgress = UIManager.show, rawget(kosync, "syncToProgress")
    if interactive then kosync.syncToProgress = function() caught = true end end
    UIManager.show = function(self, widget, ...)
        if interactive and caught then return end -- "Progress has been synchronized."
        if not interactive and type(widget) == "table" and widget.ok_callback then
            caught = true
            return
        end
        return show(self, widget, ...)
    end
    local done, err = pcall(callback, ok, body)
    UIManager.show, kosync.syncToProgress = show, syncToProgress
    if caught then offer(kosync, digest, body, interactive) end
    if not done then error(err, 0) end
end

userpatch.registerPatchPluginFunc("kosync", function(KOSync)
    if KOSync.sync_sources_patched then return end
    KOSync.sync_sources_patched = true

    rawSync = KOSync.syncToProgress
    KOSync.moveBegins = function() end
    KOSync.moveEnds = function() end
    KOSync.currentMove = function(self) return moving and moving.kosync == self and moving or nil end
    KOSync.endMove = function(self, answer)
        local move = self:currentMove()
        if move then finish(move, answer) end
    end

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
        local move = self:currentMove()
        if move then finish(move, nil, true) end
        return onCloseWidget(self, ...)
    end
end)
