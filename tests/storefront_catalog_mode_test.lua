-- tests/storefront_catalog_mode_test.lua
-- A saved token no longer switches on Direct API mode, but people already in it stay.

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
end

print("=== Running Storefront Catalog Mode Test Suite ===")

local saved_client = package.loaded["storefront_net_github"]
local saved_luasettings = package.loaded["luasettings"]

--- Loads a fresh GitHub client over the given saved auth settings.
local function loadClient(data)
    package.loaded["storefront_net_github"] = nil
    package.loaded["luasettings"] = {
        open = function()
            return {
                readSetting = function(_, k) return data[k] end,
                saveSetting = function(_, k, v) data[k] = v end,
                delSetting = function(_, k) data[k] = nil end,
                flush = function() end,
            }
        end,
    }
    return require("storefront_net_github")
end

local ran, run_err = pcall(function()
    local data = { github_token = "t" }
    local GitHub = loadClient(data)
    check("existing token user stays in direct mode", GitHub.getCatalogMode() == "direct")
    check("and the choice is now saved", data.catalog_mode == "direct")

    data = {}
    GitHub = loadClient(data)
    check("no token means catalog mode", GitHub.getCatalogMode() == "static")
    check("nothing is saved for them", data.catalog_mode == nil)

    GitHub.setToken("new-token")
    check("adding a token later keeps catalog mode", GitHub.getCatalogMode() == "static")
    GitHub = loadClient(data)
    check("still catalog mode after a restart", GitHub.getCatalogMode() == "static")

    data = { github_token = "t", catalog_mode = "static" }
    GitHub = loadClient(data)
    check("an explicit catalog choice is respected", GitHub.getCatalogMode() == "static")
end)

package.loaded["storefront_net_github"] = saved_client
package.loaded["luasettings"] = saved_luasettings
check("catalog mode tests ran" .. (ran and "" or (": " .. tostring(run_err))), ran)

if failures > 0 then error(failures .. " catalog mode test(s) failed") end
print("All catalog mode tests passed")
