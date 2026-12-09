-- storefront_rb_catalog_fallback_test.lua
-- Issue #5095: the ReaderBackdrop catalog must try the github.io mirror first,
-- fall back to raw.githubusercontent.com, and only WARN once every URL failed.

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local failures = 0
local function check(label, condition)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label)
    end
    io.stdout:flush()
end

-- Recording loggers, installed before the module under test captures them
local plugin_log, koreader_log
local function resetLogs()
    plugin_log = { info = 0, warn = 0, err = 0 }
    koreader_log = { info = 0, warn = 0, err = 0 }
end
resetLogs()

package.loaded["logger"] = {
    dbg = function() end,
    info = function() koreader_log.info = koreader_log.info + 1 end,
    warn = function() koreader_log.warn = koreader_log.warn + 1 end,
    err = function() koreader_log.err = koreader_log.err + 1 end,
}
package.loaded["storefront_logger"] = {
    dbg = function() end,
    info = function() plugin_log.info = plugin_log.info + 1 end,
    warn = function() plugin_log.warn = plugin_log.warn + 1 end,
    err = function() plugin_log.err = plugin_log.err + 1 end,
}
package.loaded["socketutil"] = {
    FILE_BLOCK_TIMEOUT = 15,
    FILE_TOTAL_TIMEOUT = 30,
    total_timeout = -1,
    SINK_TIMEOUT_CODE = "sink timeout",
    set_timeout = function() end,
    reset_timeout = function() end,
    file_sink = function() return function() return 1 end end,
}

-- Fake network: map of url -> response ({ code = 200 } or { err = "..." })
local requests = {}
local responses = {}
local function fakeRequest(params)
    table.insert(requests, params.url)
    local r = responses[params.url]
    if not r then return nil, "no route", nil end
    if r.err then return nil, r.err, nil end
    return 1, r.code, r.headers or {}
end
package.loaded["socket.http"] = { request = fakeRequest }
package.loaded["ssl.https"] = { request = fakeRequest }

local CatalogClient = require("storefront_net_catalog")

local MIRROR = "https://ultimatejimmy.github.io/storefront-screensavers/readerbackdrop.lite.json"
local RAW = "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main/readerbackdrop.lite.json"
local IPV6_ERR = "Address family not supported by protocol"
local DEST = os.tmpname()

local function run(resp)
    requests = {}
    responses = resp
    resetLogs()
    local ok, status = CatalogClient.fetchReaderBackdropCatalogToFile(DEST)
    return ok, status
end

print("=== ReaderBackdrop catalog fallback tests ===")

-- Case 1: mirror works, raw is never contacted
do
    local ok, status = run({ [MIRROR] = { code = 200 } })
    check("mirror success: fetch succeeds", ok == true and status == "updated")
    check("mirror success: github.io is tried first", requests[1] == MIRROR)
    check("mirror success: raw is not contacted", #requests == 1)
    check("mirror success: no warnings", plugin_log.warn == 0 and koreader_log.warn == 0)
end

-- Case 2: mirror fails with the IPv6 error from the issue, raw succeeds
do
    local ok, status = run({ [MIRROR] = { err = IPV6_ERR }, [RAW] = { code = 200 } })
    check("fallback: fetch succeeds via raw", ok == true and status == "updated")
    check("fallback: order is github.io then raw", requests[1] == MIRROR and requests[#requests] == RAW)
    check("fallback: failed first attempt is not a WARN (plugin log)", plugin_log.warn == 0)
    check("fallback: failed first attempt is not a WARN (koreader log)", koreader_log.warn == 0)
    check("fallback: failed first attempt is still logged as info", plugin_log.info >= 1)
end

-- Case 3: every URL fails -> exactly one WARN, error is returned
do
    local ok, err = run({ [MIRROR] = { err = IPV6_ERR }, [RAW] = { err = IPV6_ERR } })
    check("all fail: returns false", ok == false)
    check("all fail: returns the last error", err == IPV6_ERR)
    check("all fail: exactly one WARN (plugin log)", plugin_log.warn == 1)
    check("all fail: exactly one WARN (koreader log)", koreader_log.warn == 1)
end

-- Case 4: HTTP error codes behave the same way
do
    local ok, err = run({ [MIRROR] = { code = 404 }, [RAW] = { code = 200 } })
    check("404 on mirror falls back to raw", ok == true and requests[#requests] == RAW)
    check("404 on mirror is not a WARN", plugin_log.warn == 0)
end

os.remove(DEST)

print("=== ReaderBackdrop catalog fallback summary ===")
print(string.format("Total Failures: %d", failures))
if failures > 0 then
    os.exit(1)
end
