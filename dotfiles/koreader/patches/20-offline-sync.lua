-- Offline mode, and progress sync that never loses or misjudges a place that was reached
-- offline. Installed by `koreader-settings install`; edit it in the repo
-- (dotfiles/koreader), not here. "20-" loads it after the 2- patches, so that its version
-- of kosync's functions is the outermost one.
--
-- Offline mode ("offline_mode" in KOReader's settings): KOReader turns on no Wi-Fi and opens
-- no Wi-Fi settings by itself. Places are kept in kosync's queue. A connection you make
-- yourself still syncs.
--
-- Sync, instead of kosync's own pushing and pulling:
--   * every place goes into kosync's queue first (settings/kosync_queue.lua) and leaves it
--     only when the sync server has answered 200 with JSON. A sign-in page isn't that
--   * only a place that was reached here since the last sync is sent, never one that is
--     merely open
--   * one subprocess at a time talks to the server, so reading goes on meanwhile. For each
--     book it first asks for the server's place. If another device has put a new one there,
--     ours is sent only when it is both further and later. Otherwise both moved: ours is
--     held in the queue until you answer the popup here. OK drops it, Cancel sends it
--   * the popup, or moving at once after a pull by hand, is still kosync's own. It is
--     given the server's place only if ours is held or there was nothing to send
--   * an item the server refuses (a 400, say) stays, but doesn't hold up the others. Like
--     all items it expires after four weeks. No answer, a sign-in page or a refused login
--     ends the attempt, and everything stays
-- On Android, automatic syncs never open the Wi-Fi settings: no network means queue.

local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local NetworkListener = require("ui/network/networklistener")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local json = require("json")
local logger = require("logger")
local time = require("ui/time")
local userpatch = require("userpatch")
local C = ffi.C

local STEP = 0.2            -- seconds between looks at the subprocess
local SILENCE = 20          -- seconds without a word from it before it is given up
local EXIT_WAIT = 4         -- seconds that leaving KOReader or turning Wi-Fi off waits at most
local DEBOUNCE = time.s(25) -- between automatic pulls, as in kosync
local SAME = 0.00015        -- kosync rounds places to 0.0001
local RETRY = 3             -- seconds between tries just after connecting: DNS can come later
local RETRY_FOR = time.s(12)
local MAX_BOOKS = 500       -- remembered in PLACES
local PLACES = DataStorage:getSettingsDir() .. "/kosync_places.lua"

local current -- the kosync of the open book

local function isOffline() return G_reader_settings:isTrue("offline_mode") end
local function connected() return NetworkMgr:isWifiOn() and NetworkMgr:isConnected() end
-- Without asking. On Android KOReader could only open the system's Wi-Fi settings.
local function mayConnect() return Device:hasSeamlessWifiToggle() and not isOffline() end

local function say(text, seconds)
    if Device.screen_saver_mode then return end
    local message = InfoMessage:new{ text = text, timeout = seconds or 4 }
    UIManager:show(message)
    return message
end

-- Files -------------------------------------------------------------------------------

-- Next to the file, then renamed over it: a crash leaves the old one as it was.
local function writeTable(path, data)
    local tmp = path .. ".new"
    local file = io.open(tmp, "wb")
    if not file then return false end
    local ok = file:write("return ", require("dump")(data, nil, true), "\n")
    ok = ok and ffiUtil.fsyncOpenedFile(file)
    ok = file:close() and ok
    if not ok or not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    ffiUtil.fsyncDirectory(path)
    return true
end

-- What is known of each book, by kosync's digest:
--   here  the last place here that needs no sending: { progress, percentage }
--   seen  the last place of another device that was turned down here, likewise
--   at    when that last changed
local places
local function place(digest)
    if not places then
        local chunk = loadfile(PLACES)
        local ok, data = pcall(chunk and setfenv(chunk, {}) or error)
        places = ok and type(data) == "table" and data or {}
    end
    places[digest] = places[digest] or {}
    return places[digest]
end

local function savePlace(digest)
    place(digest).at = os.time()
    local count, oldest = 0, nil
    for key, book in pairs(places) do
        count = count + 1
        if not oldest or (book.at or 0) < (places[oldest].at or 0) then oldest = key end
    end
    if count > MAX_BOOKS then places[oldest] = nil end
    if not writeTable(PLACES, places) then logger.warn("offline-sync: can't write", PLACES) end
end

-- kosync's own queue: one place per book and day. Its save() would lose it in a crash.
local function queue()
    local ok, Queue = pcall(require, "KOSyncQueue") -- found once the plugins are loaded
    if not ok then return nil end
    if not Queue.saves_safely then
        Queue.saves_safely = true
        local path = Queue:_storage().path
        Queue.save = function(_, items)
            if not writeTable(path, items) then logger.warn("offline-sync: can't write the queue") end
        end
    end
    return Queue
end

-- Whether there is something to send. `fresh`: something worth connecting for, not only
-- places that are held for an answer or were refused.
local function waiting(fresh)
    local Queue = queue()
    for _, item in ipairs(Queue and Queue:load() or {}) do
        if not (fresh and item.tried) then return true end
    end
    return false
end

local function sameItem(a, b)
    return a.document == b.document and a.queued_at == b.queued_at and a.progress == b.progress
end

local function unqueue(matches)
    local Queue, left = queue(), {}
    local items = Queue:load()
    for _, item in ipairs(items) do
        if not matches(item) then table.insert(left, item) end
    end
    if #left < #items then Queue:save(left) end
end

-- tried: "held" (until the question is answered), "refused" by the server, or nil
local function markTried(matches, tried)
    local Queue, changed = queue(), false
    local items = Queue:load()
    for _, item in ipairs(items) do
        if matches(item) and item.tried ~= tried then
            item.tried, changed = tried, true
            -- Held: not later than another device's, whenever it is sent. Answered: as usual.
            if tried ~= "refused" then item.reached_at = tried and 0 or nil end
        end
    end
    if changed then Queue:save(items) end
end

-- This device's place -----------------------------------------------------------------

local function loggedIn(settings) return settings and settings.username and settings.userkey end

local function here(kosync)
    return { progress = kosync:getLastProgress(), percentage = kosync:getLastPercent() }
end

local function setHere(digest, progress, percentage)
    place(digest).here = { progress = progress, percentage = percentage }
    savePlace(digest)
end

-- KOReader saves where you are in the book only now and then. Android can end it at any
-- moment, and then the book would open at an older place than the one noted here, which
-- would count as reached since. So always before noting a place.
local function saveBook(kosync)
    local ok, err = pcall(kosync.ui.saveSettings, kosync.ui)
    if not ok then logger.warn("offline-sync: can't save the book:", err) end
end

local function samePlace(a, b) return tostring(a.progress) == tostring(b.progress) end

-- Queues the place in the open book, if it was reached since the last sync or `always`.
-- Returns the item, also when it was there already.
local function keepPlace(kosync, always)
    local digest, now = kosync:getDocumentDigest(), here(kosync)
    if not digest or not now.progress or not now.percentage then return end
    if not always and kosync.offline_sync_opened == tostring(now.progress) then return end
    kosync.offline_sync_opened = nil -- it was left, so coming back to it counts
    local Queue = queue()
    local last
    for _, item in ipairs(Queue:load()) do
        if item.document == digest then last = item end
    end
    if last and samePlace(last, now) then return last end
    -- With a place in the queue, coming back to the last synced one is news too.
    local known = place(digest).here
    if not always and not last and known and samePlace(known, now) then return end
    local item = {
        document = digest,
        metadata = kosync:getMetadata(),
        progress = now.progress,
        percentage = now.percentage,
        device = kosync.settings.kosync_hostname or Device.model,
        device_id = kosync.device_id,
        -- 0: never counts as later than another device's place. When it was reached is
        -- unknown, or it follows one that is held: reading on isn't an answer.
        reached_at = (kosync.offline_sync_recovered == tostring(now.progress)
            or last and (last.tried == "held" or last.reached_at)) and 0 or nil,
    }
    saveBook(kosync)
    Queue:push(item)
    return item
end

-- Talking to the server, in the subprocess --------------------------------------------

-- "ok", "refused" (this request, others may do better) or "dead" (nothing will work now)
local function verdict(answer)
    local status = answer and answer.status
    if status == 200 and type(answer.body) == "table" then return "ok" end
    if type(status) ~= "number" or status < 400 or status >= 520 then return "dead" end
    for _, code in ipairs({ 401, 403, 407, 408, 429, 502, 503, 504 }) do
        if status == code then return "dead" end
    end
    return "refused"
end

local function talk(job, emit)
    local client = require("KOSyncClient"):new{
        custom_url = job.settings.custom_server,
        service_spec = job.path .. "/api.json",
    }
    -- kosync's client keeps the status of a failure to itself, so note it underneath.
    local answer
    for _, name in ipairs({ "get_progress", "update_progress" }) do
        local call = client.client[name]
        client.client[name] = function(...)
            local ok, result = pcall(call, ...)
            answer = ok and result or type(result) == "table" and result.response or nil
            if not ok then error(result, 0) end
            return result
        end
    end
    local function request(name, ...)
        answer = nil
        local ok, err = pcall(client[name], client, job.settings.username, job.settings.userkey, ...)
        if not ok then print("offline-sync:", err) end
        return verdict(answer), answer
    end

    for _, book in ipairs(job.books) do
        local result, got = request("get_progress", book.digest, function() end)
        if result == "refused" and got.status == 404 then
            result, got = "ok", { body = {} }
        end
        if result == "dead" then return emit({ dead = true, status = got and got.status }) end
        local theirs = {}
        for key, kind in pairs({ percentage = "number", timestamp = "number", device = "string", device_id = "string" }) do
            if result == "ok" and type(got.body[key]) == kind then theirs[key] = got.body[key] end
        end
        if theirs.percentage then
            theirs.progress = type(got.body.progress) ~= "table" and tostring(got.body.progress) or nil
        end
        local function known(ours)
            return ours and (math.abs(ours.percentage - theirs.percentage) < SAME
                or tostring(ours.progress) == theirs.progress)
        end
        -- Another device has moved since the last sync here. Our latest place counts for all
        -- of the book's: older ones never decide.
        local latest = book.items[#book.items]
        local held = latest and not book.force and theirs.percentage and theirs.device_id ~= job.device_id
            and not known(book.seen) and not known(latest.item)
            -- (Found after a crash, behind the place that was taken over here: also ask.)
            and (not known(book.here) or latest.item.reached_at and theirs.percentage > latest.item.percentage)
            and (theirs.percentage >= latest.item.percentage
                or theirs.timestamp and theirs.timestamp > (latest.item.reached_at or latest.item.queued_at or 0))
        local own = result == "refused" and "kept" or nil
        for _, entry in ipairs(result == "ok" and book.items or {}) do
            local item = entry.item
            if held then
                own = "held"
            else
                local put, reply = request("update_progress", item.document, item.metadata, item.progress,
                    item.percentage, item.device, item.device_id, function() end)
                if put == "dead" then return emit({ dead = true, status = reply and reply.status }) end
                own = put == "ok" and "sent" or "kept"
                if own == "kept" then print("offline-sync: the server refuses a place:", reply.status) end
            end
            emit({ item = entry.index, own = own })
        end
        if book.wanted then
            emit({ theirs = theirs, own = own })
        end
    end
end

-- Running it --------------------------------------------------------------------------

local running, jobs = nil, {}
local connected_at -- when KOReader last heard of a new connection
local pump, sync

-- kosync, its settings and folder, also when no book is open.
local function plugin()
    if current then return current end
    for _, class in ipairs(require("pluginloader").enabled_plugins or {}) do
        if class.name == "kosync" then
            if not class.settings then class:loadSettings() end
            return class
        end
    end
end

-- job.pull: the kosync that wants the server's place; job.push: the one whose place,
-- job.item, is sent by hand; job.by_hand.
local function prepare(job)
    local kosync = plugin()
    local Queue = queue()
    if not kosync or not Queue or not loggedIn(kosync.settings) then return false end
    job.settings, job.path = kosync.settings, kosync.path
    job.device_id = G_reader_settings:readSetting("device_id")
    job.items, job.books = Queue:load(), {}
    local books = {}
    local function book(digest)
        if not books[digest] then
            local known = place(digest)
            books[digest] = {
                digest = digest, items = {}, seen = known.seen, here = known.here,
            }
            table.insert(job.books, books[digest])
        end
        return books[digest]
    end
    -- The open book first: someone is looking at it.
    if job.pull then
        job.digest = job.pull:getDocumentDigest()
        if job.digest then book(job.digest).wanted = true end
    elseif job.push then
        job.digest = job.push:getDocumentDigest()
        if job.digest then book(job.digest).force = true end
    end
    for index, item in ipairs(job.items) do
        if type(item.document) ~= "string" or not item.progress or type(item.percentage) ~= "number"
                or not item.device or not item.device_id then
            logger.warn("offline-sync: dropping a broken place")
            unqueue(function(other) return sameItem(other, item) end)
        elseif not (job.pull and job.by_hand and item.document == job.digest) then
            -- (A pull by hand is for the server's place, so ours doesn't go first.)
            table.insert(book(item.document).items, { index = index, item = item })
        end
    end
    -- An earlier job may have settled it since, but by hand means now.
    local forced = job.push and job.digest and book(job.digest)
    local last = forced and forced.items[#forced.items]
    if forced and job.item and not (last and samePlace(last.item, job.item)) then
        table.insert(job.items, job.item)
        table.insert(forced.items, { index = #job.items, item = job.item })
    end
    return #job.books > 0
end

local function alive(kosync) return kosync and kosync == current end

local send

-- Cancel in kosync's question: ours counts, so it no longer waits. Only an answer settles
-- it, not a popup that was closed by sleep or with the book.
local function turnedDown(digest, theirs)
    place(digest).seen = { progress = theirs.progress, percentage = theirs.percentage }
    savePlace(digest)
    markTried(function(item) return item.document == digest end, nil)
    send()
end

-- Lets kosync handle the server's place as if it had just asked for it.
local function handOver(job, theirs, held)
    local kosync, digest = job.pull, job.digest
    local ConfirmBox = require("ui/widget/confirmbox")
    local new, own_new = ConfirmBox.new, rawget(ConfirmBox, "new")
    ConfirmBox.new = function(class, options)
        options.cancel_callback = function() turnedDown(digest, theirs) end
        options.dismissable = false -- a page tapped beside it isn't an answer
        options.onClose = function(box) UIManager:close(box) return true end -- nor is powering off
        return new(class, options)
    end
    -- Both moved: ask, whatever kosync is set to do with newer places and older ones.
    local settings = kosync.settings
    local turned, forward, backward = kosync.last_page_turn_timestamp, settings.sync_forward, settings.sync_backward
    if held then kosync.last_page_turn_timestamp, settings.sync_forward, settings.sync_backward = 0, 1, 1 end
    local Client = require("KOSyncClient")
    local get_progress = Client.get_progress
    Client.get_progress = function(_, _, _, _, callback) callback(true, theirs) end
    kosync.pull_timestamp = 0
    local ok, err = pcall(kosync.offline_sync_getProgress, kosync, false, job.by_hand)
    Client.get_progress = get_progress
    ConfirmBox.new = own_new
    kosync.last_page_turn_timestamp, settings.sync_forward, settings.sync_backward = turned, forward, backward
    if not ok then logger.warn("offline-sync:", err) end
end

local function hear(job, line)
    if line.dead then
        job.dead, job.status = true, line.status
        logger.info("offline-sync: no sync server there:", line.status or "no answer")
    elseif line.item then
        local item = job.items[line.item]
        local function matches(other) return sameItem(other, item) end
        if line.own == "sent" then
            unqueue(matches)
            setHere(item.document, item.progress, item.percentage)
        else
            -- Held is the whole book: pages may have been turned since this job began.
            local held = line.own == "held"
            markTried(held and function(other) return other.document == item.document end or matches,
                held and "held" or "refused")
        end
        if job.push and item.document == job.digest then job.sent = line.own == "sent" end
    elseif line.theirs and alive(job.pull) and not Device.screen_saver_mode then
        job.answered = line.own ~= "kept"
        if line.own == "sent" then -- ours is the latest now
            job.pull.pull_timestamp = UIManager:getElapsedTimeSinceBoot()
        elseif line.own ~= "kept" then
            handOver(job, line.theirs, line.own == "held")
        end
    end
end

local function finished(job)
    if job.message then UIManager:close(job.message) end
    if job.by_hand then
        if job.sent then
            say("Your place was sent.", 3)
        elseif job.push or not job.answered and alive(job.pull) then
            local text = job.push and "Your place wasn't sent, but it is kept and goes with the next sync.\n\n"
                or "Couldn't get the place from the server.\n\n"
            if job.dead and job.status == 401 then
                text = text .. "The sync server didn't accept the login."
            elseif job.dead and job.status then
                text = text .. "Something answered, but not the sync server. This Wi-Fi may want you to sign in first."
            elseif job.dead then
                text = text .. "The sync server didn't answer."
            else
                text = text .. "The sync server refused it."
            end
            say(text, 6)
        end
        return
    end
    if job.dead and not job.status and connected() and connected_at
            and time.now() - connected_at < RETRY_FOR then
        UIManager:scheduleIn(RETRY, function() sync({ pull = job.pull }) end)
    end
    if NetworkMgr.automaticSyncDone then -- in 2-wifi-off-after-sync.lua
        NetworkMgr:automaticSyncDone()
    end
end

-- Takes in what the subprocess wrote. True when it's over.
local function look()
    local job = running
    local size = ffiUtil.getNonBlockingReadSize(job.fd)
    local exited = size == 0 and ffiUtil.isSubProcessDone(job.pid)
    if exited then size = ffiUtil.getNonBlockingReadSize(job.fd) end -- written just before
    if size and size > 0 then
        local buffer = ffi.new("char[?]", size)
        local got = tonumber(C.read(job.fd, ffi.cast("void *", buffer), size))
        job.text = job.text .. (got > 0 and ffi.string(buffer, got) or "")
        job.heard = time.now()
        while true do
            local line, rest = job.text:match("^([^\n]*)\n(.*)$")
            if not line then break end
            job.text = rest
            local ok, data = pcall(json.decode, line)
            if ok and type(data) == "table" then
                local fine, err = pcall(hear, job, data)
                if not fine then logger.warn("offline-sync:", err) end
            end
        end
        return false
    end
    if not exited then
        if time.now() - job.heard < time.s(SILENCE) then return false end
        logger.info("offline-sync: gave up waiting")
        job.dead = true
        ffiUtil.terminateSubProcess(job.pid)
        local pid = job.pid
        local function collect()
            if not ffiUtil.isSubProcessDone(pid) then UIManager:scheduleIn(1, collect) end
        end
        collect()
    end
    C.close(job.fd)
    running = nil
    finished(job)
    return true
end

local function watch()
    if not running then return end
    if look() then pump() else UIManager:scheduleIn(STEP, watch) end
end

pump = function()
    while not running and #jobs > 0 do
        local job = table.remove(jobs, 1)
        if not (job.pull or job.push) or alive(job.pull or job.push) then
            local pid, fd
            if not connected() then -- lost since
                job.dead = true
            elseif prepare(job) then
                pid, fd = ffiUtil.runInSubProcess(function(_, child_fd)
                    talk(job, function(line) ffiUtil.writeToFD(child_fd, json.encode(line) .. "\n") end)
                end, true)
                if not pid then
                    logger.warn("offline-sync:", fd)
                    job.dead = true
                end
            end
            if pid then
                job.pid, job.fd, job.text, job.heard = pid, fd, "", time.now()
                running = job
                UIManager:unschedule(watch)
                UIManager:scheduleIn(STEP, watch)
            else
                finished(job)
            end
        elseif job.by_hand then
            if job.message then UIManager:close(job.message) end
        else
            finished(job) -- the book was closed, but Wi-Fi may be on for it
        end
    end
end

local function pulling(kosync)
    if running and running.pull == kosync then return true end
    for _, job in ipairs(jobs) do
        if job.pull == kosync then return true end
    end
    return false
end

sync = function(job)
    job = job or {}
    if job.by_hand then
        job.message = say("Syncing…", 30)
    elseif job.pull and pulling(job.pull) then
        return
    elseif not job.pull then
        for _, other in ipairs(jobs) do
            if not other.by_hand then return end -- sends the whole queue anyway
        end
    end
    table.insert(jobs, job)
    pump()
end

-- Sends the queue, connecting first if KOReader may.
send = function(then_)
    if connected() then
        if waiting() then sync() end
    elseif waiting(true) and mayConnect() then
        NetworkMgr:beforeWifiAction(function()
            sync()
            if then_ then then_() end
        end)
    end
end

-- For when the network or KOReader is about to go: sends, and waits for it, but not long.
local function sendNow()
    local deadline, tried = time.now() + time.s(EXIT_WAIT), false
    while time.now() < deadline do
        if running then
            if not look() then ffiUtil.usleep(50000) end
        elseif tried or not waiting(true) or not connected() then
            break
        else
            tried = true
            jobs = {}
            sync()
        end
    end
end

-- kosync ------------------------------------------------------------------------------

local function whyNot(kept)
    return (kept and "Your place is kept, and is sent when you turn Offline mode off.\n\n" or "")
        .. "Offline mode is on, so KOReader doesn't connect by itself. Turn Offline mode off, or turn Wi-Fi on yourself."
end

userpatch.registerPatchPluginFunc("kosync", function(KOSync)
    if KOSync.offline_sync_patched then return end
    KOSync.offline_sync_patched = true

    local getProgress, updateProgress = KOSync.getProgress, KOSync.updateProgress
    KOSync.offline_sync_getProgress = getProgress

    KOSync.getProgress = function(self, ensure_networking, interactive)
        if self ~= current then return end -- closed since: kosync waits a second after a wake
        if not loggedIn(self.settings) then return getProgress(self, ensure_networking, interactive) end
        if interactive then
            local function pull() sync({ pull = self, by_hand = true }) end
            if connected() then return pull() end
            if isOffline() then say(whyNot(), 6) return end
            NetworkMgr:beforeWifiAction(pull)
            return
        end
        if pulling(self) then return end
        if UIManager:getElapsedTimeSinceBoot() - self.pull_timestamp <= DEBOUNCE then
            if connected() and waiting() then sync() end
            return
        end
        -- Now, not once connected: a page turned while connecting doesn't make an old place
        -- newer than the server's.
        keepPlace(self)
        if connected() then
            sync({ pull = self })
        elseif ensure_networking and mayConnect() then
            NetworkMgr:beforeWifiAction(function() sync({ pull = self }) end)
        elseif ensure_networking and not Device:hasSeamlessWifiToggle() then
            -- A phone's Wi-Fi can take a while to come back after a wake.
            for _, seconds in ipairs({ 4, 12 }) do
                UIManager:scheduleIn(seconds, function()
                    if self == current and connected()
                            and UIManager:getElapsedTimeSinceBoot() - self.pull_timestamp > DEBOUNCE then
                        sync({ pull = self })
                    end
                end)
            end
        end
    end

    KOSync.updateProgress = function(self, ensure_networking, interactive, on_suspend)
        if self ~= current then return end
        if not loggedIn(self.settings) then return updateProgress(self, ensure_networking, interactive, on_suspend) end
        if interactive then
            local item = keepPlace(self, true)
            local function push() sync({ push = self, item = item, by_hand = true }) end
            if connected() then return push() end
            if isOffline() then say(whyNot(true), 6) return end
            NetworkMgr:beforeWifiAction(push)
            return
        end
        keepPlace(self)
        if not ensure_networking then
            if connected() and waiting() then sync() end
            return
        end
        send(on_suspend and function()
            -- As in kosync: clears what the "Connecting" message leaves on the sleep screen.
            local widget = UIManager:getTopmostVisibleWidget()
            if widget and widget.modal and widget.tag == "NetworkMgr" and not widget.dismiss_callback then
                widget.dismiss_callback = function() UIManager:setDirty(nil, "full") end
            end
        end)
    end

    KOSync._onCloseDocument = function(self)
        self.onResume, self.onSuspend = nil, nil -- as in kosync
        keepPlace(self)
        -- After a moment, so that the book closes first. On exit, Device.exit below sends it.
        UIManager:scheduleIn(1, send)
    end

    -- The network is going away: too late to send. (Turned off by hand: see disableWifi.)
    KOSync._onNetworkDisconnecting = function(self) keepPlace(self) end

    -- Always followed by a pull, which sends the queue first.
    KOSync.drainQueue = function() end

    -- Moving to the server's place settles it: there is nothing of ours left to send.
    local syncToProgress = KOSync.syncToProgress
    KOSync.syncToProgress = function(self, ...)
        syncToProgress(self, ...)
        local digest, now = self:getDocumentDigest(), here(self)
        if not digest then return end
        self.offline_sync_opened = nil
        saveBook(self)
        unqueue(function(item) return item.document == digest end)
        setHere(digest, now.progress, now.percentage)
    end

    local onReaderReady = KOSync.onReaderReady
    KOSync.onReaderReady = function(self, ...)
        current = self
        local digest, now = self:getDocumentDigest(), here(self)
        if digest and now.progress and now.percentage then
            local known = place(digest).here
            if not known then
                known = now
                setHere(digest, now.progress, now.percentage)
            end
            -- Where reading starts. (The same page can come back under another name.) If it
            -- isn't the last synced place, KOReader ended without queueing it, in a crash say.
            if samePlace(known, now) or math.abs(known.percentage - now.percentage) < SAME then
                self.offline_sync_opened = tostring(now.progress)
            else
                self.offline_sync_recovered = tostring(now.progress)
            end
        end
        return onReaderReady(self, ...)
    end

    local onCloseWidget = KOSync.onCloseWidget
    KOSync.onCloseWidget = function(self, ...)
        if current == self then current = nil end
        return onCloseWidget(self, ...)
    end
end)

-- The network -------------------------------------------------------------------------

local beforeWifiAction = NetworkMgr.beforeWifiAction
NetworkMgr.beforeWifiAction = function(self, ...)
    if isOffline() and not connected() then
        say(whyNot(), 6)
        return false
    end
    return beforeWifiAction(self, ...)
end

-- Whatever else might turn on the radio. 16 (EBUSY) makes the callers stop quietly.
local requestToTurnOnWifi = NetworkMgr.requestToTurnOnWifi
NetworkMgr.requestToTurnOnWifi = function(self, wifi_cb, interactive)
    if isOffline() and not interactive then return 16 end
    return requestToTurnOnWifi(self, wifi_cb, interactive)
end

local disableWifi = NetworkMgr.disableWifi
NetworkMgr.disableWifi = function(self, cb, interactive)
    if interactive and connected() then
        if current and current.settings.auto_sync and loggedIn(current.settings) then keepPlace(current) end
        sendNow()
    end
    return disableWifi(self, cb, interactive)
end

-- KOReader restores Wi-Fi at its next start if this is set.
local function dontRestore()
    NetworkMgr.wifi_was_on = false
    G_reader_settings:makeFalse("wifi_was_on")
end

local onNetworkConnected = NetworkListener.onNetworkConnected
NetworkListener.onNetworkConnected = function(self, ...)
    if isOffline() then dontRestore() end
    connected_at = time.now()
    -- With a book open, kosync's pull does this.
    UIManager:scheduleIn(1, function()
        if connected() and waiting() then sync() end
    end)
    if onNetworkConnected then return onNetworkConnected(self, ...) end
end

local onResume = NetworkListener.onResume
NetworkListener.onResume = function(self, ...)
    -- Android doesn't tell KOReader about a new network.
    UIManager:scheduleIn(2, function()
        if connected() and waiting() then sync() end
    end)
    if onResume and not isOffline() then return onResume(self, ...) end
end

local exit = Device.exit
Device.exit = function(self, ...)
    local ok, err = pcall(sendNow)
    if not ok then logger.warn("offline-sync:", err) end
    return exit(self, ...)
end

-- Offline mode ------------------------------------------------------------------------

local function mark() return isOffline() and "Offline" or nil end

local function markFooter()
    local ui = require("apps/reader/readerui").instance
    local footer = ui and ui.view and ui.view.footer
    if not footer then return end
    footer:removeAdditionalFooterContent(mark)
    if isOffline() then footer:addAdditionalFooterContent(mark) end
    UIManager:broadcastEvent(Event:new("UpdateFooter", true))
end

NetworkListener.onReaderReady = function()
    if isOffline() then UIManager:nextTick(markFooter) end
end

local FileManager = require("apps/filemanager/filemanager")
local updateTitleBarPath = FileManager.updateTitleBarPath
FileManager.updateTitleBarPath = function(self, ...)
    if not isOffline() then return updateTitleBarPath(self, ...) end
    local bar = self.title_bar
    local setSubTitle = bar.setSubTitle
    bar.setSubTitle = function(this, text, ...) return setSubTitle(this, "Offline mode · " .. text, ...) end
    updateTitleBarPath(self, ...)
    bar.setSubTitle = nil -- the class's own again
end
FileManager.onPathChanged = FileManager.updateTitleBarPath

local function setOffline(on)
    G_reader_settings:saveSetting("offline_mode", on or nil)
    if on then dontRestore() end
    G_reader_settings:flush()
    markFooter()
    if FileManager.instance then FileManager.instance:updateTitleBarPath() end

    if on then
        -- A connection that KOReader is making by itself; not one that you asked for.
        if NetworkMgr.pending_connection and not connected()
                and NetworkMgr.turnedOnByItself and NetworkMgr:turnedOnByItself() then
            NetworkMgr:_abortWifiConnection()
        end
        local text = "Offline mode is on.\n\n"
            .. (Device:hasSeamlessWifiToggle() and "KOReader won't turn on Wi-Fi by itself. " or "KOReader won't open the Wi-Fi settings by itself. ")
            .. "Your places are kept, and sent when you turn Offline mode off."
        if connected() then
            text = text .. "\n\nYou are still connected. Until that ends, sync goes on."
            if current and current.settings.auto_sync then current:updateProgress(false, false) end
        end
        say(text, 6)
        return
    end
    if connected() or mayConnect() then
        say("Offline mode is off.", 2)
    else
        say("Offline mode is off, but there is no network yet. Your places are sent when KOReader next opens a book or comes back to the front with a connection.", 6)
    end
    if current and current.settings.auto_sync then
        current.pull_timestamp = 0
        current:getProgress(true, false)
    else
        send()
    end
end

NetworkListener.onToggleOfflineMode = function()
    setOffline(not isOffline())
    return true
end

Dispatcher:registerAction("toggle_offline_mode", {
    category = "none", event = "ToggleOfflineMode", title = "Toggle Offline mode", device = true,
})

local getMenuTable = NetworkMgr.getMenuTable
NetworkMgr.getMenuTable = function(self, common_settings)
    common_settings.offline_mode = {
        text = "Offline mode",
        help_text = "For a flight. KOReader doesn't turn on Wi-Fi or open the Wi-Fi settings by itself. The places you reach are kept, and sent when you turn this off.",
        checked_func = isOffline,
        callback = function() setOffline(not isOffline()) end,
    }
    return getMenuTable(self, common_settings)
end
for _, name in ipairs({ "reader", "filemanager" }) do
    local tab = require("ui/elements/" .. name .. "_menu_order").setting
    for i, item in ipairs(tab) do
        if item == "network" then table.insert(tab, i, "offline_mode") break end
    end
end
