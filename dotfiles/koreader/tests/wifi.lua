-- Runs patches/2-wifi-off-after-sync.lua with a made-up Kindle, clock and /proc. Started by
-- test_wifi.py from KOReader's folder: luajit wifi.lua <patch> <folder for the fake /proc>
local patch, root = arg[1], arg[2]
require("setupkoenv")
local time = require("ui/time")
local lfs = require("libs/libkoreader-lfs")

local function redirect(path)
    return (path:gsub("^/proc", root .. "/proc"):gsub("^/sys", root .. "/sys"))
end
local open, dir, link = io.open, lfs.dir, lfs.symlinkattributes
io.open = function(path, ...) return open(redirect(path), ...) end
lfs.dir = function(path) return dir(redirect(path)) end
lfs.symlinkattributes = function(path, ...) return link(redirect(path), ...) end
local function put(path, text)
    local file = assert(io.open(path, "w"))
    file:write(text)
    file:close()
end

local clock, queue = 0, {}
local UIManager = {}
function UIManager:getElapsedTimeSinceBoot() return time.s(clock) end
function UIManager:scheduleIn(s, f, ...)
    local args = { ... }
    table.insert(queue, { at = clock + s, f = f, run = function() f(unpack(args)) end })
end
function UIManager:unschedule(f)
    for i = #queue, 1, -1 do if queue[i].f == f then table.remove(queue, i) end end
end
local function run(seconds)
    local stop = clock + seconds
    while true do
        table.sort(queue, function(a, b) return a.at < b.at end)
        if not queue[1] or queue[1].at > stop then break end
        local task = table.remove(queue, 1)
        clock = task.at
        task.run()
    end
    clock = stop
end

local radio, bytes, pushes, online, queued, sent
local KOSync
local function traffic(n)
    bytes = bytes + n
    put("/sys/class/net/wlan0/statistics/rx_bytes", bytes .. "\n")
end
local function reset()
    clock, queue, radio, bytes, pushes = clock + 1000, {}, 0, 0, 0
    online, queued, sent = true, 0, 0
    traffic(0)
    put("/sys/class/net/wlan0/statistics/tx_bytes", "0\n")
    put("/proc/net/tcp", "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n")
    put("/proc/net/tcp6", "")
    put("/proc/self/stat", "10 (luajit) S 1 10 10\n")
    put("/proc/77/stat", "77 (sleep) S 1 77 77\n")

    local Device = {
        isKindle = function() return true end,
        _beforeSuspend = function() end,
        _afterResume = function() end,
        exit = function() end,
    }
    local NetworkMgr = {
        getNetworkInterfaceName = function() return "wlan0" end,
        requestToTurnOnWifi = function() radio = 1 return true end,
        restoreWifiAsync = function() radio = 1 end,
        turnOffWifi = function() radio = 0 end,
        runWhenOnline = function() end, runWhenConnected = function() end, goOnlineToRun = function() end,
        willRerunWhenOnline = function() end, willRerunWhenConnected = function() end,
    }
    function NetworkMgr:disableWifi()
        KOSync:updateProgress(false, false) -- kosync's onNetworkDisconnecting
        self:turnOffWifi()
    end
    function NetworkMgr:isOnline() return radio == 1 and online end
    function NetworkMgr:beforeWifiAction(cb)
        if radio == 0 then self:requestToTurnOnWifi() end
        UIManager:scheduleIn(5, cb)
    end
    KOSync = { push_timestamp = 0, pull_timestamp = 0, settings = { username = "u", userkey = "k" } }
    function KOSync:_onCloseDocument() if radio == 0 then queued = 1 end end
    function KOSync:drainQueue() sent, queued = sent + queued, 0 end
    package.loaded["KOSyncQueue"] = { count = function() return queued end }
    function KOSync:updateProgress() self.push_timestamp = clock pushes = pushes + 1 end
    function KOSync:getProgress(_, _, skip) if not skip then self.pull_timestamp = clock end end
    package.loaded["device"] = Device
    package.loaded["ui/uimanager"] = UIManager
    package.loaded["ui/network/manager"] = NetworkMgr
    package.loaded["userpatch"] = { registerPatchPluginFunc = function(_, f) f(KOSync) f(KOSync) end }
    package.loaded["liblipclua"] = { init = function()
        return { get_int_property = function() return radio end, close = function() end }
    end }
    G_reader_settings = { readSetting = function() return nil end }
    dofile(patch)
    return Device, NetworkMgr
