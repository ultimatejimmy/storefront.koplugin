-- storefront_catalog_refresh_test.lua
-- Runs the catalog refresh in a real child process with stubbed downloads (#5102):
-- finished catalogs survive a stopped refresh, redundant downloads are skipped, and
-- automatic refreshes wait after KOReader died during one.

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "../?.lua;" .. package.path
-- The real json and ffi/util modules are used, so KOReader's C libraries must be found
package.cpath = "common/?.so;libs/?.so;" .. package.cpath

local failures = 0
local function check(label, condition, detail)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label .. "\t" .. tostring(detail or ""))
    end
    io.stdout:flush()
end

local ROOT = os.tmpname()
os.remove(ROOT)
os.execute("mkdir -p '" .. ROOT .. "/cache/Storefront' '" .. ROOT .. "/settings'")

local store = {}
local scheduled = nil
local noop = function() end
package.loaded["logger"] = { dbg = noop, info = noop, warn = noop, err = noop }
package.loaded["storefront_logger"] = { dbg = noop, info = noop, warn = noop, err = noop, action = noop }
package.loaded["datastorage"] = {
    getSettingsDir = function() return ROOT .. "/settings" end,
    getDataDir = function() return ROOT end,
}
package.loaded["luasettings"] = {
    open = function()
        return {
            readSetting = function(_, k) return store[k] end,
            saveSetting = function(_, k, v) store[k] = v end,
            delSetting = function(_, k) store[k] = nil end,
            flush = noop,
        }
    end,
}
package.loaded["device"] = { isKindle = function() return false end }
package.loaded["util"] = { makePath = function(p) os.execute("mkdir -p '" .. p .. "'") return true end }
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) scheduled = fn end,
    unschedule = function(_, fn) if scheduled == fn then scheduled = nil end end,
    show = noop, close = noop, nextTick = noop,
}
package.loaded["storefront_net_github"] = { isDirectApiEnabled = function() return false end }

local ffi = require("ffi")
pcall(ffi.cdef, "int usleep(unsigned int);")
pcall(ffi.cdef, "int raise(int);")
local json = require("json")
local ffiutil = require("ffi/util")
local Utils = require("storefront_utils")
Utils.isLowMemory = function() return false, 200000, 500000 end
local CatalogClient = require("storefront_net_catalog")

CatalogClient.getBundledCatalogPath = function() return nil end

local CACHE = ROOT .. "/cache/"
local FINAL = {
    plugins = CACHE .. "Storefront/storefront_plugins.json",
    patches = CACHE .. "Storefront/storefront_patches.json",
    fonts = CACHE .. "Storefront/storefront_fonts.json",
    ss = CACHE .. "storefront_screensavers_catalog.json",
    rb = CACHE .. "storefront_readerbackdrop_catalog.json",
    col = CACHE .. "storefront_collections_catalog.json",
}
local CALLS = ROOT .. "/calls"

local function read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end
local function write(path, content, mode)
    local f = assert(io.open(path, mode or "wb"))
    f:write(content)
    f:close()
end

local plugins = {}
for i = 1, 120 do
    plugins[i] = { id = i, name = "p" .. i, full_name = "u/p" .. i, owner = "u" }
end
local BODY = {
    fonts = json.encode({ fonts = { { id = 1, name = "f", font_family = "F", font_file = "f.ttf" } } }),
    main = json.encode({ plugins = plugins, patches = { { id = 900, name = "patch", full_name = "u/patch" } } }),
    ss = '[{"id":"cat"},{"id":"rb-1"}]',
    ss_plain = '[{"id":"cat"}]',
    rb = '[{"id":"rb-1"}]',
    col = '{"collections":[{"id":"c"}]}',
}
local SETTERS = {
    fonts = "setStoredFontsCatalogEtag", main = "setStoredEtag", ss = "setStoredScreensaverEtag",
    rb = "setStoredReaderBackdropEtag", col = "setStoredCollectionsEtag",
}
local FETCHERS = {
    fonts = "fetchFontsCatalogToFile", main = "fetchCatalogToFile", ss = "fetchScreensaverCatalogToFile",
    rb = "fetchReaderBackdropCatalogToFile", col = "fetchCollectionsCatalogToFile",
    fp = "fetchFontPreviewsBundleToFile",
}

