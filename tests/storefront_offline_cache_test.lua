-- Cache fallback must preserve every populated category and fill only gaps.
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. package.path
local scenario = assert(os.getenv("CACHE_SCENARIO"), "CACHE_SCENARIO environment variable required")
assert(scenario == "plugin-only" or scenario == "patch-only"
    or scenario == "complete" or scenario == "empty"
    or scenario == "worker-inspection" or scenario == "direct-plugin-only"
    or scenario == "no-bundled-patches",
    "unknown cache scenario")
local ok_json, json = pcall(require, "libs/libkoreader-dkjson")
if not ok_json or not json then
    ok_json, json = pcall(require, "dkjson")
end
assert(ok_json and json, "JSON implementation required")
local cache_root = "/tmp/storefront-cache-test-" .. scenario
assert(os.execute("rm -rf " .. cache_root) == 0)
assert(os.execute("mkdir -p " .. cache_root .. "/cache/Storefront") == 0)
require("spec_helper")


package.loaded["json"] = json
package.loaded["dkjson"] = json
package.loaded["libs/libkoreader-dkjson"] = json
package.loaded["datastorage"] = {
    getDataDir = function() return cache_root end,
    getSettingsDir = function() return cache_root end,
}
package.loaded["ffi/util"] = {
    joinPath = function(...) return table.concat({ ... }, "/") end,
    realpath = function(path) return path end,
}
package.loaded["logger"] = {
    info = function() end,
    warn = function() end,
    err = function() end,
    dbg = function() end,
}
package.loaded["util"] = {
    makePath = function(path)
        return os.execute("mkdir -p " .. path) == 0
    end,
}
package.loaded["storefront_utils"] = {
    writeFileAtomic = function(path, content)
        local file = io.open(path, "wb")
        if not file then return false, "open failed" end
        file:write(content)
        file:close()
        return true
    end,
    writeFileChecked = function(path, content)
        local file = io.open(path, "wb")
        if not file then return false, "open failed" end
        file:write(content)
        file:close()
        return true
    end,
}
package.loaded["storefront_logger"] = {
    info = function() end,
    warn = function() end,
    err = function() end,
}
package.loaded["storefront_settings"] = {
    saveSetting = function() end,
    readSetting = function() return nil end,
    flush = function() end,
}

local failures = 0
local function check(label, condition, detail)
    if condition then
        print("PASS", label)
    else
        failures = failures + 1
        print("FAIL", label, detail or "")
    end
end

local function writeCache(kind, repos)
    local path = cache_root .. "/cache/Storefront/storefront_" .. kind .. ".json"
    local file = assert(io.open(path, "wb"))
    file:write(json.encode({ fetched_at = 1, generated_timestamp = 1, repos = repos }))
    file:close()
end

local function readRepos(kind)
    local path = cache_root .. "/cache/Storefront/storefront_" .. kind .. ".json"
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = json.decode(file:read("*all"))
    file:close()
    return data and data.repos
end

local bundled_path = cache_root .. "/bundle.json"
do
    local file = assert(io.open(bundled_path, "wb"))
    file:write(json.encode({
        plugins = { { id = 9001, name = "bundled-plugin", full_name = "bundle/plugin", owner = { login = "bundle" } } },
        patches = { { id = 9002, name = "bundled-patch", full_name = "bundle/patch", owner = { login = "bundle" } } },
        fonts = { { id = 9003, name = "bundled-font", font_family = "Bundled Font", font_file = "bundled.ttf" } },
    }))
    file:close()
end

local bundled_reads = 0
local Cache = require("storefront_cache")
local CatalogClient = require("storefront_net_catalog")
CatalogClient.getBundledCatalogPath = function()
    bundled_reads = bundled_reads + 1
    return bundled_path
end

local original_plugins = { { repo_id = 101, name = "keep-plugin" } }
local original_patches = { { repo_id = 202, name = "keep-patch" } }
local original_fonts = { { repo_id = 303, name = "keep-font" } }

if scenario == "plugin-only" then
    writeCache("plugins", original_plugins)
elseif scenario == "patch-only" then
    writeCache("patches", original_patches)
elseif scenario == "complete" then
    writeCache("plugins", original_plugins)
    writeCache("patches", original_patches)
    writeCache("fonts", original_fonts)
elseif scenario == "empty" then
elseif scenario == "no-bundled-patches" then
    writeCache("plugins", original_plugins)
    writeCache("fonts", original_fonts)
    -- Mirrors the shipped catalog.json, which declares zero patches in its stats
    local file = assert(io.open(bundled_path, "wb"))
    file:write('{"version":1,"stats":{"total_plugins":1,"total_patches":0,"total_fonts":1},"plugins":[{"id":9001,"name":"bundled-plugin"}],"fonts":[{"id":9003,"name":"bundled-font"}]}')
    file:close()
elseif scenario == "worker-inspection" or scenario == "direct-plugin-only" then
    writeCache("plugins", original_plugins)
else
    error("unknown scenario: " .. tostring(scenario))
end