end

local function test(name, f)
    f(reset())
    print("ok " .. name)
end
local function on(message) assert(radio == 1, "Wi-Fi is off: " .. message) end
local function off(message) assert(radio == 0, "Wi-Fi is on: " .. message) end
local function pull() KOSync:getProgress(true, false) end

test("off 90 s after the sync, with a last push", function(_, nm)
    nm:requestToTurnOnWifi(); run(5); pull()
    run(88) on("before 90 s")
    run(14) off("after 90 s")
    assert(pushes == 1)
    run(500)
    assert(#queue == 0, "a timer is left")
end)

test("Wi-Fi that was already on stays on", function(_, nm)
    radio = 1; nm:requestToTurnOnWifi(); pull(); run(600) on("was on")
end)

test("Wi-Fi turned on in the menu stays on", function(_, nm)
    nm:requestToTurnOnWifi(nil, true); pull(); run(600) on("interactive")
end)

test("no sync, no switching off", function(_, nm)
    nm:requestToTurnOnWifi(); run(600) on("nothing synced")
end)

test("a sync that was skipped doesn't count", function(_, nm)
    nm:requestToTurnOnWifi(); KOSync:getProgress(true, false, true); run(600) on("skipped")
end)

test("other use in KOReader starts the wait again", function(_, nm)
    nm:requestToTurnOnWifi(); pull(); run(60); nm:runWhenOnline(); run(80) on("used 80 s ago"); run(20) off("idle")
end)

test("waits for traffic", function(_, nm)
    nm:requestToTurnOnWifi(); pull()
    for _ = 1, 30 do run(10) traffic(100000) end
    on("downloading"); run(20) off("done")
end)

test("waits for transfer tools, subprocesses and SSH", function(_, nm)
    nm:requestToTurnOnWifi(); pull()
    put("/proc/77/stat", "77 (curl) S 1 77 77\n"); run(300) on("curl")
    put("/proc/77/stat", "77 (luajit) S 10 77 77\n")
    put("/proc/net/tcp", "   0: 0A00A8C0:C350 08080808:01BB 01 00000000:00000000 00:00000000 00000000     0        0 4242 1 0\n")
    run(300) on("subprocess")
    put("/proc/77/stat", "77 (sleep) S 1 77 77\n")
    put("/proc/net/tcp", "   0: 0A00A8C0:08AE 0B00A8C0:C351 01 00000000:00000000 00:00000000 00000000     0        0 1 1 0\n")
    run(300) on("ssh")
    put("/proc/net/tcp", "   0: 0100007F:C350 0100007F:01BB 01 00000000:00000000 00:00000000 00000000     0        0 4243 1 0\n")
    run(30) off("idle")
end)

test("sleep: left alone; wake: a full 90 s again", function(device, nm)
    device:_beforeSuspend(); nm:requestToTurnOnWifi(); KOSync:updateProgress(true, false, true)
    run(3600) on("asleep")
    device:_afterResume(); run(85) on("just woke"); run(20) off("awake and idle")
end)

test("exit: off when ours and idle, else left alone", function(device, nm)
    nm:requestToTurnOnWifi(); pull(); device:exit() off("ours")
    radio = 1; device:exit() on("not ours")
end)

test("closing a book with Wi-Fi off sends its progress, then off again", function()
    KOSync:_onCloseDocument(); run(10) on("sending") assert(sent == 1)
    run(100) off("sent")
end)

test("closing a book: nothing is dropped while the network doesn't work", function()
    online = false; KOSync:_onCloseDocument(); run(60) assert(sent == 0 and queued == 1)
    run(100) off("gave up")
end)

test("closing a book with Wi-Fi on needs nothing more", function(_, nm)
    nm:requestToTurnOnWifi(); KOSync:_onCloseDocument(); run(10) assert(sent == 0)
end)