-- plan[name] is a body to serve, "not_modified", "err", or a function(dest) run in the child
local plan = {}
for name, fn_name in pairs(FETCHERS) do
    CatalogClient[fn_name] = function(a, b)
        local dest = (name == "main") and b or a
        write(CALLS, name .. "\n", "ab")
        local step = plan[name]
        if type(step) == "function" then return step(dest) end
        if step == "err" then return false, "offline" end
        if step == "not_modified" then return true, "not_modified" end
        write(dest, step)
        CatalogClient[SETTERS[name]]("etag-" .. name)
        return true, "updated"
    end
end

local result
local function start(new_plan, background, opts)
    plan = new_plan
    result = nil
    os.remove(CALLS)
    CatalogClient.fetchAndUpdateCacheAsync(nil, function(ok, status)
        result = { ok = ok, status = status }
    end, background, opts)
end
local function finish()
    for _ = 1, 500 do
        if result then return end
        local fn = scheduled
        scheduled = nil
        if fn then fn() end
        if not result then ffi.C.usleep(20000) end
    end
end
local function reset()
    for k in pairs(store) do store[k] = nil end
    for _, p in pairs(FINAL) do os.remove(p) end
    CatalogClient.invalidateFontStatusCache()
end
local function leftovers()
    local p = io.popen("ls '" .. CACHE .. "Storefront' | grep '\\.tmp$'")
    local out = p:read("*a")
    p:close()
    return out
end
local function called(name)
    return (read(CALLS) or ""):find(name .. "\n", 1, true) ~= nil
end
local function good()
    return { fonts = BODY.fonts, main = BODY.main, ss = BODY.ss, rb = BODY.rb, col = BODY.col, fp = "err" }
end

-- 1. Automatic refresh that succeeds
do
    reset()
    store["catalog_auto_refresh_wait_until"] = os.time() - 10
    start(good(), true)
    finish()
    check("automatic refresh succeeds", result and result.ok and result.status == "updated", result and result.status)
    check("every catalog is in place", read(FINAL.plugins) and read(FINAL.patches) and read(FINAL.fonts) and read(FINAL.ss) and read(FINAL.col))
    check("ReaderBackdrop is not downloaded when the unified catalog has it", not called("rb") and not read(FINAL.rb))
    check("font previews are left for the Fonts tab", not called("fp") and CatalogClient.needsFontPreviews())
    check("ETags are saved", store["catalog_etag"] == "etag-main" and CatalogClient.getStoredCollectionsEtag() == "etag-col")
    check("no staging files are left", leftovers() == "", leftovers())
    check("success ends the crash wait", store["catalog_auto_refresh_wait_until"] == nil)
end

-- 2. Font previews are fetched when asked for, and in a manual refresh
do
    start(good(), true, { font_previews = true })
    finish()
    check("Fonts tab refresh fetches previews", called("fp"))
    start(good(), false)
    finish()
    check("manual refresh fetches previews", called("fp"))
end

-- 3. ReaderBackdrop is still fetched when the screensaver catalog lacks it
do
    reset()
    local p = good()
    p.ss = BODY.ss_plain
    start(p, true)
    finish()
    check("ReaderBackdrop is fetched for a plain catalog", called("rb") and read(FINAL.rb) == BODY.rb)
end

-- 4. The child is killed halfway through a download
do
    reset()
    write(FINAL.col, "old collections")
    local p = good()
    p.col = function(dest)
        write(dest, '{"collections":[')
        CatalogClient.setStoredCollectionsEtag("etag-col")
        ffi.C.raise(9)
    end
    start(p, true)
    finish()
    check("a killed child is reported as a failure", result and result.ok == false, result and result.status)
    check("catalogs finished before the kill are kept", read(FINAL.plugins) and read(FINAL.fonts) and read(FINAL.ss) == BODY.ss)
    check("the cached copy of the unfinished catalog is untouched", read(FINAL.col) == "old collections")
    check("finished catalogs keep their ETag", store["catalog_etag"] == "etag-main")
    check("the unfinished catalog gets no ETag", CatalogClient.getStoredCollectionsEtag() == nil)
    check("a killed child leaves no staging files", leftovers() == "", leftovers())
end

