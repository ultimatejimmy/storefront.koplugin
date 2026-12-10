-- Catalog entry points must never perform DNS or HTTP on KOReader's UI thread.
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local failures = 0
local function check(label, condition, details)
    if condition then
        print("PASS", label)
    else
        failures = failures + 1
        print("FAIL", label, details or "")
    end
end

local NetworkMgr = package.loaded["ui/network/manager"]
local Storefront = require("main")
local CatalogClient = require("storefront_net_catalog")
local Cache = require("storefront_cache")
local GitHub = require("storefront_net_github")
local Screensavers = require("storefront_screensavers_ui")
local originalFetchAsync = CatalogClient.fetchAndUpdateCacheAsync

local function runBrowserRefresh(is_online, is_connected)
    local calls = { dns = 0, native_prompt = 0, refresh = 0 }
    NetworkMgr.isOnline = function()
        calls.dns = calls.dns + 1
        return is_online
    end
    NetworkMgr.isConnected = function() return is_connected end
    NetworkMgr.beforeWifiAction = function()
        calls.native_prompt = calls.native_prompt + 1
    end
    NetworkMgr.runWhenOnline = function(self, callback)
        if self:isOnline() then
            callback()
        elseif not self:isConnected() then
            self:beforeWifiAction(callback)
        else
            self:beforeWifiAction()
        end
    end
    NetworkMgr.runWhenConnected = function(self, callback)
        if self:isConnected() then
            callback()
        else
            self:beforeWifiAction(callback)
        end
    end

    local sf = setmetatable({
        browser_state = { kind = "plugin", tab = "Plugins" },
        ensureBrowserState = function() end,
        resetBrowserScrollState = function() end,
        resetFiltersForRefresh = function() end,
        isRefreshing = function() return false end,
        softRefreshCurrentBrowserView = function() end,
        refreshCache = function()
            calls.refresh = calls.refresh + 1
        end,
    }, { __index = Storefront })

    sf:browserRefresh()
    return calls
end

do
    local calls = runBrowserRefresh(false, false)
    check("Wi-Fi off keeps the native connection flow without a DNS probe",
        calls.native_prompt == 1 and calls.refresh == 0 and calls.dns == 0,
        string.format("prompt=%d refresh=%d dns=%d", calls.native_prompt, calls.refresh, calls.dns))
end

do
    local calls = runBrowserRefresh(false, true)
    check("Connected Wi-Fi without Internet schedules refresh without a DNS probe",
        calls.refresh == 1 and calls.dns == 0,
        string.format("refresh=%d dns=%d", calls.refresh, calls.dns))
end

do
    local calls = runBrowserRefresh(true, true)
    check("Online manual refresh still runs without a new DNS probe",
        calls.refresh == 1 and calls.dns == 0 and calls.native_prompt == 0,
        string.format("refresh=%d dns=%d prompt=%d", calls.refresh, calls.dns, calls.native_prompt))
end

