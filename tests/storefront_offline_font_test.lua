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
local submitted = {}
local wrap_calls = 0
local wrap_error = false
local subprocess_completed = true
local subprocess_result = false
local upsert_calls = 0
local upserted = nil
local font_records = {}
local on_wrap = nil
local throw_on_upsert = false

package.loaded["socket.http"] = unavailable_http
package.loaded["ssl.https"] = unavailable_http
package.loaded["socketutil"] = {
    FILE_BLOCK_TIMEOUT = 15,
    FILE_TOTAL_TIMEOUT = 30,
    set_timeout = function() end,
    reset_timeout = function() end,
    file_sink = function() return function() return 1 end end,
}
package.loaded["ui/trapper"] = {
    wrap = function(self, callback)
        if type(self) == "function" then callback = self end
        wrap_calls = wrap_calls + 1
        if on_wrap then
            local hook = on_wrap
            on_wrap = nil
            hook()
        end
        if callback then
            local ok, err = xpcall(callback, debug.traceback)
            if not ok then
                wrap_error = true
                return false, err
            end
        end
    end,
    dismissableRunInSubprocess = function(self, task, invisible)
        if type(self) == "function" then
            invisible = task
            task = self
        end
        submitted[#submitted + 1] = { task = task, invisible = invisible }
        return subprocess_completed, subprocess_result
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
    isConnected = function() return true end,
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

local function reset()
    submitted = {}
    wrap_calls = 0
    wrap_error = false
    subprocess_completed = true
    subprocess_result = false
    upsert_calls = 0
    upserted = nil
    font_records = {}
    on_wrap = nil
    throw_on_upsert = false
end

-- A due queue must hand network work to the subprocess runner, never run it inline.
do
    reset()
    font_records = { ["offline-font"] = newDueFont("Offline Test Font") }
    Storefront:syncPendingFontDownloads()

    check("Due pending fonts are submitted to the subprocess runner",
        #submitted == 1, string.format("submitted=%d", #submitted))
    check("The queue is wrapped in one Trapper coroutine",
        wrap_calls == 1, string.format("wrap_calls=%d", wrap_calls))
    check("Submitted work uses an invisible trap",
        submitted[1] ~= nil and submitted[1].invisible == false,
        tostring(submitted[1] and submitted[1].invisible))
    check("Pending font failure never issues HTTP on the UI thread",
        ui_requests == 0, string.format("ui_requests=%d", ui_requests))
end

-- A completed failed job must record exactly one retry attempt.
do
    reset()
    font_records = { ["offline-font"] = newDueFont("Offline Test Font") }
    Storefront:syncPendingFontDownloads()

    check("Offline failure preserves retry state exactly once",
        upserted ~= nil
            and upserted.pending_download == true
            and upserted.failed_attempts == 1
            and upsert_calls == 1,
        string.format("pending=%s attempts=%s upserts=%d",
            tostring(upserted and upserted.pending_download),
            tostring(upserted and upserted.failed_attempts),
            upsert_calls))
    check("Completed failed job records its attempt timestamp",
        upserted ~= nil and (upserted.last_attempt_ts or 0) > 0,
        tostring(upserted and upserted.last_attempt_ts))
end

-- One job per due pending item, and none for items still in their retry window.
do
    reset()
    local recent = newDueFont("Recent Font")
    recent.last_attempt_ts = os.time()
    font_records = {
        ["font-a"] = newDueFont("Font A"),
        ["font-b"] = newDueFont("Font B"),
        ["font-c"] = newDueFont("Font C"),
        ["font-recent"] = recent,
    }
    Storefront:syncPendingFontDownloads()

    check("One subprocess job is submitted per due pending font",
        #submitted == 3, string.format("submitted=%d", #submitted))
    check("All queued jobs use invisible traps",
        submitted[1] ~= nil and submitted[2] ~= nil and submitted[3] ~= nil
            and submitted[1].invisible == false
            and submitted[2].invisible == false
            and submitted[3].invisible == false)
    check("The queue uses a single Trapper coroutine wrapper",
        wrap_calls == 1, string.format("wrap_calls=%d", wrap_calls))
end

-- A dismissed subprocess must not mutate state or start remaining jobs.
do
    reset()
    subprocess_completed = false
    local record = newDueFont("Cancelled Font")
    local second_record = newDueFont("Second Cancelled Font")
    font_records = {
        ["cancelled-font"] = record,
        ["second-cancelled-font"] = second_record,
    }
    Storefront:syncPendingFontDownloads()

    check("Dismissed subprocess leaves retry and install state untouched",
        upsert_calls == 0
            and record.pending_download == true
            and record.failed_attempts == 0
            and record.last_attempt_ts == 0
            and second_record.pending_download == true,
        string.format("upserts=%d pending=%s attempts=%s last_attempt=%s", upsert_calls,
            tostring(record.pending_download), tostring(record.failed_attempts),
            tostring(record.last_attempt_ts)))
    check("Dismissed subprocess stops the remaining queue",
        #submitted == 1, string.format("submitted=%d", #submitted))
end
-- A concurrent call must not start a second queue for the same pending font.
do
    reset()
    font_records = { ["reentrant-font"] = newDueFont("Reentrant Font") }
    on_wrap = function()
        Storefront:syncPendingFontDownloads()
    end
    Storefront:syncPendingFontDownloads()

    check("Re-entrant sync does not duplicate subprocess jobs",
        wrap_calls == 1 and #submitted == 1,
        string.format("wrap_calls=%d submitted=%d", wrap_calls, #submitted))
end

-- An exception must not prevent a later queue from running.
do
    reset()
    font_records = { ["error-font"] = newDueFont("Error Font") }
    throw_on_upsert = true
    Storefront:syncPendingFontDownloads()
    local failed = wrap_error
    throw_on_upsert = false
    font_records = { ["error-font"] = newDueFont("Error Font") }
    Storefront:syncPendingFontDownloads()
    check("Queue exception releases the in-flight guard",
        failed and wrap_calls == 2 and #submitted == 2 and upsert_calls == 1,
        string.format("error=%s wraps=%d submitted=%d upserts=%d",
            tostring(failed), wrap_calls, #submitted, upsert_calls))
end


check("No HTTP request executes on the UI thread during synchronization",
    ui_requests == 0, string.format("ui_requests=%d", ui_requests))

print(string.format("Offline font failures: %d", failures))
if failures > 0 then os.exit(1) end