-- 5. The refresh is stopped, as the Conductor does when memory runs low
do
    reset()
    local p = good()
    local reached = ROOT .. "/reached"
    p.ss = function(dest)
        write(dest, '[{"id":"ca')
        write(reached, "1")
        ffi.C.usleep(900000)
        ffi.C.usleep(900000)
        ffi.C.usleep(900000)
        return false, "never"
    end
    start(p, true)
    for _ = 1, 200 do
        if read(reached) then break end
        ffi.C.usleep(10000)
    end
    local pid = CatalogClient._async_pid
    CatalogClient.cancelCatalogFetch()
    check("stopping ends the child", pid and ffiutil.isSubProcessDone(pid) and not CatalogClient.isAsyncFetchInProgress())
    check("stopping keeps finished catalogs", read(FINAL.plugins) ~= nil and store["catalog_etag"] == "etag-main")
    check("stopping drops the partial catalog", read(FINAL.ss) == nil and leftovers() == "", leftovers())
    check("stopping is silent", result == nil and scheduled == nil)
end

-- 6. A catalog that can't be decoded must not save its ETag, or it would never be fetched again
do
    reset()
    local p = good()
    p.ss = "<html>not json"
    p.rb = "err"
    start(p, true)
    finish()
    check("a broken catalog doesn't stop the others", result and result.ok and read(FINAL.col) == BODY.col)
    check("a broken catalog gets no ETag", CatalogClient.getStoredScreensaverEtag() == nil and read(FINAL.ss) == nil)
end

-- 7. Everything fails while a unified catalog is cached: skipped steps must not count as success
do
    reset()
    write(FINAL.ss, BODY.ss)
    write(FINAL.plugins, json.encode({ fetched_at = 5, repos = { { repo_id = 1, name = "p", full_name = "u/p" } } }))
    require("storefront_cache").invalidate()
    local cached_plugins = read(FINAL.plugins)
    start({ fonts = "err", main = "err", ss = "err", rb = "err", col = "err", fp = "err" }, true)
    finish()
    check("an offline refresh is a failure", result and result.ok == false, result and result.status)
    check("an offline refresh keeps the cache", read(FINAL.ss) == BODY.ss and read(FINAL.plugins) == cached_plugins)
end

-- 8. Nothing changed on the server
do
    start({ fonts = "not_modified", main = "not_modified", ss = "not_modified", rb = "err", col = "not_modified", fp = "err" }, true)
    finish()
    check("an unchanged refresh reports not_modified", result and result.ok and result.status == "not_modified", result and result.status)
    check("an unchanged unified catalog also skips ReaderBackdrop", not called("rb"))
end

-- 9. The wait after KOReader died during an automatic refresh
do
    reset()
    check("no wait without a report", not CatalogClient.noteInterruptedSession(nil) and not CatalogClient.isWaitingAfterCrash())
    CatalogClient.noteInterruptedSession({ jobs = { "xray:scan" }, children = { "storefront" } })
    check("another job's crash starts no wait", not CatalogClient.isWaitingAfterCrash())
    CatalogClient.noteInterruptedSession({ jobs = { "storefront:browser_catalog_sync" }, children = {} })
    check("a crash during a refresh starts the wait", CatalogClient.isWaitingAfterCrash())

    start(good(), true)
    check("automatic refresh is skipped during the wait", result and not result.ok and result.status == "waiting_after_crash" and not called("main"))
    start(good(), false)
    finish()
    check("manual refresh works during the wait and ends it", result and result.ok and not CatalogClient.isWaitingAfterCrash())

    store["catalog_auto_refresh_wait_until"] = os.time() - 1
    check("the wait expires", not CatalogClient.isWaitingAfterCrash())
    store["catalog_auto_refresh_wait_until"] = os.time() + 90 * 24 * 3600
    check("a clock moved back can't extend the wait", not CatalogClient.isWaitingAfterCrash())
end

-- 10. The unified check finds an id split across two read chunks
do
    local path = ROOT .. "/split.json"
    write(path, string.rep(" ", 65536 - 5) .. '"id": "rb-1"')
    check("ReaderBackdrop id is found across chunks", CatalogClient.fileIncludesReaderBackdrop(path))
    write(path, '[{"id":"orb-1"}]')
    check("similar ids don't match", not CatalogClient.fileIncludesReaderBackdrop(path))
end

os.execute("rm -rf '" .. ROOT .. "'")
print(string.format("Catalog refresh failures: %d", failures))
if failures > 0 then os.exit(1) end
