-- storefront_disk_full_test.lua
-- A full disk must never leave a truncated catalog cache file in place.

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

local function readAll(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end
local function exists(path) return readAll(path) ~= nil end

-- Simulated full disk: writes only half the data and reports ENOSPC on flush,
-- the way a buffered write on a full filesystem behaves.
local real_open = io.open
local disk_full = false
io.open = function(path, mode)
    local handle, err = real_open(path, mode)
    if not (disk_full and handle and mode and mode:find("[wa]")) then
        return handle, err
    end
    local proxy = {}
    function proxy:write(s)
        handle:write(tostring(s):sub(1, math.floor(#tostring(s) / 2)))
        return self
    end
    function proxy:flush() return nil, "No space left on device" end
    function proxy:close() handle:close(); return true end
    function proxy:read(...) return handle:read(...) end
    function proxy:lines(...) return handle:lines(...) end
    return proxy
end

print("=== Running Storefront Disk-Full Write Safety Tests ===")

local Utils = require("storefront_utils")
local work_dir = "/tmp/storefront_disk_full_test"
os.execute("rm -rf " .. work_dir .. " && mkdir -p " .. work_dir)

-- ----------------------------------------------------
-- Test 1: writeFileAtomic keeps the previous file when the disk is full
-- ----------------------------------------------------
do
    local path = work_dir .. "/atomic.json"
    check("writeFileAtomic writes normally", Utils.writeFileAtomic(path, '{"version":1}') == true and readAll(path) == '{"version":1}')

    disk_full = true
    local ok, err = Utils.writeFileAtomic(path, '{"version":2,"padding":"' .. string.rep("x", 4096) .. '"}')
    disk_full = false
    check("writeFileAtomic reports a full disk", ok == false and tostring(err):find("No space") ~= nil)
    check("writeFileAtomic leaves the previous file untouched", readAll(path) == '{"version":1}')
    check("writeFileAtomic removes its partial temp file", not exists(path .. ".writing"))
end

-- ----------------------------------------------------
-- Test 2: writeFileChecked removes a partial file
-- ----------------------------------------------------
do
    local path = work_dir .. "/staging.json.tmp"
    disk_full = true
    local ok = Utils.writeFileChecked(path, string.rep("y", 8192))
    disk_full = false
    check("writeFileChecked reports a full disk", ok == false)
    check("writeFileChecked leaves no partial file to be swapped in", not exists(path))
end

-- ----------------------------------------------------
-- Test 3: the catalog cache survives a write on a full disk
-- ----------------------------------------------------
do
    local Cache = require("storefront_cache")
    local function repo(id)
        return { id = id, name = "plugin" .. id .. ".koplugin", full_name = "owner/plugin" .. id .. ".koplugin",
                 owner = { login = "owner" }, description = "test", stargazers_count = id }
    end
    local json = require("json")
    local cache_dir = require("datastorage"):getDataDir() .. "/cache/Storefront"
    -- spec_helper's lfs mock reports every path as a directory, so makePath never creates it
    os.execute("mkdir -p " .. cache_dir)
    local plugins_file = cache_dir .. "/storefront_plugins.json"
    if Cache.clear then pcall(Cache.clear) end
    Cache.storeRepos("plugin", { repo(1) }, 1000)
    local before = readAll(plugins_file)
    local ok_dec, decoded = pcall(json.decode, before or "")
    check("Cache writes a decodable plugins file", ok_dec and type(decoded) == "table" and decoded.fetched_at == 1000)

    disk_full = true
    local ok_store = pcall(Cache.storeRepos, "plugin", { repo(1), repo(2), repo(3) }, 2000)
    disk_full = false
    check("Cache.storeRepos does not raise on a full disk", ok_store)

    local after = readAll(plugins_file)
    local ok_dec2 = pcall(json.decode, after or "")
    check("Plugins file is untouched after a full-disk write", after == before)
    check("Plugins file still decodes on the next start", ok_dec2)
    check("No partial temp file is left behind", not exists(plugins_file .. ".writing"))
end

-- ----------------------------------------------------
-- Test 4: catalog subprocess staging never leaves a partial file
-- ----------------------------------------------------
do
    local ok_load, CatalogClient = pcall(require, "storefront_net_catalog")
    if ok_load and CatalogClient and CatalogClient.processFontsDataToStaging then
        local staging = work_dir .. "/storefront_fonts.json.tmp"
        local fonts = {}
        for i = 1, 50 do
            fonts[i] = { id = 900000 + i, name = "Font" .. i, font_family = "Font" .. i, font_file = "Font" .. i .. ".ttf",
                         owner = "owner", full_name = "owner/font" .. i, download_url = "https://example.invalid/f" .. i .. ".zip" }
        end
        disk_full = true
        local ok_stage = CatalogClient.processFontsDataToStaging(fonts, staging, 3000)
        disk_full = false
        check("Font staging reports failure on a full disk", not ok_stage)
        check("Font staging leaves no partial file to swap in", not exists(staging))

        local ok_good = CatalogClient.processFontsDataToStaging(fonts, staging, 3000)
        check("Font staging writes normally when there is space", ok_good and exists(staging))
    else
        print("SKIP\tstorefront_net_catalog could not be loaded: " .. tostring(CatalogClient))
    end
end

-- ----------------------------------------------------
-- Test 5: an incomplete cache waits for a running catalog fetch instead of
-- parsing the bundled catalog at the same time (both would peak together)
-- ----------------------------------------------------
do
    local ok_load, CatalogClient = pcall(require, "storefront_net_catalog")
    local Cache = require("storefront_cache")
    if ok_load and CatalogClient and CatalogClient.isRefreshing then
        local orig_refreshing = CatalogClient.isRefreshing
        local orig_seed = CatalogClient.loadBundledCatalog
        local seeds = 0
        CatalogClient.loadBundledCatalog = function(...) seeds = seeds + 1; return orig_seed(...) end

        local fetch_running = true
        CatalogClient.isRefreshing = function() return fetch_running end
        pcall(Cache.clear)
        Cache.invalidate()
        Cache.init()
        check("No bundled seeding while a catalog fetch is running", seeds == 0)
        Cache.init()
        check("Repeated cache use during the fetch does not seed either", seeds == 0)

        fetch_running = false -- the fetch ended without swapping in new files
        Cache.init()
        check("Seeding happens once the fetch has ended", seeds == 1)

        CatalogClient.isRefreshing = orig_refreshing
        CatalogClient.loadBundledCatalog = orig_seed
    else
        print("SKIP\tstorefront_net_catalog could not be loaded: " .. tostring(CatalogClient))
    end
end

io.open = real_open
os.execute("rm -rf " .. work_dir)

print("=== Storefront Disk-Full Tests Summary ===")
print(string.format("Total Failures: %d", failures))
if failures > 0 then
    os.exit(1)
end
