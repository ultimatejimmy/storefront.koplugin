-- Verify pending font downloads never issue HTTP on the caller's UI thread.
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. package.path
require("spec_helper")

local failures = 0
local function check(label, condition, detail)
    if condition then
        print("PASS", label)
    else
        failures = failures + 1
        print("FAIL", label, detail or "")
    end
end

local ui_requests = 0
local unavailable_http = {
    request = function()
        ui_requests = ui_requests + 1
        return nil, "timeout", {}
    end,
}
local submitted = {}      -- background processes started
local slots = {}          -- Conductor jobs requested
local timers = {}         -- pending UIManager timers
local terminated = {}
local removed = {}
local child_done = true
local child_message = "FAIL"
local hold_slots = false  -- true: Conductor queues jobs instead of running them
local upsert_calls = 0
local upserted = nil
local font_records = {}
local throw_on_upsert = false
local connected = true

local real_remove = os.remove
os.remove = function(path)
    removed[#removed + 1] = path
    return real_remove(path)
end

package.loaded["socket.http"] = unavailable_http
package.loaded["ssl.https"] = unavailable_http
package.loaded["socketutil"] = {
    FILE_BLOCK_TIMEOUT = 15,
    FILE_TOTAL_TIMEOUT = 30,
    set_timeout = function() end,
    reset_timeout = function() end,
    file_sink = function() return function() return 1 end end,
}
package.loaded["ffi/util"] = {
    runInSubProcess = function(task)
        submitted[#submitted + 1] = task
        return #submitted, #submitted
    end,
    isSubProcessDone = function() return child_done end,
    terminateSubProcess = function(pid) terminated[#terminated + 1] = pid end,
    readAllFromFD = function() return child_message end,
    writeToFD = function() end,
}
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) timers[#timers + 1] = fn end,
    unschedule = function(_, fn)
        for i = #timers, 1, -1 do
            if timers[i] == fn then table.remove(timers, i) end
        end
    end,
}
package.loaded["storefront_conductor"] = {
    requestSlot = function(opts)
        slots[#slots + 1] = opts
        if not hold_slots then opts.run(function() opts.finished = true end) end
    end,
}
package.loaded["datastorage"] = {
    getDataDir = function() return "/tmp" end,
    getSettingsDir = function() return "/tmp" end,
}
package.loaded["storefront_installs"] = {
    listFonts = function() return font_records end,
    upsertFont = function(_, record)
        if throw_on_upsert then
            error("injected upsert failure")
        end
        upsert_calls = upsert_calls + 1
        upserted = {
            pending_download = record.pending_download,
            failed_attempts = record.failed_attempts,
            last_attempt_ts = record.last_attempt_ts,
            download_error = record.download_error,
        }
    end,
}
package.loaded["storefront_cache"] = {
    getRepoByName = function() return nil end,
}
package.loaded["storefront_logger"] = {
    info = function() end,
    warn = function() end,
    err = function() end,
}
package.loaded["ui/network/manager"] = {
    isConnected = function() return connected end,
    isWifiOn = function() return true end,
}
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function() return nil end,
    mkdir = function() return true end,
    dir = function() return function() return nil end end,
}
package.loaded["lfs"] = package.loaded["libs/libkoreader-lfs"]
package.loaded["util"] = {
    makePath = function() return true end,
}
package.loaded["ltn12"] = {
    sink = {
        table = function(target)
            return function(chunk)
                if chunk then target[#target + 1] = chunk end
                return 1
            end
        end,
    },
}

local FontMgr = require("storefront_font_mgr")
local Storefront = {}
FontMgr:init(Storefront)

local function newDueFont(name)
    return {
        font_name = name,
        repo = "offline-font",
        owner = "test",
        download_url = "https://example.invalid/" .. name .. ".ttf",
        pending_download = true,
        last_attempt_ts = 0,
        failed_attempts = 0,
    }
end

local function runTimers()
    local guard = 0
    while #timers > 0 and guard < 500 do
        guard = guard + 1
        table.remove(timers, 1)()
    end
end

-- Releases any queue a previous case left in flight, then clears the fakes
local function reset()
    if slots[#slots] and not slots[#slots].finished then slots[#slots].cancel("cancelled") end
    submitted, slots, timers, terminated, removed = {}, {}, {}, {}, {}
    child_done = true
    child_message = "FAIL"
    hold_slots = false
    upsert_calls = 0
    upserted = nil
    font_records = {}
    throw_on_upsert = false
    connected = true
end

local function wasRemoved(suffix)
    for _, path in ipairs(removed) do
        if path:sub(-#suffix) == suffix then return true end
    end
    return false
end

-- A due font goes to a background process through an idle Conductor job.
do
    reset()
    font_records = { ["offline-font"] = newDueFont("Offline Test Font") }
    Storefront:syncPendingFontDownloads()

    check("Due pending fonts are handed to a background process",
        #submitted == 1, string.format("submitted=%d", #submitted))
    check("The download is a preemptible Conductor subprocess job",
        slots[1] and slots[1].priority == "idle_bg" and slots[1].subprocess == true
            and slots[1].dedupe_key == "storefront_font_sync"
            and type(slots[1].cancel) == "function" and type(slots[1].on_rejected) == "function")
    runTimers()
    check("A failed download records exactly one retry attempt",
        upsert_calls == 1 and upserted.pending_download == true
            and upserted.failed_attempts == 1 and (upserted.last_attempt_ts or 0) > 0,
        string.format("upserts=%d", upsert_calls))
    check("A finished job releases its slot", slots[1].finished == true)
end

-- One job per due font, run one at a time; fonts in their retry window are skipped.
do
    reset()
    local recent = newDueFont("Recent Font")
    recent.last_attempt_ts = os.time()
    font_records = {
        a = newDueFont("Font A"), b = newDueFont("Font B"), c = newDueFont("Font C"),
        recent = recent,
    }
    Storefront:syncPendingFontDownloads()
    check("Only one download runs at a time", #submitted == 1, string.format("submitted=%d", #submitted))
    runTimers()
    check("Every due font is downloaded in turn",
        #submitted == 3 and upsert_calls == 3,
        string.format("submitted=%d upserts=%d", #submitted, upsert_calls))
end

-- Overlapping calls must not queue a second job.
do
    reset()
    hold_slots = true
    font_records = { a = newDueFont("Queued Font") }
    Storefront:syncPendingFontDownloads()
    Storefront:syncPendingFontDownloads()
    check("Overlapping syncs queue only one job", #slots == 1, string.format("slots=%d", #slots))
end

-- A cancel kills the child, removes the partial file and counts no attempt.
do
    reset()
    child_done = false
    local record = newDueFont("Cancelled Font")
    font_records = { a = record }
    Storefront:syncPendingFontDownloads()
    slots[1].cancel("low_memory")
    slots[1].finished = true
    check("Cancel terminates the download process", #terminated == 1)
    check("Cancel removes the partial download", wasRemoved("Cancelled Font_download.tmp"))
    check("Cancel stops polling", #timers == 0, string.format("timers=%d", #timers))
    check("Cancel leaves the font pending with no attempt counted",
        upsert_calls == 0 and record.failed_attempts == 0 and record.pending_download == true)
    Storefront:syncPendingFontDownloads()
    check("A later sync can start after a cancel", #slots == 2, string.format("slots=%d", #slots))
end

-- A rejected job (low memory, suspend) never forks and does not block later syncs.
do
    reset()
    hold_slots = true
    local record = newDueFont("Rejected Font")
    font_records = { a = record }
    Storefront:syncPendingFontDownloads()
    slots[1].on_rejected("low_memory")
    slots[1].finished = true
    check("Rejected job leaves the font pending with no attempt counted",
        #submitted == 0 and upsert_calls == 0 and record.failed_attempts == 0)
    Storefront:syncPendingFontDownloads()
    check("A later sync can start after a rejection", #slots == 2, string.format("slots=%d", #slots))
end

-- An exception must free the slot and not prevent a later queue.
do
    reset()
    font_records = { a = newDueFont("Error Font") }
    throw_on_upsert = true
    Storefront:syncPendingFontDownloads()
    runTimers()
    check("An error releases the Conductor slot", slots[1].finished == true)
    throw_on_upsert = false
    font_records = { a = newDueFont("Error Font") }
    Storefront:syncPendingFontDownloads()
    runTimers()
    check("An error releases the in-flight guard",
        #submitted == 2 and upsert_calls == 1,
        string.format("submitted=%d upserts=%d", #submitted, upsert_calls))
end

-- A hung download is killed and counted as one failed attempt.
do
    reset()
    child_done = false
    font_records = { a = newDueFont("Hung Font") }
    Storefront:syncPendingFontDownloads()
    runTimers()
    check("A hung download is terminated and counted once",
        #terminated == 1 and upsert_calls == 1 and upserted.failed_attempts == 1,
        string.format("terminated=%d upserts=%d", #terminated, upsert_calls))
end

-- Offline: nothing is started and no retry is used up.
do
    reset()
    connected = false
    local record = newDueFont("Offline Font")
    font_records = { a = record }
    Storefront:syncPendingFontDownloads()
    check("Offline sync starts no job or process", #slots == 0 and #submitted == 0)
    check("Offline sync uses up no attempt", upsert_calls == 0 and record.failed_attempts == 0)
end

check("No HTTP request executes on the UI thread during synchronization",
    ui_requests == 0, string.format("ui_requests=%d", ui_requests))

print(string.format("Offline font failures: %d", failures))
if failures > 0 then os.exit(1) end
