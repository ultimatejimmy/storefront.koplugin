-- tests/storefront_token_scope_test.lua
-- The GitHub token is only ever sent to api.github.com, including across redirects.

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

print("=== Running Storefront Token Scope Test Suite ===")

local requests, responses
local function fakeRequest(req)
    table.insert(requests, { url = req.url, auth = req.headers.Authorization, redirect = req.redirect })
    local response = table.remove(responses, 1) or { code = 200, body = "{}" }
    if response.body then req.sink(response.body) end
    return 1, response.code, response.headers or {}
end

-- Load a private copy of the client so earlier mocks don't get in the way.
local saved_client = package.loaded["storefront_net_github"]
local saved_https, saved_http = package.loaded["ssl.https"], package.loaded["socket.http"]
local saved_luasettings = package.loaded["luasettings"]
package.loaded["storefront_net_github"] = nil
-- In-memory settings, so the test token never reaches other suites.
package.loaded["luasettings"] = {
    open = function()
        local data = {}
        return {
            readSetting = function(_, k) return data[k] end,
            saveSetting = function(_, k, v) data[k] = v end,
            delSetting = function(_, k) data[k] = nil end,
            flush = function() end,
        }
    end,
}
package.loaded["ssl.https"] = { request = fakeRequest }
package.loaded["socket.http"] = { request = fakeRequest }

local ran, run_err = pcall(function()
    local GitHub = require("storefront_net_github")
    GitHub.setToken("test-token")

    local function call(queued)
        requests, responses = {}, queued
        return GitHub.searchRepositories({ q = "x" })
    end

    call({ { code = 200, body = "{}" } })
    check("API request carries the token", requests[1] and requests[1].auth == "token test-token")
    check("automatic redirects are off", requests[1] and requests[1].redirect == false)

    call({ { code = 302, headers = { location = "https://codeload.github.com/x" } } })
    check("redirect is followed", requests[2] and requests[2].url == "https://codeload.github.com/x")
    check("token is not sent to another host", requests[2] and requests[2].auth == nil)

    call({ { code = 301, headers = { location = "https://api.github.com/repositories/1" } } })
    check("token is kept on a redirect within the API", requests[2] and requests[2].auth == "token test-token")

    call({ { code = 302, headers = { location = "https://api.github.com.evil.example/x" } } })
    check("look-alike host gets no token", requests[2] and requests[2].auth == nil)

    call({ { code = 302, headers = { location = "http://api.github.com/x" } } })
    check("redirect to plain http is not followed", #requests == 1)
end)

package.loaded["storefront_net_github"] = saved_client
package.loaded["luasettings"] = saved_luasettings
package.loaded["ssl.https"], package.loaded["socket.http"] = saved_https, saved_http
check("token scope tests ran" .. (ran and "" or (": " .. tostring(run_err))), ran)

if failures > 0 then error(failures .. " token scope test(s) failed") end
print("All token scope tests passed")
