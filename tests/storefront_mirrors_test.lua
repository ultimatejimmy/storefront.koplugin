-- Unit tests for storefront_mirrors.lua (CDN with GitHub fallback).
-- Plain Lua, no KOReader modules needed:
--   luajit tests/storefront_mirrors_test.lua   (with LUA_PATH including storefront.koplugin/?.lua)

local Mirrors = require("storefront_mirrors")

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("  ok  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. "\n      " .. tostring(err))
    end
end

local function eq(expected, actual, msg)
    if expected ~= actual then
        error(string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "", tostring(expected), tostring(actual)), 2)
    end
end

local function list_eq(expected, actual)
    eq(#expected, #actual, "length")
    for i = 1, #expected do eq(expected[i], actual[i], "item " .. i) end
end

local now = 1000
local function clock() return now end

local CDN = Mirrors.CDN_BASE
local RAW = Mirrors.GITHUB_RAW_BASE
local PAGES = Mirrors.PAGES_BASE

test("CDN image falls back to raw GitHub", function()
    Mirrors._reset(clock)
    list_eq({ CDN .. "/images/a.jpg", RAW .. "/images/a.jpg" }, Mirrors.candidates(CDN .. "/images/a.jpg"))
end)

test("raw GitHub image falls back to CDN", function()
    Mirrors._reset(clock)
    list_eq({ RAW .. "/images/thumbnails/a.png", CDN .. "/images/thumbnails/a.png" }, Mirrors.candidates(RAW .. "/images/thumbnails/a.png"))
end)

test("Pages catalog falls back to CDN", function()
    Mirrors._reset(clock)
    list_eq({ PAGES .. "/collections.lite.json", CDN .. "/collections.lite.json" }, Mirrors.candidates(PAGES .. "/collections.lite.json"))
end)

test("other hosts are left alone", function()
    Mirrors._reset(clock)
    list_eq({ "https://readerbackdrop.example/x.jpg" }, Mirrors.candidates("https://readerbackdrop.example/x.jpg"))
end)

test("connection failure on the CDN skips it for 30 minutes", function()
    Mirrors._reset(clock)
    now = 1000
    Mirrors.noteFailure(CDN .. "/images/a.jpg", 0)
    eq(false, Mirrors.cdnAvailable())
    list_eq({ RAW .. "/images/a.jpg" }, Mirrors.candidates(CDN .. "/images/a.jpg"))
    list_eq({ RAW .. "/images/a.jpg" }, Mirrors.candidates(RAW .. "/images/a.jpg"))
    eq(RAW .. "/images", Mirrors.imageBase())
    now = 1000 + 30 * 60
    eq(true, Mirrors.cdnAvailable())
    eq(CDN .. "/images", Mirrors.imageBase())
end)

test("a 404 on the CDN does not turn it off", function()
    Mirrors._reset(clock)
    Mirrors.noteFailure(CDN .. "/images/new.jpg", 404)
    eq(true, Mirrors.cdnAvailable())
end)

test("a 5xx on the CDN turns it off", function()
    Mirrors._reset(clock)
    Mirrors.noteFailure(CDN .. "/images/a.jpg", 503)
    eq(false, Mirrors.cdnAvailable())
end)

test("GitHub failures never turn the CDN off", function()
    Mirrors._reset(clock)
    Mirrors.noteFailure(RAW .. "/images/a.jpg", 0)
    eq(true, Mirrors.cdnAvailable())
end)

test("catalog URLs: CDN, Pages, raw; CDN dropped while down", function()
    Mirrors._reset(clock)
    list_eq({ CDN .. "/x.json", PAGES .. "/x.json", RAW .. "/x.json" }, Mirrors.catalogUrls("x.json"))
    Mirrors.noteFailure(CDN .. "/x.json", 0)
    list_eq({ PAGES .. "/x.json", RAW .. "/x.json" }, Mirrors.catalogUrls("x.json"))
end)

test("request tries the mirror after a failure and reports which URL worked", function()
    Mirrors._reset(clock)
    local tried = {}
    local ok, code, _, used = Mirrors.request(CDN .. "/images/a.jpg", function(u)
        table.insert(tried, u)
        if u:find(RAW, 1, true) then return true, 200, {} end
        return false, 0, nil
    end)
    eq(true, ok); eq(200, code); eq(RAW .. "/images/a.jpg", used)
    list_eq({ CDN .. "/images/a.jpg", RAW .. "/images/a.jpg" }, tried)
    -- The CDN is now skipped: only one request next time
    tried = {}
    Mirrors.request(CDN .. "/images/b.jpg", function(u) table.insert(tried, u); return true, 200, {} end)
    list_eq({ RAW .. "/images/b.jpg" }, tried)
end)

test("request returns the last failure when every host fails", function()
    Mirrors._reset(clock)
    local ok, code = Mirrors.request(RAW .. "/images/a.jpg", function() return false, 404, nil end)
    eq(false, ok); eq(404, code)
end)

print(string.format("\nstorefront_mirrors: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