local function runBackgroundCheck(is_online, is_connected)
    local calls = { dns = 0, fetch = 0 }
    NetworkMgr.isOnline = function()
        calls.dns = calls.dns + 1
        return is_online
    end
    NetworkMgr.isConnected = function() return is_connected end

    local oldDirect = GitHub.isDirectApiEnabled
    local oldCount = Cache.countRepos
    local oldLastFetched = Cache.getLastFetched
    local oldInProgress = CatalogClient.isAsyncFetchInProgress
    local oldHasPreviews = CatalogClient.hasExtractedFontPreviews
    local oldHasFonts = CatalogClient.hasDedicatedFontsCatalog
    local oldFontsEtag = CatalogClient.getStoredFontsCatalogEtag
    GitHub.isDirectApiEnabled = function() return false end
    Cache.countRepos = function() return 0 end
    Cache.getLastFetched = function() return 0 end
    CatalogClient.isAsyncFetchInProgress = function() return false end
    CatalogClient.hasExtractedFontPreviews = function() return true end
    CatalogClient.hasDedicatedFontsCatalog = function() return true end
    CatalogClient.getStoredFontsCatalogEtag = function() return "cached" end
    CatalogClient.fetchAndUpdateCacheAsync = function()
        calls.fetch = calls.fetch + 1
    end

    local sf = {
        browser_state = { tab = "Plugins" },
        syncPendingFontDownloads = function() end,
    }
    Storefront.maybeCheckCatalogBackground(sf)

    GitHub.isDirectApiEnabled = oldDirect
    Cache.countRepos = oldCount
    Cache.getLastFetched = oldLastFetched
    CatalogClient.isAsyncFetchInProgress = oldInProgress
    CatalogClient.hasExtractedFontPreviews = oldHasPreviews
    CatalogClient.hasDedicatedFontsCatalog = oldHasFonts
    CatalogClient.getStoredFontsCatalogEtag = oldFontsEtag
    CatalogClient.fetchAndUpdateCacheAsync = originalFetchAsync
    return calls
end

do
    local calls = runBackgroundCheck(false, false)
    check("Background open-store check skips Wi-Fi off without a DNS probe",
        calls.fetch == 0 and calls.dns == 0,
        string.format("fetch=%d dns=%d", calls.fetch, calls.dns))
end

do
    local calls = runBackgroundCheck(false, true)
    check("Background stale-cache work stays asynchronous without Internet",
        calls.fetch == 1 and calls.dns == 0,
        string.format("fetch=%d dns=%d", calls.fetch, calls.dns))
end

do
    local InstallStore = require("storefront_installs")
    local oldListFonts = InstallStore.listFonts
    local dns_probes = 0
    NetworkMgr.isOnline = function()
        dns_probes = dns_probes + 1
        return false
    end
    NetworkMgr.isConnected = function() return true end
    InstallStore.listFonts = function() return {} end

    Storefront.syncPendingFontDownloads({})
    check("Opening Storefront does not DNS-probe for empty pending font work",
        dns_probes == 0,
        string.format("dns=%d", dns_probes))
    InstallStore.listFonts = oldListFonts
end

do
    local oldFetch = CatalogClient.fetchAndUpdateCacheAsync
    local oldCount = Cache.countRepos
    local oldCachedCatalog = Screensavers.getCachedCatalog
    local oldSynchronousFetch = Screensavers.fetchCatalog
    local synchronous_fetches = 0
    local callback_ok = nil

    CatalogClient.fetchAndUpdateCacheAsync = function(_, callback)
        callback(true, "updated")
    end
    Cache.countRepos = function() return 0 end
    Screensavers.getCachedCatalog = function() return {} end
    Screensavers.fetchCatalog = function()
        synchronous_fetches = synchronous_fetches + 1
    end

    local sf = setmetatable({
        browser_state = { kind = "plugin", tab = "Plugins" },
        ensureBrowserState = function() end,
    }, { __index = Storefront })
    sf:refreshCache("plugin", function(ok) callback_ok = ok end)

    check("Refresh completion never retries screensavers with synchronous HTTP",
        callback_ok == true and synchronous_fetches == 0,
        string.format("callback=%s sync_fetches=%d", tostring(callback_ok), synchronous_fetches))

    CatalogClient.fetchAndUpdateCacheAsync = oldFetch
    Cache.countRepos = oldCount
    Screensavers.getCachedCatalog = oldCachedCatalog
    Screensavers.fetchCatalog = oldSynchronousFetch
end

