-- tests/storefront_catalog_trust_test.lua
-- Signature checks on the catalog, using an OpenSSL-made test vector.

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

print("=== Running Storefront Catalog Trust Test Suite ===")

local saved = {
    sha2 = package.loaded["ffi/sha2"],
    slh = package.loaded["storefront_slhdsa"],
    trust = package.loaded["storefront_catalog_trust"],
    json = package.loaded["json"],
}
package.loaded["ffi/sha2"] = dofile(script_dir .. "vendor/sha2.lua")
package.loaded["storefront_slhdsa"] = nil
package.loaded["storefront_catalog_trust"] = nil

-- The signature "file" is a key into this table, so no JSON parser is needed.
local documents = {}
package.loaded["json"] = {
    decode = function(s)
        if documents[s] then return documents[s] end
        error("bad json")
    end,
}

local ran, run_err = pcall(function()
    local Trust = require("storefront_catalog_trust")
    local fixture = dofile(script_dir .. "vectors/catalog_signature.lua")
    Trust.KEYS = { ["test-key"] = fixture.pk }

    local function doc(overrides)
        local d = {
            v = 1,
            alg = "SLH-DSA-SHA2-128s",
            key_id = "test-key",
            catalog_sha256 = fixture.catalog_sha256,
            generated_at = fixture.generated_at,
            sig = fixture.sig,
        }
        for k, value in pairs(overrides or {}) do d[k] = value end
        local name = "doc" .. tostring(d)
        documents[name] = d
        return name
    end
    local sha = fixture.catalog_sha256

    local status, info = Trust.verify(sha, doc(), 0)
    check("accepts a correctly signed catalog", status == "verified" and info == fixture.generated_at)
    check("accepts the same catalog again", Trust.verify(sha, doc(), fixture.generated_at) == "verified")
    check("no signature file is 'missing'", Trust.verify(sha, nil, 0) == "missing")
    check("unparseable signature file is invalid", Trust.verify(sha, "garbage", 0) == "invalid")
    check("a different catalog is a mismatch", Trust.verify(string.rep("0", 64), doc(), 0) == "mismatch")
    check("editing the hash to match doesn't help",
        Trust.verify(string.rep("0", 64), doc({ catalog_sha256 = string.rep("0", 64) }), 0) == "invalid")
    check("a changed timestamp is invalid", Trust.verify(sha, doc({ generated_at = fixture.generated_at + 1 }), 0) == "invalid")
    check("an unknown key is invalid", Trust.verify(sha, doc({ key_id = "other" }), 0) == "invalid")
    check("another algorithm is invalid", Trust.verify(sha, doc({ alg = "none" }), 0) == "invalid")
    status, info = Trust.verify(sha, doc(), fixture.generated_at + 3600)
    check("an older catalog than last seen is rejected", status == "mismatch" and info:find("older") ~= nil)

    check("signature URL sits next to the catalog",
        Trust.sigUrlFor("https://x.github.io/r/catalog.json") == "https://x.github.io/r/catalog.sig.json")
    check("no signature URL for other files", Trust.sigUrlFor("https://x.github.io/r/fonts.json") == nil)
    check("fonts catalog has a signature URL",
        Trust.sigUrlFor("https://x.github.io/f/fonts.lite.json") == "https://x.github.io/f/fonts.lite.sig.json")
    check("fonts keys are checked when asked", Trust.verify(sha, doc(), 0, Trust.KEYS) == "verified")
    check("a key from the other catalog is not accepted", Trust.verify(sha, doc(), 0, Trust.FONT_KEYS) == "invalid")
end)

package.loaded["ffi/sha2"], package.loaded["storefront_slhdsa"] = saved.sha2, saved.slh
package.loaded["storefront_catalog_trust"], package.loaded["json"] = saved.trust, saved.json
check("catalog trust tests ran" .. (ran and "" or (": " .. tostring(run_err))), ran)

-- A catalog fetch checks the signature and hands the result to the parent process.
local saved_modules = {}
for _, name in ipairs({ "storefront_net_catalog", "ssl.https", "socket.http" }) do
    saved_modules[name] = package.loaded[name]
end
local socketutil = require("socketutil")
local orig_file_sink = socketutil.file_sink
local requested, sig_code = {}, 404
local last_if_none_match
local function fakeRequest(req)
    table.insert(requested, req.url)
    if not req.url:find("%.sig%.json$") then
        last_if_none_match = req.headers and req.headers["If-None-Match"]
    end
    if req.url:find("catalog%.sig%.json$") then
        return 1, sig_code, {}
    end
    req.sink('{"plugins":[]}')
    req.sink(nil)
    return 1, 200, {}
