-- tests/storefront_mirror_test.lua
-- Tests the optional GitHub download mirror: URL rules, settings, and the
-- retry-through-mirror fallback in the installer's downloadToFile().

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local Mirror = require("storefront_mirror")
local StorefrontSettings = require("storefront_settings")

local function run()
    print("==================================================")
    print("  RUNNING STOREFRONT DOWNLOAD MIRROR TEST SUITE   ")
    print("==================================================")

    local passed = 0
    local failed = 0

    local function assertTest(condition, name, msg)
        if condition then
            passed = passed + 1
            print(" [PASS] " .. name)
        else
            failed = failed + 1
            print(" [FAIL] " .. name .. (msg and (" - " .. tostring(msg)) or ""))
        end
    end

    local RELEASE_URL = "https://github.com/owner/demo.koplugin/releases/download/v1.0.0/demo.koplugin.zip"
    local PREFIX = "https://mirror.example/"

    print("\n--- Prefix normalization ---")
    assertTest(Mirror.normalizePrefix("https://mirror.example") == PREFIX, "Adds a trailing slash")
    assertTest(Mirror.normalizePrefix("  https://mirror.example/  ") == PREFIX, "Trims whitespace")
    assertTest(Mirror.normalizePrefix("http://10.0.0.2:8080/gh") == "http://10.0.0.2:8080/gh/", "Keeps port and path")
    assertTest(Mirror.normalizePrefix("mirror.example") == nil, "Rejects a prefix without a scheme")
    assertTest(Mirror.normalizePrefix("https://mirror .example/") == nil, "Rejects embedded whitespace")
    assertTest(Mirror.normalizePrefix("") == nil and Mirror.normalizePrefix(nil) == nil, "Empty input means no mirror")

    print("\n--- Which URLs can be mirrored ---")
    assertTest(Mirror.isMirrorable(RELEASE_URL), "Release asset on github.com")
    assertTest(Mirror.isMirrorable("https://github.com/o/r/archive/refs/heads/main.zip"), "Branch archive")
    assertTest(Mirror.isMirrorable("https://raw.githubusercontent.com/o/r/main/patch.lua"), "Raw file")
    assertTest(Mirror.isMirrorable("https://codeload.github.com/o/r/zip/refs/heads/main"), "codeload archive")
    assertTest(not Mirror.isMirrorable("https://api.github.com/repos/o/r/zipball"), "API zipball is left alone")
    assertTest(not Mirror.isMirrorable("https://example.com/file.zip"), "Other hosts are left alone")
    assertTest(not Mirror.isMirrorable("https://github.com.evil.example/x.zip"), "Look-alike host is left alone")
    assertTest(not Mirror.isMirrorable(nil), "nil URL")

    print("\n--- Which errors are retried ---")
    assertTest(Mirror.isRetryableError("timeout"), "Timeout is retried")
    assertTest(Mirror.isRetryableError("connection refused"), "Connection error is retried")
    assertTest(Mirror.isRetryableError("HTTP/1.1 503 Service Unavailable"), "5xx is retried")
    assertTest(not Mirror.isRetryableError("HTTP/1.1 404 Not Found"), "404 is not retried")
    assertTest(not Mirror.isRetryableError("HTTP 403"), "403 is not retried")

    print("\n--- Fallback URL ---")
    StorefrontSettings:saveSetting(Mirror.SETTING_KEY, nil)
    assertTest(Mirror.getPrefix() == nil, "No mirror configured by default")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, "timeout") == nil, "No fallback without a configured mirror")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, "timeout", PREFIX) == PREFIX .. RELEASE_URL, "Prefix is prepended to the full URL")
    assertTest(Mirror.fallbackUrl(PREFIX .. RELEASE_URL, "timeout", PREFIX) == nil, "Already mirrored URL is not mirrored again")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, "HTTP/1.1 404 Not Found", PREFIX) == nil, "No fallback for 404")
    assertTest(Mirror.fallbackUrl("https://example.com/a.zip", "timeout", PREFIX) == nil, "No fallback for other hosts")

    print("\n--- Settings ---")
    assertTest(Mirror.setPrefix("not a url") == false, "Invalid prefix is rejected")
    assertTest(Mirror.getPrefix() == nil, "Rejected prefix is not stored")
    assertTest(Mirror.setPrefix("https://mirror.example") == true, "Valid prefix is accepted")
    assertTest(Mirror.getPrefix() == PREFIX, "Stored prefix is normalized", tostring(Mirror.getPrefix()))
    assertTest(Mirror.getDisplayName() == "mirror.example", "Display name is the host")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, "timeout") == PREFIX .. RELEASE_URL, "Configured mirror is used")
    assertTest(Mirror.setPrefix("") == true and Mirror.getPrefix() == nil, "Empty value clears the mirror")

    print("\n--- Installer: retry through the mirror ---")
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local orig_request, orig_skip, orig_sink = http.request, socket.skip, socketutil.file_sink
    socket.skip = function(n, ...) return select(n + 1, ...) end
    socketutil.file_sink = function(file)
        return function(chunk)
            if chunk then file:write(chunk) end
            return 1
        end
    end
    -- LuaSocket is not installed in every test environment; the installer only
    -- needs these modules to load.
    local stubbed = {}
    for _, name in ipairs({ "socket.url", "ssl", "mime" }) do
        if not package.loaded[name] and not pcall(require, name) then
            table.insert(stubbed, name)
            package.loaded[name] = {
                escape = function(value) return value end,
                unescape = function(value) return value end,
                parse = function() return {} end,
            }
        end
    end
    -- A failed require earlier in the same process leaves a sentinel behind.
    for _, name in ipairs({ "storefront_net_github", "storefront_installer" }) do
        if package.loaded[name] ~= nil and type(package.loaded[name]) ~= "table" then
            package.loaded[name] = nil
        end
    end
    local Installer = require("storefront_installer")
    local target = os.tmpname()
    local requested

    local function serve(direct_result)
        requested = {}
        http.request = function(req)
            table.insert(requested, req.url)
            if req.url:sub(1, #PREFIX) == PREFIX then
                req.sink("mirror-bytes")
                return 1, 200, {}, "HTTP/1.1 200 OK"
            end
            if direct_result == "ok" then
                req.sink("direct-bytes")
                return 1, 200, {}, "HTTP/1.1 200 OK"
            elseif direct_result == "404" then
                return 1, 404, {}, "HTTP/1.1 404 Not Found"
            end
            return nil, "timeout"
        end
    end
    local function readTarget()
        local f = io.open(target, "rb")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        return data
    end

    Mirror.setPrefix("")
    serve("timeout")
    local ok, err = Installer.downloadToFile(RELEASE_URL, target)
    assertTest(ok == false and #requested == 1, "Without a mirror a timeout fails after one request", tostring(err))

    Mirror.setPrefix(PREFIX)
    serve("ok")
    ok = Installer.downloadToFile(RELEASE_URL, target)
    assertTest(ok == true and #requested == 1 and readTarget() == "direct-bytes", "Direct download is used when it works")

    serve("timeout")
    ok, err = Installer.downloadToFile(RELEASE_URL, target)
    assertTest(ok == true, "Timeout falls back to the mirror", tostring(err))
    assertTest(#requested == 2 and requested[2] == PREFIX .. RELEASE_URL, "Mirror request uses prefix + original URL", tostring(requested[2]))
    assertTest(readTarget() == "mirror-bytes", "Mirrored content is saved to the target file")

    serve("404")
    ok, err = Installer.downloadToFile(RELEASE_URL, target)
    assertTest(ok == false and #requested == 1, "404 from GitHub is not retried", tostring(err))

    serve("timeout")
    ok = Installer.downloadToFile("https://example.com/file.zip", target)
    assertTest(ok == false and #requested == 1, "Non-GitHub URL is never sent to the mirror")

    Mirror.setPrefix("")
    http.request, socket.skip, socketutil.file_sink = orig_request, orig_skip, orig_sink
    for _, name in ipairs(stubbed) do package.loaded[name] = nil end
    os.remove(target)
    os.remove(target .. ".tmp")

    print(string.format("\nDownload Mirror Tests Complete: %d Passed, %d Failed\n", passed, failed))
    if failed > 0 then error(string.format("%d download mirror test(s) failed", failed)) end
end

run()
