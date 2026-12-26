-- Test only: a user patch that test_offline_sync.py puts before the real ones. It gives
-- KOReader a made-up Wi-Fi radio, and runs the pieces of Lua that the test sends it
-- (<koreader>/ask-<n>.lua), answering in answer-<n>.json.
local DataStorage = require("datastorage")
local Device = require("device")
local JSON = require("json")
local UIManager = require("ui/uimanager")

local home = DataStorage:getDataDir()
local function exists(name)
    local file = io.open(home .. "/" .. name)
    if file then file:close() end
    return file ~= nil
end
local function yes() return true end
local function no() return false end
local kindle = exists("kindle")

Device.hasWifiToggle = yes
Device.hasSeamlessWifiToggle = kindle and yes or no
Device.hasWifiRestore = kindle and yes or no
Device.isKindle = kindle and yes or no

-- The files "network" (there is Wi-Fi around) and "radio" are the test's to change too.
T = { log = {}, home = home }
function T.radio(on)
    if on then io.open(home .. "/radio", "w"):close() else os.remove(home .. "/radio") end
end
package.loaded["liblipclua"] = { init = function()
    return { get_int_property = function() return exists("radio") and 1 or 0 end, close = function() end }
end }
function Device:initNetworkManager(NetworkMgr)
    function NetworkMgr:turnOnWifi(callback)
        table.insert(T.log, kindle and "radio on" or "wifi settings")
        if kindle then T.radio(true) end
        if callback then callback() end
    end
    function NetworkMgr:turnOffWifi(callback)
        table.insert(T.log, "radio off")
        T.radio(false)
        if callback then callback() end
    end
    function NetworkMgr:restoreWifiAsync() table.insert(T.log, "radio restored") T.radio(true) end
    function NetworkMgr:isWifiOn() return exists("radio") end
    function NetworkMgr:isConnected() return exists("radio") and exists("network") end
    function NetworkMgr:getNetworkInterfaceName() return "lo" end
    function NetworkMgr:getCurrentNetwork() end
    NetworkMgr.canResolveHostnames = NetworkMgr.isConnected
end
-- KOReader has set up its network before the patches run: once more, with this one.
require("ui/network/manager"):init()

-- The test's own certificate authority, in place of the ones that KOReader brings.
if exists("ca.pem") then
    local ssl = require("ssl")
    local wrap = ssl.wrap
    ssl.wrap = function(sock, params)
        if params.cafile == "data/ca-bundle.crt" then params.cafile = home .. "/ca.pem" end
        return wrap(sock, params)
    end
end

function T.reader() return require("apps/reader/readerui").instance end
function T.go(percent)
    local ui = T.reader()
    local page = math.floor(ui.document:getPageCount() * percent / 100 + 0.5)
    ui.rolling:onGotoXPointer(ui.document:getPageXPointer(page))
end
function T.at()
    local ui = T.reader()
    return ui and ui.kosync and math.floor(ui.kosync:getLastPercent() * 100 + 0.5)
end
function T.event(name) UIManager:broadcastEvent(require("ui/event"):new(name)) end
function T.settle() local k = T.reader() and T.reader().kosync if k then k.pull_timestamp = 0 end end
-- The texts of the windows that are open, topmost first.
function T.windows()
    local texts = {}
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget.text and widget.modal then table.insert(texts, (widget.text:gsub("\239\191[\176-\191]", ""))) end
    end
    return texts
end
-- The sheet about the place, if it is open; T.press(true) is Keep, or Go to.
function T.sheet()
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget.move and widget.keep_button then return widget end
    end
end
-- What it says, where to, and "?" if the book hasn't moved yet.
function T.question()
    local sheet = T.sheet()
    if not sheet then return nil end
    return ("%s\n%.0f%%%s"):format(sheet.text, sheet.move.to.percentage * 100, sheet.move.ask_first and "?" or "")
end
function T.press(ok)
    local sheet = T.sheet()
    if sheet then (ok and sheet.keep_button or sheet.back_button).callback() end
    return sheet ~= nil
end
-- A tap in the corner of the screen, beside whatever is open.
function T.tap()
    local Geom = require("ui/geometry")
    UIManager:sendEvent(require("ui/event"):new("Gesture", { ges = "tap", pos = Geom:new{ x = 590, y = 400, w = 0, h = 0 }, time = 0 }))
end
function T.clear()
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget.text and widget.modal then UIManager:close(widget) end
    end
end

local count = 1
local late, last = 0, require("ui/time").now()
local function serve()
    local time = require("ui/time")
    late = math.max(late, time.to_s(time.now() - last) - 0.05) -- how long the screen was blocked
    T.late = late
    local ask = home .. "/ask-" .. count .. ".lua"
    if exists("ask-" .. count .. ".lua") then
        local ok, result = pcall(function() return assert(loadfile(ask))() end)
        local file = io.open(home .. "/answer.tmp", "w")
        file:write(JSON.encode({ ok = ok, result = result == nil and "nil" or type(result) == "function" and "function" or result }))
        file:close()
        os.rename(home .. "/answer.tmp", home .. "/answer-" .. count .. ".json")
        count = count + 1
        if T.forget_late then late, T.forget_late = 0, nil end
    end
    last = time.now()
    UIManager:scheduleIn(0.05, serve)
end
UIManager:scheduleIn(1, serve)