end
package.loaded["storefront_net_catalog"] = nil
package.loaded["ssl.https"] = { request = fakeRequest }
package.loaded["socket.http"] = { request = fakeRequest }
socketutil.file_sink = function(file)
    return function(chunk)
        if chunk then file:write(chunk) end
        return 1
    end
end

local fetched, fetch_err = pcall(function()
    local CatalogClient = require("storefront_net_catalog")
    local tmp = os.tmpname()
    local function fetch()
        requested = {}
        CatalogClient._etag_sink, CatalogClient._count_sink = {}, {}
        local ok, result = CatalogClient.fetchCatalogToFile(nil, tmp)
        return ok, result, CatalogClient.etagsToChildMsg()
    end

    local ok, result, msg = fetch()
    check("catalog still loads when unsigned", ok == true and result == "updated")
    check("asks for the signature next to the catalog",
        requested[2] == "https://ultimatejimmy.github.io/storefront.koplugin/catalog.sig.json")
    check("records 'missing' for the parent", msg:find("ETAG catalog_sig_status missing", 1, true) ~= nil)

    sig_code = 500
    ok, result, msg = fetch()
    check("catalog still loads when the signature can't be fetched", ok == true and result == "updated")
    check("and the previous status is kept", msg:find("catalog_sig_status", 1, true) == nil)

    local Settings = require("storefront_settings")

    -- A new catalog served with the previous signature must not raise a false alarm.
    local Trust = require("storefront_catalog_trust")
    local orig_verify, orig_time = Trust.verify, os.time
    local now, result_status = 1800000000, "mismatch"
    Trust.verify = function() return result_status, "test" end
    os.time = function(t) return t and orig_time(t) or now end
    sig_code = 200
    local function fetchInParent()
        CatalogClient._etag_sink, CatalogClient._count_sink = nil, nil
        CatalogClient.fetchCatalogToFile(nil, tmp)
        return Settings:readSetting("catalog_sig_status")
    end
    local checked, check_err = pcall(function()
        Settings:saveSetting("catalog_sig_mismatch_count", nil)
        Settings:saveSetting("catalog_sig_status", "verified")
        check("one mismatch keeps the previous status", fetchInParent() == "verified")
        fetchInParent()
        fetchInParent()
        check("repeated refreshes within minutes don't raise it either", fetchInParent() == "verified")
        now = now + 31 * 60
        check("a mismatch that lasts is shown as invalid", fetchInParent() == "invalid")

        result_status = "verified"
        Trust.verify = function() return "verified", 1 end
        check("a good check clears it", fetchInParent() == "verified"
            and Settings:readSetting("catalog_sig_mismatch_count") == 0)
        Trust.verify = function() return "mismatch", "test" end
        now = now + 24 * 3600
        check("a later mismatch starts counting again", fetchInParent() == "verified")
        Trust.verify = function() return "invalid", "test" end
        check("a bad signature is shown straight away", fetchInParent() == "invalid")
    end)
    Trust.verify, os.time = orig_verify, orig_time
    for _, key in ipairs({ "status", "mismatch_count", "mismatch_since", "last_generated_at", "check_ms" }) do
        Settings:saveSetting("catalog_sig_" .. key, nil)
    end
    check("mismatch tests ran" .. (checked and "" or (": " .. tostring(check_err))), checked)

    CatalogClient.hasDedicatedFontsCatalog = function() return true end
    CatalogClient.getStoredFontsCatalogEtag = function() return "abc" end
    CatalogClient._etag_sink, CatalogClient._count_sink = {}, {}
    Settings:saveSetting("fonts_sig_status", "verified")
    CatalogClient.fetchFontsCatalogToFile(tmp)
    check("asks 'only if changed' after a good check", last_if_none_match == "abc")
    Settings:saveSetting("fonts_sig_status", "invalid")
    CatalogClient.fetchFontsCatalogToFile(tmp)
    check("downloads again after a failed check", last_if_none_match == nil)
    Settings:saveSetting("fonts_sig_status", nil)

    CatalogClient._etag_sink, CatalogClient._count_sink = nil, nil
    os.remove(tmp)
end)

socketutil.file_sink = orig_file_sink
for _, name in ipairs({ "storefront_net_catalog", "ssl.https", "socket.http" }) do
    package.loaded[name] = saved_modules[name]
end
check("catalog fetch tests ran" .. (fetched and "" or (": " .. tostring(fetch_err))), fetched)

if failures > 0 then error(failures .. " catalog trust test(s) failed") end
print("All catalog trust tests passed")
