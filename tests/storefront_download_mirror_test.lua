-- tests/storefront_download_mirror_test.lua
-- Tests the optional GitHub download mirror: URL rules, settings, and the
-- verified retry-through-mirror fallback in the installer's downloadToFile().

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local Mirror = require("storefront_download_mirror")
local Verify = require("storefront_verify")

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
    assertTest(Mirror.normalizePrefix("https://10.0.0.2:8443/gh") == "https://10.0.0.2:8443/gh/", "Keeps port and path")
    assertTest(Mirror.normalizePrefix("http://10.0.0.2:8080/gh") == nil, "Rejects a plain http:// mirror")
    assertTest(Mirror.normalizePrefix("mirror.example") == nil, "Rejects a prefix without a scheme")
    assertTest(Mirror.normalizePrefix("https://mirror .example/") == nil, "Rejects embedded whitespace")
    assertTest(Mirror.normalizePrefix("https://mirror.example/?x=1") == nil, "Rejects a query string")
    assertTest(Mirror.normalizePrefix("") == nil and Mirror.normalizePrefix(nil) == nil, "Empty input means no mirror")

    print("\n--- Which URLs can be mirrored ---")
    assertTest(Mirror.isMirrorable(RELEASE_URL), "Release asset on github.com")
    assertTest(Mirror.isMirrorable("https://github.com/o/r/archive/refs/heads/main.zip"), "Branch archive")
    assertTest(Mirror.isMirrorable("https://raw.githubusercontent.com/o/r/main/patch.lua"), "Raw file")
    assertTest(Mirror.isMirrorable("https://codeload.github.com/o/r/zip/refs/heads/main"), "codeload archive")
    assertTest(Mirror.isMirrorable("https://gist.githubusercontent.com/u/id/raw/file.zip"), "Gist raw file")
    assertTest(not Mirror.isMirrorable("https://api.github.com/repos/o/r/zipball"), "API zipball is left alone")
    assertTest(not Mirror.isMirrorable("https://example.com/file.zip"), "Other hosts are left alone")
    assertTest(not Mirror.isMirrorable("https://github.com.evil.example/x.zip"), "Look-alike host is left alone")
    assertTest(not Mirror.isMirrorable("http://github.com/o/r/file.zip"), "Plain http GitHub URL is not mirrored")
    assertTest(not Mirror.isMirrorable(nil), "nil URL")

    print("\n--- Which errors are retried ---")
    assertTest(Mirror.isRetryable(0), "Connection errors are retried")
    assertTest(Mirror.isRetryable(503), "5xx is retried")
    assertTest(Mirror.isRetryable(nil), "Missing status is retried")
    assertTest(not Mirror.isRetryable(404), "404 is not retried")
    assertTest(not Mirror.isRetryable(403), "403 is not retried")
    assertTest(not Mirror.isRetryable(429), "429 is not retried")

    print("\n--- Fallback URL ---")
    Mirror.setPrefix("")
    assertTest(Mirror.getPrefix() == nil, "No mirror configured by default")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, 0) == nil, "No fallback without a configured mirror")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, 0, PREFIX) == PREFIX .. RELEASE_URL, "Prefix is prepended to the full URL")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, 0, PREFIX) == PREFIX .. RELEASE_URL, "Missing direct status still allows the mirror")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, 404, PREFIX) == nil, "No fallback for 404")
    assertTest(Mirror.fallbackUrl("https://example.com/a.zip", 0, PREFIX) == nil, "No fallback for other hosts")

    print("\n--- Settings ---")
    assertTest(Mirror.setPrefix("not a url") == false, "Invalid prefix is rejected")
    assertTest(Mirror.setPrefix("http://mirror.example/") == false, "http:// mirror is rejected")
    assertTest(Mirror.getPrefix() == nil, "Rejected prefix is not stored")
    assertTest(Mirror.setPrefix("https://mirror.example") == true, "Valid https prefix is accepted")
    assertTest(Mirror.getPrefix() == PREFIX, "Stored prefix is normalized", tostring(Mirror.getPrefix()))
    assertTest(Mirror.getDisplayName() == "mirror.example", "Display name is the host")
    assertTest(Mirror.fallbackUrl(RELEASE_URL, 0) == PREFIX .. RELEASE_URL, "Configured mirror is used")
    assertTest(Mirror.isAlwaysEnabled() == false, "Always-use is off by default")
    assertTest(Mirror.setAlwaysEnabled(true) == true and Mirror.isAlwaysEnabled() == true, "Always-use can be enabled")
    assertTest(Mirror.setPrefix("https://other.example/") == true and not Mirror.isAlwaysEnabled(), "Changing the mirror resets always-use")
    assertTest(Mirror.setPrefix("") == true and Mirror.getPrefix() == nil, "Empty value clears the mirror")

    print("\n--- Installer: verified retry through the mirror ---")
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local orig_request, orig_skip, orig_sink = http.request, socket.skip, socketutil.file_sink
    local Installer = require("storefront_installer")
    local sha2 = require("ffi/sha2")
    local GOOD_BYTES = "good-bytes"
    local GOOD_SHA = sha2.sha256(GOOD_BYTES)
    local expected = { kind = "sha256", value = GOOD_SHA }
    local target = os.tmpname()
    local requested = {}

    local function readTarget()
        local f = io.open(target, "rb")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        return data
    end
    local function writeTarget(data)
        local f = assert(io.open(target, "wb"))
        f:write(data)
        f:close()
    end
    local function serve(handler)
        requested = {}
        http.request = function(req)
            table.insert(requested, req.url)
            return handler(req)
        end
    end
    local function reply(body)
        return function(req)
            local sent, err = req.sink(body)
            if not sent then return nil, err end
            return 1, 200, {}, "HTTP/1.1 200 OK"
        end
    end
    local function replyStatus(code, status)
        return function()
            return 1, code, {}, status
        end
    end

    local function runInstallerTests()
        socket.skip = function(n, ...) return select(n + 1, ...) end
        socketutil.file_sink = function(file)
            return function(chunk)
                if chunk then file:write(chunk) end
                return 1
            end
        end

        Mirror.setPrefix("")
        serve(reply(GOOD_BYTES))
        local ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target)
        assertTest(ok == true and sha == GOOD_SHA and verified == false, "Download without options still works")

        writeTarget("previous")
        Mirror.setPrefix("")
        serve(reply(GOOD_BYTES))
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and verified == true and sha == GOOD_SHA and #requested == 1,
            "Direct verified download works without a mirror")

        -- No published hash: the mirror must never be used, even if configured.
        Mirror.setPrefix(PREFIX)
        serve(function() return nil, "timeout" end)
        writeTarget("previous")
        ok, err = Installer.downloadToFile(RELEASE_URL, target)
        assertTest(ok == false and #requested == 1 and requested[1] == RELEASE_URL,
            "Downloads without a published hash never go through the mirror", tostring(err))
        assertTest(readTarget() == "previous", "Failed unverified download leaves the old file alone")

        Mirror.setAlwaysEnabled(true)
        serve(function() return nil, "timeout" end)
        ok, err = Installer.downloadToFile(RELEASE_URL, target)
        assertTest(ok == false and #requested == 1 and requested[1] == RELEASE_URL,
            "Always-use does not bypass the published-hash requirement", tostring(err))
        Mirror.setAlwaysEnabled(false)

        -- Direct succeeds: one request only.
        Mirror.setPrefix(PREFIX)
        serve(reply(GOOD_BYTES))
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and #requested == 1 and requested[1] == RELEASE_URL and verified == true,
            "Direct download is used when it works", tostring(err))
        assertTest(readTarget() == GOOD_BYTES, "Direct content is saved to the target file")

        -- Timeout: retry once through the mirror, hash must match.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return reply(GOOD_BYTES)(req) end
            return nil, "timeout"
        end)
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and verified == true and sha == GOOD_SHA, "Timeout falls back to the mirror and verifies it", tostring(err))
        assertTest(#requested == 2 and requested[1] == RELEASE_URL and requested[2] == PREFIX .. RELEASE_URL,
            "Mirror request uses prefix + original URL", tostring(requested[2]))
        assertTest(readTarget() == GOOD_BYTES, "Mirrored content is saved after verification")

        -- 503 from GitHub: retry through the mirror.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return reply(GOOD_BYTES)(req) end
            return replyStatus(503, "HTTP/1.1 503 Service Unavailable")()
        end)
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and #requested == 2 and verified == true, "5xx from GitHub falls back to the mirror", tostring(err))

        -- 4xx from GitHub: no mirror retry.
        serve(replyStatus(404, "HTTP/1.1 404 Not Found"))
        writeTarget("previous")
        ok, err = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == false and #requested == 1 and requested[1] == RELEASE_URL,
            "404 from GitHub is not retried", tostring(err))
        assertTest(readTarget() == "previous", "404 leaves the old file alone")

        serve(replyStatus(403, "HTTP/1.1 403 Forbidden"))
        ok, err = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == false and #requested == 1, "403 from GitHub is not retried", tostring(err))

        -- Mirror serves the wrong bytes: reject, keep the old file, report mirror error.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return reply("evil-bytes")(req) end
            return nil, "timeout"
        end)
        writeTarget("previous")
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == false and verified == false, "A mirrored file with the wrong hash is rejected", tostring(err))
        assertTest(err and err:find("mirror:", 1, true) ~= nil, "Mirror verification error is reported", tostring(err))
        assertTest(readTarget() == "previous", "Rejected mirror download leaves the old file alone")
        assertTest(readTarget() == "previous" and io.open(target .. ".tmp", "rb") == nil, "Rejected mirror download removes the temp file")

        -- Both attempts fail: the error names the mirror failure too.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return nil, "mirror timeout" end
            return nil, "direct timeout"
        end)
        ok, err = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == false and #requested == 2, "Both failed attempts are made", tostring(err))
        assertTest(err == "direct timeout (mirror: mirror timeout)", "Both errors are reported", tostring(err))

        -- Non-GitHub host is never mirrored even with a hash.
        serve(function() return nil, "timeout" end)
        ok, err = Installer.downloadToFile("https://example.com/file.zip", target, { expected = expected })
        assertTest(ok == false and #requested == 1 and requested[1] == "https://example.com/file.zip",
            "Non-GitHub URL is never sent to the mirror", tostring(err))

        -- Always-use mode: the mirror is tried first and verified.
        Mirror.setAlwaysEnabled(true)
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return reply(GOOD_BYTES)(req) end
            return reply("never-used")(req)
        end)
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and #requested == 1 and requested[1] == PREFIX .. RELEASE_URL and verified == true,
            "Always-use tries the mirror first", tostring(err))
        assertTest(readTarget() == GOOD_BYTES, "Always-use saves the verified mirrored file")

        -- Always-use mode: a failed mirror falls back to GitHub.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return nil, "mirror timeout" end
            return reply(GOOD_BYTES)(req)
        end)
        ok, err, sha, verified = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == true and #requested == 2 and requested[1] == PREFIX .. RELEASE_URL and requested[2] == RELEASE_URL,
            "Always-use falls back to GitHub when the mirror fails", tostring(err))
        assertTest(verified == true, "Direct fallback after the mirror is still verified")

        -- Always-use mode: both fail, the error mentions both.
        serve(function(req)
            if req.url == PREFIX .. RELEASE_URL then return replyStatus(503, "HTTP/1.1 503 Service Unavailable")() end
            return nil, "direct timeout"
        end)
        ok, err = Installer.downloadToFile(RELEASE_URL, target, { expected = expected })
        assertTest(ok == false and err == "direct timeout (mirror: HTTP/1.1 503 Service Unavailable)",
            "Always-use reports both failures", tostring(err))
    end

    local ran, run_err = pcall(runInstallerTests)
    http.request, socket.skip, socketutil.file_sink = orig_request, orig_skip, orig_sink
    Mirror.setPrefix("")
    os.remove(target)
    os.remove(target .. ".tmp")
    assertTest(ran, "Installer mirror test section ran to completion", run_err)

    print(string.format("\nDownload Mirror Tests Complete: %d Passed, %d Failed\n", passed, failed))
    if failed > 0 then error(string.format("%d download mirror test(s) failed", failed)) end
end

run()
