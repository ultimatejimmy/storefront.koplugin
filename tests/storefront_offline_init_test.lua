-- Verify Storefront's delayed background catalog callback never performs DNS on the UI thread.
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. package.path

local scenario = assert(os.getenv("INIT_SCENARIO"), "INIT_SCENARIO required")
assert(scenario == "wifi-off" or scenario == "connected-no-wan", "unknown INIT_SCENARIO")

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

local NetworkMgr = package.loaded["ui/network/manager"]
local UIManager = package.loaded["ui/uimanager"]
local dns_probes = 0
local fetch_calls = 0
local saved_schedule = UIManager.scheduleIn
local init_callback = nil

NetworkMgr.isOnline = function()
    dns_probes = dns_probes + 1
    return false
end
NetworkMgr.isWifiOn = function() return scenario == "connected-no-wan" end
NetworkMgr.isConnected = NetworkMgr.isWifiOn

local CatalogClient = require("storefront_net_catalog")
local Cache = require("storefront_cache")
local Conductor = require("storefront_conductor")
local NotificationMgr = require("storefront_notification_mgr")

CatalogClient.fetchAndUpdateCacheAsync = function()
    fetch_calls = fetch_calls + 1
end
Cache.countRepos = function() return 1 end
Cache.getLastFetched = function() return 0 end
Conductor.requestSlot = function(task)
    if task and type(task.run) == "function" then task.run() end
end
NotificationMgr.isEnabled = function() return true end
NotificationMgr.getFrequencySeconds = function() return 86400 end
NotificationMgr.getLastChecked = function() return 0 end

UIManager.scheduleIn = function(_, delay, callback)
    if delay == 60 then
        init_callback = callback
    end
end

local Storefront = require("main")
Storefront:init()
assert(init_callback ~= nil, "Storefront did not schedule its init catalog callback")
UIManager.scheduleIn = saved_schedule

init_callback()
if scenario == "wifi-off" then
    check("Wi-Fi-off init callback skips background work without DNS",
        dns_probes == 0 and fetch_calls == 0,
        string.format("dns=%d fetch=%d", dns_probes, fetch_calls))
else
    check("Connected-no-WAN init callback starts async work without DNS",
        dns_probes == 0 and fetch_calls == 1,
        string.format("dns=%d fetch=%d", dns_probes, fetch_calls))
end

print(string.format("Init %s failures: %d", scenario, failures))
if failures > 0 then os.exit(1) end
