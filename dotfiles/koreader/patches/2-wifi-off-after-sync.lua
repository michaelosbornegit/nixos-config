-- Kindle only: turns Wi-Fi off about 90 s after KOReader's automatic progress sync, when
-- KOReader was the one that turned it on. Installed by `koreader-settings install`; edit
-- it in the repo (dotfiles/koreader), not here.
--
-- kosync turns Wi-Fi on to pull (book opened, wake) and to push (sleep), but never off:
-- wifi_disable_action only covers callers of NetworkMgr:afterWifiAction. This patch
--   * remembers whether KOReader switched the radio on without being asked. Wi-Fi that was
--     already on, or that you turn on in the menu, is never touched
--   * waits GRACE seconds after the last sync or other network use in KOReader. A wake
--     starts the wait again, so other programs on the Kindle have time to use the network
--   * then waits for as long as anything is still using the network
--   * leaves Wi-Fi alone while the Kindle sleeps or is going to sleep: the push on sleep
--     has the time until powerd suspends (about 115 s), and the wait starts at the wake
--   * syncs a closed book too: kosync only queues its progress when Wi-Fi is off, so turn it
--     on and send the queue. On exit there is no time for that and it stays queued
--   * on exit switches it off at once, unless in use: nothing would do it later

local Device = require("device")
if not Device:isKindle() then return end

local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local time = require("ui/time")
local userpatch = require("userpatch")

local GRACE = 90          -- seconds without network use before Wi-Fi goes off
local STEP = 10           -- seconds between looks at the traffic once it's nearly time
local QUIET_BYTES = 32768 -- traffic within one STEP that still counts as background noise
local TRANSFER_TOOLS = { curl = true, wget = true, rsync = true, scp = true, ["sftp-server"] = true }

local ours = false     -- KOReader turned the radio on by itself
local synced = false   -- an automatic sync finished since
local asleep = false
local last_use         -- time of the last network use in KOReader
local last_bytes       -- traffic counter at the previous look

local function now()
    return UIManager:getElapsedTimeSinceBoot()
end

-- wlan0 can exist with the radio off, so ask the system's Wi-Fi service. Can't tell: on,
-- so that it doesn't become ours.
local function radioOn()
    local ok, on = pcall(function()
        local handle = require("liblipclua").init("com.github.koreader.wifioff")
        local got, enabled = pcall(handle.get_int_property, handle, "com.lab126.wifid", "enable")
        local got_wireless, wireless = pcall(handle.get_int_property, handle, "com.lab126.cmd", "wirelessEnable")
        handle:close()
        return not (got and enabled == 0 or got_wireless and wireless == 0)
    end)
    return not ok or on
end

local function readFile(path, what)
    local file = io.open(path, "r")
    if not file then return nil end
    local content = file:read(what or "*a")
    file:close()
    return content
end

local function trafficBytes()
    local dir = "/sys/class/net/" .. (NetworkMgr:getNetworkInterfaceName() or "wlan0") .. "/statistics/"
    return (readFile(dir .. "rx_bytes", "*number") or 0) + (readFile(dir .. "tx_bytes", "*number") or 0)
end

-- Inodes of established TCP connections, and whether one of them is an SSH login.
local function connections()
    local inodes, ssh = {}, false
    local ssh_ports = { [22] = true, [tonumber(G_reader_settings:readSetting("SSH_port")) or 2222] = true }
    for _, path in ipairs({ "/proc/net/tcp", "/proc/net/tcp6" }) do
        for line in (readFile(path) or ""):gmatch("[^\n]+") do
            local port, remote, state, inode =
                line:match("^%s*%d+: %x+:(%x+) (%x+):%x+ (%x%x) %S+ %S+ %S+%s+%d+%s+%d+%s+(%d+)")
            -- Not loopback: 127.x.x.x, also mapped into IPv6, or ::1.
            if state == "01" and not remote:match("7F$") and remote ~= "00000000000000000000000001000000" then
                inodes[inode] = true
                ssh = ssh or ssh_ports[tonumber(port, 16)] or false
            end
        end
    end
    return inodes, ssh
end

local function holdsConnection(pid, inodes)
    local dir = "/proc/" .. pid .. "/fd"
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return false end
    for fd in iter, state do
        local target = fd:match("^%d+$") and lfs.symlinkattributes(dir .. "/" .. fd, "target")
        local inode = target and target:match("^socket:%[(%d+)%]$")
        if inode and inodes[inode] then return true end
    end
    return false
end

-- A connection held by KOReader or a subprocess of it, an SSH login, or a transfer tool
-- run by anything on the Kindle.
local function findUse()
    if NetworkMgr.pending_connection or NetworkMgr.pending_connectivity_check then return "connecting" end
    local inodes, ssh = connections()
    if ssh then return "ssh" end
    local self_pid = (readFile("/proc/self/stat") or ""):match("^%d+")
    if holdsConnection("self", inodes) then return "connection" end
    for pid in lfs.dir("/proc") do
        if pid:match("^%d+$") then
            local comm, ppid = (readFile("/proc/" .. pid .. "/stat") or ""):match("^%d+ %((.*)%) %S (%d+)")
            if comm and TRANSFER_TOOLS[comm] then return comm end
            if ppid and ppid == self_pid and holdsConnection(pid, inodes) then return "subprocess" end
        end
    end
    return nil
