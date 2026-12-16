-- storefront_mirrors.lua
--
-- The screensaver catalog and its images are served from two independent hosts:
--   * the Storefront CDN (Cloudflare R2), the primary
--   * GitHub (Pages for catalogs, raw.githubusercontent.com for files), the mirror
-- Both keep the repository's layout, so a URL on one maps to the other by
-- swapping the base. If the CDN can't be reached the plugin uses GitHub for a
-- while; a single missing file is simply retried on the other host.
-- No KOReader dependencies, so it can be tested on its own.

local Mirrors = {}

Mirrors.CDN_BASE = "https://storefront-cdn.jimmypautz.com"
Mirrors.GITHUB_RAW_BASE = "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main"
Mirrors.PAGES_BASE = "https://ultimatejimmy.github.io/storefront-screensavers"
Mirrors.CDN_IMAGES = Mirrors.CDN_BASE .. "/images"
Mirrors.GITHUB_IMAGES = Mirrors.GITHUB_RAW_BASE .. "/images"

-- After the CDN fails to connect, skip it for this long.
Mirrors.CDN_RETRY_SECONDS = 30 * 60

local cdn_down_until = 0
local clock = os.time

--- For tests: replace the clock and forget any CDN failure.
function Mirrors._reset(clock_fn)
    cdn_down_until = 0
    clock = clock_fn or os.time
end

local function startsWith(s, prefix)
    return type(s) == "string" and s:sub(1, #prefix) == prefix
end

--- The part of a URL after one of our bases (for example "/images/x.jpg"), and which base.
function Mirrors.split(url)
    for _, base in ipairs({ Mirrors.CDN_BASE, Mirrors.GITHUB_RAW_BASE, Mirrors.PAGES_BASE }) do
        if startsWith(url, base .. "/") then
            return url:sub(#base + 1), base
        end
    end
    return nil, nil
end

function Mirrors.isCdn(url)
    return startsWith(url, Mirrors.CDN_BASE .. "/")
end

function Mirrors.cdnAvailable()
    return clock() >= cdn_down_until
end

--- Call after a request to `url` failed. A connection-level failure on the CDN
--- (no HTTP status: DNS, TLS, timeout) turns the CDN off for a while; an HTTP
--- error such as 404 only means that one file is missing there.
function Mirrors.noteFailure(url, code)
    if Mirrors.isCdn(url) then
        local status = tonumber(code) or 0
        if status == 0 or status >= 500 then
            cdn_down_until = clock() + Mirrors.CDN_RETRY_SECONDS
        end
    end
end

--- URLs to try, in order, for a file that may be on either host.
--- URLs that aren't ours are returned unchanged.
function Mirrors.candidates(url)
    local rest, base = Mirrors.split(url)
    if not rest then return { url } end
    local github = (base == Mirrors.PAGES_BASE) and url or (Mirrors.GITHUB_RAW_BASE .. rest)
    local cdn = Mirrors.CDN_BASE .. rest
    if base == Mirrors.CDN_BASE then
        if Mirrors.cdnAvailable() then
            return { cdn, github }
        end
        return { github }
    end
    if Mirrors.cdnAvailable() then
        return { url, cdn }
    end
    return { url }
end

--- Catalog file URLs to try, CDN first while it is reachable, then GitHub Pages, then raw GitHub.
--- @param name string file at the repository root, e.g. "collections.lite.json"
function Mirrors.catalogUrls(name)
    local list = {}
    if Mirrors.cdnAvailable() then
        table.insert(list, Mirrors.CDN_BASE .. "/" .. name)
    end
    table.insert(list, Mirrors.PAGES_BASE .. "/" .. name)
    table.insert(list, Mirrors.GITHUB_RAW_BASE .. "/" .. name)
    return list
end

--- Where screensaver images are built from: the CDN while reachable, else GitHub.
function Mirrors.imageBase()
    return Mirrors.cdnAvailable() and Mirrors.CDN_IMAGES or Mirrors.GITHUB_IMAGES
end

--- Runs `request(url)` against each candidate until one succeeds.
--- `request` returns ok, code, headers (like requestWithRedirects).
function Mirrors.request(url, request)
    local ok, code, headers
    for _, candidate in ipairs(Mirrors.candidates(url)) do
        ok, code, headers = request(candidate)
        if ok then return ok, code, headers, candidate end
        Mirrors.noteFailure(candidate, code)
    end
    return ok, code, headers, nil
end

--- The plugin's Submit page: a QR code on the device opens it on a phone.
Mirrors.SUBMIT_URL = Mirrors.PAGES_BASE .. "/#submit"

return Mirrors
