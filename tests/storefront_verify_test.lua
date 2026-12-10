-- tests/storefront_verify_test.lua
-- Download hash verification and the download size cap.

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local Verify = require("storefront_verify")

local failures = 0
local function check(label, condition)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label)
    end
end

local function writeFile(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end

print("=== Running Storefront Verify Test Suite ===")

local hex = string.rep("a", 64)
check("parses a sha256 digest", Verify.parseSha256Digest("sha256:" .. hex) == hex)
check("lowercases an uppercase digest", Verify.parseSha256Digest("SHA256:" .. hex:upper()) == hex)
check("rejects a short digest", Verify.parseSha256Digest("sha256:" .. hex:sub(2)) == nil)
check("rejects another algorithm", Verify.parseSha256Digest("md5:" .. hex) == nil)
check("rejects nil", Verify.parseSha256Digest(nil) == nil)

check("asset with digest gives an expectation", Verify.fromAsset({ digest = "sha256:" .. hex }).value == hex)
check("asset without digest gives nil", Verify.fromAsset({ name = "x.zip" }) == nil)
check("nil asset gives nil", Verify.fromAsset(nil) == nil)
check("patch sha gives an expectation", Verify.fromPatch({ sha = string.rep("B", 40) }).value == string.rep("b", 40))
check("short patch sha gives nil", Verify.fromPatch({ sha = string.rep("b", 39) }) == nil)
check("non-hex patch sha gives nil", Verify.fromPatch({ sha = string.rep("z", 40) }) == nil)

local tmp = os.tmpname()
writeFile(tmp, "good-bytes")
local good = Verify.hashFile(tmp, "sha256")
check("hashes a file", type(good) == "string" and #good == 64)

local ok, status = Verify.check(tmp, { kind = "sha256", value = good })
check("matching hash verifies", ok and status == "verified")
ok, status = Verify.check(tmp, { kind = "sha256", value = string.rep("0", 64) })
check("wrong hash is a mismatch", not ok and status == "mismatch")
ok, status = Verify.check(tmp, nil)
check("no expectation is unverified", ok and status == "unverified")
check("missing file cannot be hashed", Verify.hashFile(tmp .. ".nope", "sha256") == nil)

-- Installer: downloadToFile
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

local function serve(body)
    http.request = function(req)
        local sent, err = req.sink(body)
        if not sent then return nil, err end
        return 1, 200, {}, "HTTP/1.1 200 OK"
    end
end

local ran, run_err = pcall(function()
    local Installer = require("storefront_installer")
    local target = os.tmpname()
    local url = "https://github.com/o/r/releases/download/v1/x.zip"
    local expected = { kind = "sha256", value = good }

    serve("good-bytes")
    local dl_ok, err, sha, verified = Installer.downloadToFile(url, target, { expected = expected })
    check("matching download succeeds", dl_ok == true and err == nil)
    check("returns the file's sha256", sha == good)
    check("reports it as verified", verified == true)

    serve("evil-bytes")
    dl_ok, err, sha, verified = Installer.downloadToFile(url, target, { expected = expected })
    check("mismatch is only a warning by default", dl_ok == true and readFile(target) == "evil-bytes")
    check("mismatch is not reported as verified", verified == false and sha ~= good)

    writeFile(target, "previous")
    dl_ok = Installer.downloadToFile(url, target, { expected = expected, enforce_hash = true })
    check("enforced mismatch fails", dl_ok == false)
    check("enforced mismatch leaves the old file alone", readFile(target) == "previous")
    check("enforced mismatch removes the temp file", readFile(target .. ".tmp") == nil)

    serve("good-bytes")
    dl_ok, err, sha, verified = Installer.downloadToFile(url, target)
    check("download without options still works", dl_ok == true and sha == good and verified == false)

    writeFile(target, "previous")
    serve(string.rep("x", 11 * 1024 * 1024))
    dl_ok, err = Installer.downloadToFile(url, target, { max_bytes = 100 })
    check("oversized download is stopped", dl_ok == false and err == "download too large")
    check("oversized download leaves nothing behind", readFile(target) == "previous" and readFile(target .. ".tmp") == nil)

    os.remove(target)
end)

http.request, socket.skip, socketutil.file_sink = orig_request, orig_skip, orig_sink

-- Fonts: the downloaded package is compared with the catalog's hash.
local fonts_ran, fonts_err = pcall(function()
    local FontMgr = require("storefront_font_mgr")
    local url = "https://ultimatejimmy.github.io/storefront-fonts/packages/X.zip"
    local font = { name = "X", download_url = url, digest = "sha256:" .. good }
    writeFile(tmp, "good-bytes")
    check("matching font package verifies", FontMgr.checkFontDownload(tmp, url, font) == "verified")
    check("digest is found in cached catalog data",
        FontMgr.checkFontDownload(tmp, url, { download_url = url, data = { digest = font.digest } }) == "verified")
    writeFile(tmp, "evil-bytes")
    check("swapped font package is detected", FontMgr.checkFontDownload(tmp, url, font) == "mismatch")
    check("a different download URL is not compared",
        FontMgr.checkFontDownload(tmp, url .. "?v=2", font) == "unverified")
end)
check("font download tests ran" .. (fonts_ran and "" or (": " .. tostring(fonts_err))), fonts_ran)
os.remove(tmp)
check("installer download tests ran" .. (ran and "" or (": " .. tostring(run_err))), ran)

if failures > 0 then error(failures .. " verify test(s) failed") end
print("All verify tests passed")