end

-- An error in a scheduled task would take KOReader down; not knowing counts as in use.
local function inUse()
    local ok, use = pcall(findUse)
    if not ok then logger.warn("wifi-off:", use) end
    return not ok and "unknown" or use
end

local check

local function stop()
    UIManager:unschedule(check)
    last_bytes = nil
end

local function start()
    stop()
    if ours and synced and not asleep then
        UIManager:scheduleIn(GRACE - STEP, check)
    end
end

check = function()
    if not ours or asleep then return stop() end
    local idle = time.to_s(now() - last_use)
    if idle < GRACE - STEP - 1 then
        last_bytes = nil
        UIManager:scheduleIn(GRACE - STEP - idle, check)
        return
    end
    -- The last STEP seconds: compare the traffic between two looks.
    local bytes = trafficBytes()
    local moved = last_bytes and bytes - last_bytes
    last_bytes = bytes
    local busy = not moved and "first look" or moved > QUIET_BYTES and "traffic" or inUse()
    if busy then
        logger.dbg("wifi-off: waiting:", busy)
        UIManager:scheduleIn(STEP, check)
        return
    end
    logger.info("wifi-off: turning Wi-Fi off after the sync")
    stop()
    NetworkMgr:disableWifi()
end

local function used()
    last_use = now()
end

local function syncFinished()
    synced = ours
    used()
    start()
end

-- Who turned the radio on
local requestToTurnOnWifi = NetworkMgr.requestToTurnOnWifi
NetworkMgr.requestToTurnOnWifi = function(self, wifi_cb, interactive)
    local was_on = radioOn()
    if interactive then
        ours = false
    elseif not was_on then
        ours, synced = true, false
    end
    used()
    return requestToTurnOnWifi(self, wifi_cb, interactive)
end

local restoreWifiAsync = NetworkMgr.restoreWifiAsync
NetworkMgr.restoreWifiAsync = function(self, ...)
    if not radioOn() then ours, synced = true, false end
    used()
    return restoreWifiAsync(self, ...)
end

local turnOffWifi = NetworkMgr.turnOffWifi
NetworkMgr.turnOffWifi = function(self, ...)
    ours, synced = false, false
    stop()
    return turnOffWifi(self, ...)
end

-- Anything in KOReader that asks for the network (lookups, catalogs, downloads)
for _, name in ipairs({ "runWhenOnline", "runWhenConnected", "willRerunWhenOnline", "willRerunWhenConnected", "goOnlineToRun" }) do
    local original = NetworkMgr[name]
    NetworkMgr[name] = function(self, ...)
        used()
        return original(self, ...)
    end
end

-- Sends what closing a book queued. kosync drops a queued item once it has tried to send
-- it, so make sure the network really works first; if it never does, the queue stays.
local function sendQueue(kosync, tries)
    if NetworkMgr:isOnline() then
        kosync:drainQueue()
        syncFinished()
    elseif tries > 1 then
        UIManager:scheduleIn(1, sendQueue, kosync, tries - 1)
    else
        syncFinished()
    end
end

-- Syncs run to the end inside these calls. The timestamp moves only when one really ran,
-- not when it was skipped (too soon after the last) or put off until Wi-Fi is up.
userpatch.registerPatchPluginFunc("kosync", function(KOSync)
    if KOSync.wifi_off_patched then return end
    KOSync.wifi_off_patched = true
    for name, stamp in pairs({ updateProgress = "push_timestamp", getProgress = "pull_timestamp" }) do
        local original = KOSync[name]
        KOSync[name] = function(self, ensure_networking, interactive, ...)
            local before = self[stamp]
            local result = original(self, ensure_networking, interactive, ...)
            if not interactive and self[stamp] ~= before then syncFinished() end
            return result
        end
    end
    -- After a moment, so that the book closes first. If another one was opened by then, its
    -- own sync is already connecting: that sends the queue and this request is dropped.
    local onCloseDocument = KOSync._onCloseDocument
    KOSync._onCloseDocument = function(self, ...)
        local result = onCloseDocument(self, ...)
        if self.settings.username and self.settings.userkey then
            UIManager:scheduleIn(1, function()
                if require("KOSyncQueue"):count() == 0 then return end
                NetworkMgr:beforeWifiAction(function() sendQueue(self, 10) end)
            end)
        end
        return result
    end
end)

local beforeSuspend = Device._beforeSuspend
Device._beforeSuspend = function(self, ...)
    asleep = true
    stop()
    return beforeSuspend(self, ...)
end

local afterResume = Device._afterResume
Device._afterResume = function(self, ...)
    asleep = false
    used()
    start()
    return afterResume(self, ...)
end

local exit = Device.exit
Device.exit = function(self, ...)
    if ours and synced and not inUse() then
        logger.info("wifi-off: turning Wi-Fi off on exit")
        pcall(NetworkMgr.turnOffWifi, NetworkMgr)
    end
    return exit(self, ...)
end