if scenario == "no-bundled-patches" then
    local decodes = 0
    local real_decode = json.decode
    json.decode = function(text, ...)
        if type(text) == "string" and text:find('"total_patches"', 1, true) then decodes = decodes + 1 end
        return real_decode(text, ...)
    end
    local ok, _, changed = CatalogClient.loadBundledCatalog()
    check("Re-seed with nothing to add succeeds without changes",
        ok == true and changed == false, string.format("ok=%s changed=%s", tostring(ok), tostring(changed)))
    check("Re-seed with nothing to add never decodes the bundled catalog",
        decodes == 0, string.format("decodes=%d", decodes))
    check("Re-seed with nothing to add writes no patch file", readRepos("patches") == nil)

    os.remove(cache_root .. "/cache/Storefront/storefront_plugins.json")
    Cache.purgeMem()
    local _, _, first = CatalogClient.loadBundledCatalog()
    local _, _, second = CatalogClient.loadBundledCatalog()
    check("Empty plugin cache is re-seeded exactly once",
        first == true and second == false, string.format("first=%s second=%s", tostring(first), tostring(second)))
elseif scenario == "worker-inspection" then
    local count = nil
    if type(Cache.peekCount) == "function" then
        count = Cache.peekCount("plugin")
    end
    check("Worker cache inspection reads the populated category without init",
        count == 1, string.format("peek=%s", tostring(count)))
    check("Worker cache inspection never invokes bundled seeding",
        bundled_reads == 0, string.format("bundled_reads=%d", bundled_reads))
    local plugins = readRepos("plugins")
    check("Worker inspection leaves the populated file untouched",
        plugins and #plugins == 1 and plugins[1].repo_id == 101,
        string.format("repos=%s", tostring(plugins and #plugins)))
elseif scenario == "direct-plugin-only" then
    local ok = CatalogClient.loadBundledCatalog()
    check("Direct bundled seed completes", ok == true, tostring(ok))
    local plugins = readRepos("plugins")
    local patches = readRepos("patches")
    local fonts = readRepos("fonts")
    check("Direct bundled seed keeps populated plugins",
        plugins and #plugins == 1 and plugins[1].repo_id == 101,
        string.format("plugin=%s", tostring(plugins and plugins[1] and plugins[1].repo_id)))
    check("Direct bundled seed fills missing patches",
        patches and #patches == 1 and patches[1].repo_id == 9002,
        string.format("patch=%s", tostring(patches and patches[1] and patches[1].repo_id)))
    check("Direct bundled seed fills missing fonts",
        fonts and #fonts == 1 and fonts[1].repo_id == 9003,
        string.format("font=%s", tostring(fonts and fonts[1] and fonts[1].repo_id)))
else
    Cache.init()
    local plugins = readRepos("plugins")
    local patches = readRepos("patches")
    local fonts = readRepos("fonts")

    if scenario == "plugin-only" then
        check("Plugin-only cache keeps plugin data",
            plugins and plugins[1] and plugins[1].repo_id == 101,
            string.format("plugin=%s", tostring(plugins and plugins[1] and plugins[1].repo_id)))
        check("Plugin-only cache fills missing patch data",
            patches and patches[1] and patches[1].repo_id == 9002,
            string.format("patch=%s", tostring(patches and patches[1] and patches[1].repo_id)))
        check("Plugin-only cache fills missing font data",
            fonts and fonts[1] and fonts[1].repo_id == 9003,
            string.format("font=%s", tostring(fonts and fonts[1] and fonts[1].repo_id)))
    elseif scenario == "patch-only" then
        check("Patch-only cache fills missing plugin data",
            plugins and plugins[1] and plugins[1].repo_id == 9001,
            string.format("plugin=%s", tostring(plugins and plugins[1] and plugins[1].repo_id)))
        check("Patch-only cache keeps patch data",
            patches and patches[1] and patches[1].repo_id == 202,
            string.format("patch=%s", tostring(patches and patches[1] and patches[1].repo_id)))
        check("Patch-only cache fills missing font data",
            fonts and fonts[1] and fonts[1].repo_id == 9003,
            string.format("font=%s", tostring(fonts and fonts[1] and fonts[1].repo_id)))
    elseif scenario == "complete" then
        check("Complete cache keeps plugin data",
            plugins and #plugins == 1 and plugins[1].repo_id == 101,
            string.format("plugin=%s", tostring(plugins and plugins[1] and plugins[1].repo_id)))
        check("Complete cache keeps patch data",
            patches and #patches == 1 and patches[1].repo_id == 202,
            string.format("patch=%s", tostring(patches and patches[1] and patches[1].repo_id)))
        check("Complete cache keeps font data",
            fonts and #fonts == 1 and fonts[1].repo_id == 303,
            string.format("font=%s", tostring(fonts and fonts[1] and fonts[1].repo_id)))
        check("Complete cache does not read bundled catalog",
            bundled_reads == 0, string.format("bundled_reads=%d", bundled_reads))
        local ok, _, changed = CatalogClient.loadBundledCatalog()
        check("Complete cache re-seed is a no-op",
            ok == true and changed == false and bundled_reads == 0,
            string.format("changed=%s reads=%d", tostring(changed), bundled_reads))
    elseif scenario == "empty" then
        check("Empty cache seeds plugins",
            plugins and plugins[1] and plugins[1].repo_id == 9001,
            string.format("plugin=%s", tostring(plugins and plugins[1] and plugins[1].repo_id)))
        check("Empty cache seeds patches",
            patches and patches[1] and patches[1].repo_id == 9002,
            string.format("patch=%s", tostring(patches and patches[1] and patches[1].repo_id)))
        check("Empty cache seeds fonts",
            fonts and fonts[1] and fonts[1].repo_id == 9003,
            string.format("font=%s", tostring(fonts and fonts[1] and fonts[1].repo_id)))
    end
end

print(string.format("Cache scenario %s failures: %d", scenario, failures))
if failures > 0 then os.exit(1) end
