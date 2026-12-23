-- storefront_catalog_routing_test.lua
-- Automatic catalog refreshes run as low-priority Conductor jobs and fail silently (#5102).

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local failures = 0
local function check(label, condition, detail)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label .. "\t" .. tostring(detail or ""))
    end
end

local NetworkMgr = package.loaded["ui/network/manager"]
NetworkMgr.isConnected = function() return true end
NetworkMgr.isWifiOn = function() return true end

local Storefront = require("main")
local CatalogClient = require("storefront_net_catalog")
local Cache = require("storefront_cache")
local Conductor = require("storefront_conductor")
require("storefront_net_github").isDirectApiEnabled = function() return false end

local toasts = 0
package.loaded["storefront_toast"] = { show = function() toasts = toasts + 1 end }

local waiting, needs_previews, age, cancelled = false, false, 7200, 0
local slots, fetches = {}, {}
Cache.countRepos = function() return 10 end
Cache.getLastFetched = function() return os.time() - age end
CatalogClient.isAsyncFetchInProgress = function() return false end
CatalogClient.hasDedicatedFontsCatalog = function() return true end
CatalogClient.getStoredFontsCatalogEtag = function() return "etag" end
CatalogClient.needsFontPreviews = function() return needs_previews end
CatalogClient.isWaitingAfterCrash = function() return waiting end
CatalogClient.cancelCatalogFetch = function() cancelled = cancelled + 1 end
CatalogClient.fetchAndUpdateCacheAsync = function(_, callback, is_background, opts)
    fetches[#fetches + 1] = { callback = callback, background = is_background, opts = opts or {} }
end
Conductor.requestSlot = function(task) slots[#slots + 1] = task end

local function open(tab)
    slots, fetches, toasts = {}, {}, 0
    local sf = {
        browser_state = { tab = tab },
        syncPendingFontDownloads = function() end,
        refreshCurrentBrowserTab = function(self) self.refreshed = true end,
    }
    Storefront.maybeCheckCatalogBackground(sf)
    return sf
end

do
    local sf = open("Plugins")
    local slot = slots[1]
    check("opening the browser with a stale cache queues one job", #slots == 1 and #fetches == 0)
    check("the job can be stopped when memory is low", slot and slot.priority == "idle_bg" and slot.subprocess == true)
    check("its name is known to the crash wait", slot and CatalogClient.noteInterruptedSession({ jobs = { slot.plugin .. ":" .. slot.task } }))

    local done = 0
    slot.run(function() done = done + 1 end)
    check("the job runs a background fetch without previews", #fetches == 1 and fetches[1].background == true and not fetches[1].opts.font_previews)
    slot.cancel("low_memory")
    check("cancelling the job stops the fetch", cancelled == 1)

    fetches[1].callback(false, "low_memory")
    check("a failure frees the slot and shows nothing", done == 1 and toasts == 0 and not sf.refreshed)
    fetches[1].callback(true, "updated")
    check("a success refreshes the browser", sf.refreshed == true and toasts == 1)
end

do
    waiting = true
    open("Plugins")
    check("no job is queued during the crash wait", #slots == 0)
    waiting = false
end

do
    age, needs_previews = 60, true
    open("Plugins")
    check("missing previews alone don't refresh from another tab", #slots == 0)

    local sf = open("Fonts")
    check("the Fonts tab asks for missing previews", #slots == 1)
    slots[1].run(function() end)
    check("and its fetch includes them", fetches[1].opts.font_previews == true)
    Storefront.maybeCheckCatalogBackground(sf)
    check("but not again straight away", #slots == 1)

    -- A refresh from another tab ran moments ago
    slots = {}
    sf._last_font_previews_check_time = nil
    Storefront.maybeCheckCatalogBackground(sf)
    check("a recent refresh without previews doesn't block them", #slots == 1)
end

do
    for _, name in ipairs({ "notification_catalog_sync", "network_connected_sync", "legacy_catalog_recovery", "bg_catalog_retry", "bg_catalog_init" }) do
        check(name .. " starts the crash wait", CatalogClient.noteInterruptedSession({ jobs = { "storefront:" .. name } }))
    end
end

print(string.format("Catalog routing failures: %d", failures))
if failures > 0 then os.exit(1) end