do
    local ui_requests = 0
    local unavailable_http = {
        request = function()
            ui_requests = ui_requests + 1
            return nil, "timeout", {}
        end,
    }
    package.loaded["socket.http"] = unavailable_http
    package.loaded["ssl.https"] = unavailable_http
    package.loaded["ffi/util"] = {}
    package.loaded["ffiutil"] = package.loaded["ffi/util"]
    package.loaded["socketutil"] = {
        FILE_BLOCK_TIMEOUT = 15,
        FILE_TOTAL_TIMEOUT = 30,
        SINK_TIMEOUT_CODE = "sink timeout",
        set_timeout = function(self, _, total) self.total_timeout = total end,
        reset_timeout = function(self) self.total_timeout = -1 end,
        file_sink = function() return function() return 1 end end,
    }

    CatalogClient._async_pid = nil
    local callback_called = false
    local callback_ok = nil
    originalFetchAsync(nil, function(ok)
        callback_called = true
        callback_ok = ok
    end, false)

    check("Missing subprocess fails without synchronous catalog requests",
        callback_called and callback_ok == false and ui_requests == 0,
        string.format("callback=%s ok=%s ui_requests=%d", tostring(callback_called), tostring(callback_ok), ui_requests))
end

local function runBundledFallback(has_cached_plugins)
    local scheduled = {}
    package.loaded["ui/uimanager"] = {
        scheduleIn = function(_, _, callback) scheduled[#scheduled + 1] = callback end,
        unschedule = function() end,
        forceRePaint = function() end,
    }

    local child_message = nil
    local mock_ffi = {
        joinPath = function(...) return table.concat({ ... }, "/") end,
        realpath = function(path) return path end,
        runInSubProcess = function(worker)
            worker(4242, 99)
            return 4242, 99
        end,
        writeToFD = function(_, message) child_message = message end,
        readAllFromFD = function() return child_message end,
        isSubProcessDone = function() return true end,
        terminateSubProcess = function() end,
    }
    package.loaded["ffi/util"] = mock_ffi
    package.loaded["ffiutil"] = mock_ffi

    local cache_root = has_cached_plugins
        and "/tmp/storefront-populated-cache-regression"
        or "/tmp/storefront-empty-cache-regression"
    package.loaded["datastorage"] = {
        getDataDir = function() return cache_root end,
        getSettingsDir = function() return cache_root end,
    }
    local made_dir = os.execute("mkdir -p " .. cache_root .. "/cache/Storefront")
    assert(made_dir == 0 or made_dir == true, "could not create cache test directory")

    local oldCount = Cache.countRepos
    local oldPeek = Cache.peekCount
    local oldBundledPath = CatalogClient.getBundledCatalogPath
    local bundled_reads = 0
    local cache_count = function(kind)
        if kind == "plugin" then return has_cached_plugins and 100 or 0 end
        return 0
    end
    Cache.countRepos = cache_count
    Cache.peekCount = cache_count
    CatalogClient.getBundledCatalogPath = function()
        bundled_reads = bundled_reads + 1
        return nil
    end

    CatalogClient._async_pid = nil
    CatalogClient._poll_func = nil
    CatalogClient._poll_fd = nil
    local callback_ok = nil
    originalFetchAsync(nil, function(ok) callback_ok = ok end, false)
    assert(#scheduled == 1, "catalog poll was not scheduled")
    scheduled[1]()

    Cache.countRepos = oldCount
    Cache.peekCount = oldPeek
    CatalogClient.getBundledCatalogPath = oldBundledPath
    local cleaned = os.execute("rm -rf " .. cache_root)
    assert(cleaned == 0 or cleaned == true, "could not remove cache test directory")
    return bundled_reads, callback_ok
end

do
    local bundled_reads, callback_ok = runBundledFallback(true)
    check("Offline worker never substitutes bundled data for a populated cache",
        bundled_reads == 0 and callback_ok == false,
        string.format("bundled_reads=%d callback=%s", bundled_reads, tostring(callback_ok)))
end

do
    local bundled_reads = runBundledFallback(false)
    check("Empty cache keeps the bundled first-run fallback", bundled_reads == 1,
        string.format("bundled_reads=%d", bundled_reads))
end

print(string.format("Offline responsiveness failures: %d", failures))
if failures > 0 then os.exit(1) end
