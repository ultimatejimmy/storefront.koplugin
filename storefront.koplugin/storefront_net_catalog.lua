local json = require("json")
local logger = require("logger")
local Cache = require("storefront_cache")
local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local ok_log, StorefrontLogger = pcall(require, "storefront_logger")
if not ok_log then StorefrontLogger = nil end

-- Pick the right http module based on URL scheme
local function getHttpModule(url)
    if url and url:match("^https://") then
        local ok, https = pcall(require, "ssl.https")
        if ok and https then return https end
    end
    return require("socket.http")
end

local CatalogClient = {}

-- Cache files are written with full error checks, so a full disk leaves a missing
-- file (and the previous cache) rather than a truncated one that fails to decode.
local function writeChecked(path, content, mode)
    return require("storefront_utils").writeFileChecked(path, content, mode)
end
local function writeAtomic(path, content, mode)
    return require("storefront_utils").writeFileAtomic(path, content, mode)
end

local DEFAULT_CATALOG_URL = "https://ultimatejimmy.github.io/storefront.koplugin/catalog.json"
local USER_AGENT = "Mozilla/5.0 (compatible; KOReader-Storefront/1.0)"

local StorefrontSettings = require("storefront_settings")
local CATALOG_ETAG_KEY = "catalog_etag"

-- In the catalog subprocess, ETags go to this table instead of settings: the child's
-- settings are a forked copy, so the parent would never see them and its next flush
-- would overwrite them on disk. The child sends them back with its result message.
CatalogClient._etag_sink = nil
CatalogClient._count_sink = nil

local function saveEtag(key, etag)
    if type(etag) ~= "string" or etag == "" then return end
    if CatalogClient._etag_sink then
        CatalogClient._etag_sink[key] = etag
        return
    end
    StorefrontSettings:saveSetting(key, etag)
    StorefrontSettings:flush()
end

function CatalogClient.etagsToChildMsg()
    local out = {}
    for key, etag in pairs(CatalogClient._etag_sink or {}) do
        table.insert(out, "\nETAG " .. key .. " " .. etag)
    end
    for key, count in pairs(CatalogClient._count_sink or {}) do
        table.insert(out, "\nCOUNT " .. key .. " " .. tostring(count))
    end
    return table.concat(out)
end

function CatalogClient.applyEtagsFromChildMsg(msg)
    local any_saved = false
    for key, etag in tostring(msg):gmatch("\nETAG (%S+) ([^\n]+)") do
        if type(etag) == "string" and etag ~= "" then
            StorefrontSettings:saveSetting(key, etag)
            any_saved = true
        end
    end
    for key, count in tostring(msg):gmatch("\nCOUNT (%S+) (%d+)") do
        local n = tonumber(count)
        if n then
            StorefrontSettings:saveSetting(key, n)
            any_saved = true
        end
    end
    if any_saved then
        StorefrontSettings:flush()
    end
end

function CatalogClient.getStoredEtag()
    local saved = StorefrontSettings:readSetting(CATALOG_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredEtag(etag)
    saveEtag(CATALOG_ETAG_KEY, etag)
end

function CatalogClient.clearStoredEtag()
    StorefrontSettings:delSetting(CATALOG_ETAG_KEY)
    StorefrontSettings:flush()
end

-- The catalog URL used to be overridable by hand-editing settings. Clear any
-- leftover value so those devices go back to the official catalog.
if StorefrontSettings:readSetting("catalog_url") ~= nil then
    StorefrontSettings:delSetting("catalog_url")
    CatalogClient.clearStoredEtag()
end

-- Screensaver catalogs: the Storefront CDN first, then GitHub Pages and raw GitHub
-- (see storefront_mirrors). An unreachable CDN is skipped for a while.
local Mirrors = require("storefront_mirrors")
local CDN_SCREENSAVER_CATALOG_URL = Mirrors.CDN_BASE .. "/screensavers.unified.lite.json"
local CDN_RB_CATALOG_URL = Mirrors.CDN_BASE .. "/readerbackdrop.lite.json"
local CDN_COLLECTIONS_CATALOG_URL = Mirrors.CDN_BASE .. "/collections.lite.json"
local DEFAULT_SCREENSAVER_CATALOG_URL = "https://ultimatejimmy.github.io/storefront-screensavers/screensavers.unified.lite.json"
local FALLBACK_SCREENSAVER_CATALOG_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main/screensavers.unified.lite.json"
local LEGACY_SCREENSAVER_CATALOG_URL = "https://ultimatejimmy.github.io/storefront-screensavers/screensavers.lite.json"
local SCREENSAVER_CATALOG_ETAG_KEY = "screensaver_catalog_etag"
local SCREENSAVER_CATALOG_LAST_FETCHED_KEY = "screensaver_catalog_last_fetched"

local DEFAULT_RB_CATALOG_URL = "https://ultimatejimmy.github.io/storefront-screensavers/readerbackdrop.lite.json"
local FALLBACK_RB_CATALOG_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main/readerbackdrop.lite.json"
local RB_CATALOG_ETAG_KEY = "readerbackdrop_catalog_etag"

local DEFAULT_COLLECTIONS_CATALOG_URL = "https://ultimatejimmy.github.io/storefront-screensavers/collections.lite.json"
local FALLBACK_COLLECTIONS_CATALOG_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main/collections.lite.json"
local COLLECTIONS_CATALOG_ETAG_KEY = "collections_catalog_etag"
local COLLECTIONS_CATALOG_LAST_FETCHED_KEY = "collections_catalog_last_fetched"

local DEFAULT_FONTS_CATALOG_URL = "https://ultimatejimmy.github.io/storefront-fonts/fonts.lite.json"
local FALLBACK_FONTS_CATALOG_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront-fonts/main/fonts.lite.json"
local FONTS_CATALOG_ETAG_KEY = "fonts_catalog_etag"
local FONTS_CATALOG_LAST_FETCHED_KEY = "fonts_catalog_last_fetched"

local DEFAULT_FONT_PREVIEWS_URL = "https://ultimatejimmy.github.io/storefront-fonts/previews/font_previews.zip"
local FALLBACK_FONT_PREVIEWS_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront-fonts/main/previews/font_previews.zip"
local FONT_PREVIEWS_ETAG_KEY = "font_previews_etag"

function CatalogClient.getStoredFontsCatalogEtag()
    local saved = StorefrontSettings:readSetting(FONTS_CATALOG_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredFontsCatalogEtag(etag)
    saveEtag(FONTS_CATALOG_ETAG_KEY, etag)
end

function CatalogClient.getStoredFontPreviewsEtag()
    local saved = StorefrontSettings:readSetting(FONT_PREVIEWS_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredFontPreviewsEtag(etag)
    saveEtag(FONT_PREVIEWS_ETAG_KEY, etag)
end

local _has_extracted_previews_cache = nil
local _has_dedicated_fonts_cache = nil

function CatalogClient.invalidateFontStatusCache()
    _has_extracted_previews_cache = nil
    _has_dedicated_fonts_cache = nil
end

-- After KOReader dies during an automatic refresh, further automatic refreshes wait this
-- long, so reopening Storefront can't repeat the same crash straight away (#5102).
local CRASH_WAIT_S = 24 * 3600
local CRASH_WAIT_KEY = "catalog_auto_refresh_wait_until"
local FONT_PREVIEWS_PENDING_KEY = "font_previews_pending"

-- Conductor job names of the automatic catalog refreshes
local AUTO_REFRESH_JOBS = {
    ["storefront:bg_catalog_init"] = true,
    ["storefront:bg_catalog_retry"] = true,
    ["storefront:browser_catalog_sync"] = true,
    ["storefront:legacy_catalog_recovery"] = true,
    ["storefront:notification_catalog_sync"] = true,
    ["storefront:network_connected_sync"] = true,
}

--- Starts the wait if the previous session ended abnormally during an automatic refresh.
---@param report table|nil Conductor's previous-session report
---@return boolean started
function CatalogClient.noteInterruptedSession(report)
    if type(report) ~= "table" or type(report.jobs) ~= "table" then return false end
    for _, job in ipairs(report.jobs) do
        if AUTO_REFRESH_JOBS[job] then
            StorefrontSettings:saveSetting(CRASH_WAIT_KEY, os.time() + CRASH_WAIT_S)
            StorefrontSettings:flush()
            if StorefrontLogger then
                StorefrontLogger.warn("Storefront: KOReader closed unexpectedly during " .. job .. "; automatic catalog refresh waits 24 hours")
            end
            return true
        end
    end
    return false
end

---@return boolean
function CatalogClient.isWaitingAfterCrash()
    local wait_until = tonumber(StorefrontSettings:readSetting(CRASH_WAIT_KEY))
    if not wait_until then return false end
    local remaining = wait_until - os.time()
    -- More than the full wait means the clock was moved back, so ignore it
    return remaining > 0 and remaining <= CRASH_WAIT_S
end

function CatalogClient.clearCrashWait()
    if StorefrontSettings:readSetting(CRASH_WAIT_KEY) == nil then return end
    StorefrontSettings:delSetting(CRASH_WAIT_KEY)
    StorefrontSettings:flush()
end

--- Whether the Fonts tab needs the previews bundle: never unpacked, or the font catalog
--- changed in an automatic refresh, which leaves the bundle for later.
---@return boolean
function CatalogClient.needsFontPreviews()
    return StorefrontSettings:readSetting(FONT_PREVIEWS_PENDING_KEY) == true
        or not CatalogClient.hasExtractedFontPreviews()
end

local function setFontPreviewsPending(pending)
    if (StorefrontSettings:readSetting(FONT_PREVIEWS_PENDING_KEY) == true) == pending then return end
    if pending then
        StorefrontSettings:saveSetting(FONT_PREVIEWS_PENDING_KEY, true)
    else
        StorefrontSettings:delSetting(FONT_PREVIEWS_PENDING_KEY)
    end
    StorefrontSettings:flush()
end

--- Whether a screensaver catalog file already includes ReaderBackdrop's items, which makes
--- the separate ReaderBackdrop catalog redundant. Scans the text in chunks, without decoding.
---@param path string
---@return boolean
function CatalogClient.fileIncludesReaderBackdrop(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local tail = ""
    local found = false
    while not found do
        local chunk = f:read(65536)
        if not chunk then break end
        local text = tail .. chunk
        found = text:find('"id"%s*:%s*"rb%-') ~= nil
        tail = text:sub(-32)
    end
    f:close()
    return found
end

function CatalogClient.isAsyncFetchInProgress()
    return CatalogClient._async_pid ~= nil
end

function CatalogClient.clearStoredFontsEtag()
    StorefrontSettings:delSetting(FONTS_CATALOG_ETAG_KEY)
    StorefrontSettings:delSetting(FONTS_CATALOG_LAST_FETCHED_KEY)
    StorefrontSettings:delSetting(FONT_PREVIEWS_ETAG_KEY)
    StorefrontSettings:flush()
    CatalogClient.invalidateFontStatusCache()
end

function CatalogClient.getStoredCollectionsEtag()
    local saved = StorefrontSettings:readSetting(COLLECTIONS_CATALOG_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredCollectionsEtag(etag)
    saveEtag(COLLECTIONS_CATALOG_ETAG_KEY, etag)
end

function CatalogClient.clearStoredCollectionsEtag()
    StorefrontSettings:delSetting(COLLECTIONS_CATALOG_ETAG_KEY)
    StorefrontSettings:delSetting(COLLECTIONS_CATALOG_LAST_FETCHED_KEY)
    StorefrontSettings:flush()
end

function CatalogClient.getLastFetchedCollections()
    local saved = StorefrontSettings:readSetting(COLLECTIONS_CATALOG_LAST_FETCHED_KEY)
    return tonumber(saved) or 0
end

function CatalogClient.setLastFetchedCollections(timestamp)
    StorefrontSettings:saveSetting(COLLECTIONS_CATALOG_LAST_FETCHED_KEY, tonumber(timestamp) or os.time())
    StorefrontSettings:flush()
end

function CatalogClient.getStoredReaderBackdropEtag()
    local saved = StorefrontSettings:readSetting(RB_CATALOG_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredReaderBackdropEtag(etag)
    saveEtag(RB_CATALOG_ETAG_KEY, etag)
end

function CatalogClient.clearStoredReaderBackdropEtag()
    StorefrontSettings:delSetting(RB_CATALOG_ETAG_KEY)
    StorefrontSettings:flush()
end

function CatalogClient.getStoredScreensaverEtag()
    local saved = StorefrontSettings:readSetting(SCREENSAVER_CATALOG_ETAG_KEY)
    if type(saved) == "string" and saved ~= "" then
        return saved
    end
    return nil
end

function CatalogClient.setStoredScreensaverEtag(etag)
    saveEtag(SCREENSAVER_CATALOG_ETAG_KEY, etag)
end

function CatalogClient.clearStoredScreensaverEtag()
    StorefrontSettings:delSetting(SCREENSAVER_CATALOG_ETAG_KEY)
    StorefrontSettings:delSetting(SCREENSAVER_CATALOG_LAST_FETCHED_KEY)
    StorefrontSettings:delSetting(RB_CATALOG_ETAG_KEY)
    StorefrontSettings:delSetting(COLLECTIONS_CATALOG_ETAG_KEY)
    StorefrontSettings:delSetting(COLLECTIONS_CATALOG_LAST_FETCHED_KEY)
    StorefrontSettings:flush()
end

function CatalogClient.getLastFetchedScreensavers()
    local saved = StorefrontSettings:readSetting(SCREENSAVER_CATALOG_LAST_FETCHED_KEY)
    return tonumber(saved) or 0
end

function CatalogClient.setLastFetchedScreensavers(timestamp)
    StorefrontSettings:saveSetting(SCREENSAVER_CATALOG_LAST_FETCHED_KEY, tonumber(timestamp) or os.time())
    StorefrontSettings:flush()
end

function CatalogClient.getCatalogUrl()
    return DEFAULT_CATALOG_URL
end

local function newTableSink(target)
    local ok_su, socketutil = pcall(require, "socketutil")
    local total_timeout = (ok_su and socketutil and tonumber(socketutil.total_timeout)) or -1
    local start_ts = os.time()
    return function(chunk, err)
        if chunk then
            if total_timeout > 0 and (os.time() - start_ts > total_timeout) then
                return nil, (ok_su and socketutil and socketutil.SINK_TIMEOUT_CODE) or "sink timeout"
            end
            target[#target + 1] = chunk
        end
        return 1, err
    end
end

local FALLBACK_CATALOG_URL = "https://raw.githubusercontent.com/ultimatejimmy/storefront.koplugin/main/catalog.json"

local function requestOnceWithRedirects(target_url, sink_fn, extra_headers)
    local socketutil = require("socketutil")
    local current_url = target_url
    local max_redirects = 5
    local redirect_count = 0

    while redirect_count < max_redirects do
        local max_retries = 3
        local attempt = 0
        local last_res_code, last_headers_res, last_ok_req

        while attempt < max_retries do
            attempt = attempt + 1
            local is_https = current_url:match("^https://") ~= nil
            local http_req = getHttpModule(current_url)
            local headers = {
                ["Accept"] = "application/json",
                ["User-Agent"] = USER_AGENT,
            }
            if extra_headers then
                for k, v in pairs(extra_headers) do
                    headers[k] = v
                end
            end

            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT or 15, socketutil.FILE_TOTAL_TIMEOUT or 30)
            local sink = sink_fn()
            if not sink then
                socketutil:reset_timeout()
                return false, "failed to create sink", nil
            end

            local total_to = tonumber(socketutil.total_timeout) or 30
            local start_ts = os.time()
            local guarded_sink = function(chunk, src_err)
                if total_to > 0 and (os.time() - start_ts > total_to) then
                    return nil, socketutil.SINK_TIMEOUT_CODE or "sink timeout"
                end
                return sink(chunk, src_err)
            end

            local ok_req, res_code, response_headers = pcall(function()
                local params = {
                    url = current_url,
                    method = "GET",
                    headers = headers,
                    sink = guarded_sink,
                }
                if not is_https then params.redirect = true end
                local _, c, h = http_req.request(params)
                return c, h
            end)
            socketutil:reset_timeout()

            last_ok_req = ok_req
            last_res_code = res_code
            last_headers_res = response_headers

            local code = tonumber(res_code) or 0
            if ok_req and (code == 200 or code == 304) then
                return true, code, response_headers
            elseif ok_req and (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) then
                break
            elseif ok_req and (code == 404 or code == 403 or code == 410) then
                break
            end
        end

        local code = tonumber(last_res_code) or 0
        if last_ok_req and (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) then
            local location = (type(last_headers_res) == "table") and (last_headers_res.location or last_headers_res.Location)
            if location and location ~= "" then
                if not location:match("^https?://") then
                    local scheme_host = current_url:match("^(https?://[^/]+)")
                    if scheme_host then
                        if location:sub(1,1) == "/" then
                            current_url = scheme_host .. location
                        else
                            current_url = scheme_host .. "/" .. location
                        end
                    end
                else
                    current_url = location
                end
                redirect_count = redirect_count + 1
            else
                return false, last_res_code, last_headers_res
            end
        else
            return false, last_res_code, last_headers_res
        end
    end
    return false, "too many redirects", nil
end

-- Skips the CDN while it is marked unreachable, and marks it so after a
-- connection failure; every other URL is requested exactly as before.
local function requestWithRedirects(target_url, sink_fn, extra_headers)
    if Mirrors.isCdn(target_url) and not Mirrors.cdnAvailable() then
        return false, 0, nil
    end
    local ok, code, headers = requestOnceWithRedirects(target_url, sink_fn, extra_headers)
    if not ok then Mirrors.noteFailure(target_url, code) end
    return ok, code, headers
end

--- Like saveEtag, for numbers: goes through the parent when in the subprocess.
local function saveNumber(key, value)
    if CatalogClient._count_sink then
        CatalogClient._count_sink[key] = string.format("%.0f", value)
        return
    end
    StorefrontSettings:saveSetting(key, value)
    StorefrontSettings:flush()
end

-- A mismatch is shown as invalid only after this many checks in a row, spread
-- over at least this long. GitHub Pages caches files for 10 minutes, so right
-- after a rebuild it can serve a new catalog with the previous signature.
local MISMATCH_CHECKS = 3
local MISMATCH_SECONDS = 30 * 60

--- Records a mismatch. Returns true once it has lasted too long to be caching.
local function mismatchPersists(prefix)
    local now = os.time()
    local count = (tonumber(StorefrontSettings:readSetting(prefix .. "mismatch_count")) or 0) + 1
    local since = tonumber(StorefrontSettings:readSetting(prefix .. "mismatch_since")) or 0
    -- Start over on the first mismatch, or if the device clock went backwards.
    if count == 1 or since > now then
        count, since = 1, now
        saveNumber(prefix .. "mismatch_since", since)
    end
    saveNumber(prefix .. "mismatch_count", count)
    return count >= MISMATCH_CHECKS and now - since >= MISMATCH_SECONDS
end

--- Checks a catalog's signature and records the result for Settings.
--- Informational for now: nothing is blocked, and no error here affects the fetch.
--- @param kind string "catalog" or "fonts"
local function checkCatalogSignature(catalog_url, catalog_sha256, kind)
    local prefix = kind .. "_sig_"
    local ok, err = pcall(function()
        local Trust = require("storefront_catalog_trust")
        local chunks = {}
        local sig_url = Trust.sigUrlFor(catalog_url)
        if sig_url then
            local req_ok, res_code = requestWithRedirects(sig_url, function()
                chunks = {}
                return newTableSink(chunks)
            end)
            local code = tonumber(res_code)
            if code == 404 then
                chunks = {}
            elseif not (req_ok and code == 200) then
                -- Couldn't ask. Keep the previous result.
                logger.warn("Storefront: could not fetch " .. kind .. " signature", tostring(res_code))
                return
            end
        end

        local started = os.clock()
        local status, info = Trust.verify(catalog_sha256, table.concat(chunks),
            StorefrontSettings:readSetting(prefix .. "last_generated_at"),
            kind == "fonts" and Trust.FONT_KEYS or Trust.KEYS)
        local ms = math.floor((os.clock() - started) * 1000)

        if status == "mismatch" then
            -- Keep showing the previous result until it's clear this isn't caching.
            if mismatchPersists(prefix) then
                saveEtag(prefix .. "status", "invalid")
            end
        else
            saveEtag(prefix .. "status", status)
            saveNumber(prefix .. "mismatch_count", 0)
        end
        saveNumber(prefix .. "check_ms", ms)
        if status == "verified" then
            saveNumber(prefix .. "last_generated_at", info)
        end
        local msg = string.format("Storefront: %s signature %s in %d ms%s", kind, status, ms,
            status == "verified" and "" or (" (" .. tostring(info) .. ")"))
        logger.info(msg)
        if StorefrontLogger then StorefrontLogger.info(msg) end
    end)
    if not ok then
        logger.warn("Storefront: " .. kind .. " signature check failed:", tostring(err))
        saveEtag(prefix .. "status", "error")
    end
end

--- After a failed signature check, download the catalog again even if it hasn't
--- changed: a "not modified" reply would leave the failure showing indefinitely.
local function signatureNeedsRecheck(kind)
    local status = StorefrontSettings:readSetting(kind .. "_sig_status")
    return status == "invalid" or status == "error"
        or (tonumber(StorefrontSettings:readSetting(kind .. "_sig_mismatch_count")) or 0) > 0
end

function CatalogClient.fetchCatalog(url_to_fetch)
    local urls_to_try = {}
    -- Only the official catalog and its official fallback are ever fetched.
    local primary_url = (url_to_fetch == FALLBACK_CATALOG_URL) and FALLBACK_CATALOG_URL or DEFAULT_CATALOG_URL
    table.insert(urls_to_try, primary_url)
    if primary_url ~= FALLBACK_CATALOG_URL then
        table.insert(urls_to_try, FALLBACK_CATALOG_URL)
    end

    local etag = nil
    local cache_peek = Cache.peekCount or Cache.countRepos
    if cache_peek("plugin") > 0 and not signatureNeedsRecheck("catalog") then
        etag = CatalogClient.getStoredEtag()
    end

    local last_err = "No catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        logger.info("Storefront: fetching static catalog from", target_url)
        local response_body = {}
        local sink_fn = function()
            response_body = {}
            return newTableSink(response_body)
        end

        local extra_headers = nil
        if etag and etag ~= "" and target_url == primary_url then
            extra_headers = { ["If-None-Match"] = etag }
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            logger.info("Storefront: catalog unchanged (HTTP 304) from", target_url)
            return "not_modified", nil
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredEtag(new_etag)
            end
            local body = table.concat(response_body)
            local ok_dec, parsed = pcall(json.decode, body)
            if ok_dec and type(parsed) == "table" and parsed.plugins then
                local ok_sha, sha = pcall(function() return require("ffi/sha2").sha256(body) end)
                if ok_sha then checkCatalogSignature(target_url, sha, "catalog") end
                return parsed, nil
            else
                logger.warn("Storefront catalog decode error from", target_url)
                last_err = "JSON decode error"
            end
        else
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            logger.warn("Storefront catalog fetch error from", target_url, err_str)
            last_err = err_str
        end
    end

    return nil, last_err
end

function CatalogClient.updateCacheFromCatalog(catalog_data, is_bundled, preserve_kinds)
    if not catalog_data or type(catalog_data) ~= "table" then
        return false, "invalid catalog format"
    end

    preserve_kinds = type(preserve_kinds) == "table" and preserve_kinds or {}
    local plugins = preserve_kinds.plugin and {} or (catalog_data.plugins or {})
    local patches = preserve_kinds.patch and {} or (catalog_data.patches or {})
    local fonts = preserve_kinds.font and {} or (catalog_data.fonts or {})

    if not preserve_kinds.plugin
       and (#plugins == 0 or (not is_bundled and #plugins < 100 and Cache.countRepos("plugin") >= 100)) then
        local existing_plugins = Cache.listRepos("plugin")
        if existing_plugins and #existing_plugins > 0 then
            logger.warn("Storefront: catalog update has incomplete plugins (#=" .. tostring(#plugins) .. "), preserving " .. tostring(#existing_plugins) .. " cached plugins")
            plugins = existing_plugins
        end
    end

    if not preserve_kinds.patch and #patches == 0 then
        local existing_patches = Cache.listRepos("patch")
        if existing_patches and #existing_patches > 0 then
            patches = existing_patches
        end
    end

    if not preserve_kinds.font and #fonts == 0 then
        local existing_fonts = Cache.listRepos("font")
        if existing_fonts and #existing_fonts > 0 then
            fonts = existing_fonts
        end
    end

    local custom_fetched_at = is_bundled and 0 or nil
    local catalog_gen_ts = tonumber(catalog_data.generated_timestamp) or (is_bundled and 0 or os.time())
    logger.info("Storefront: updating cache from static catalog", "plugins:", #plugins, "patches:", #patches, "fonts:", #fonts, "is_bundled:", tostring(is_bundled))

    if not preserve_kinds.plugin then
        Cache.storeRepos("plugin", plugins, custom_fetched_at, catalog_gen_ts)
    end

    if not preserve_kinds.patch then
        Cache.storeRepos("patch", patches, custom_fetched_at, catalog_gen_ts)
    end

    if not preserve_kinds.font then
        Cache.storeRepos("font", fonts, custom_fetched_at, catalog_gen_ts)
    end

    -- Store patch file metadata for patch repositories
    local has_patch_files = false
    for _, repo in ipairs(patches) do
        local repo_id = tonumber(repo.repo_id or repo.id)
        if repo_id and repo.patch_files and type(repo.patch_files) == "table" then
            local pushed_at = repo.pushed_at or repo.updated_at or ""
            Cache.storePatchFiles(repo_id, repo.patch_files, pushed_at, true)
            has_patch_files = true
        end
    end
    if has_patch_files and Cache.savePatchFiles then
        Cache.savePatchFiles()
    end

    return true, nil
end

function CatalogClient.fetchCatalogToFile(url_to_fetch, dest_path)
    local urls_to_try = {}
    -- Only the official catalog and its official fallback are ever fetched.
    local primary_url = (url_to_fetch == FALLBACK_CATALOG_URL) and FALLBACK_CATALOG_URL or DEFAULT_CATALOG_URL
    table.insert(urls_to_try, primary_url)
    if primary_url ~= FALLBACK_CATALOG_URL then
        table.insert(urls_to_try, FALLBACK_CATALOG_URL)
    end

    local etag = nil
    local cache_peek = Cache.peekCount or Cache.countRepos
    if cache_peek("plugin") > 0 and not signatureNeedsRecheck("catalog") then
        etag = CatalogClient.getStoredEtag()
    end

    local last_err = "No catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        logger.info("Storefront: fetching catalog to file from", target_url)
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                logger.err("Storefront: failed to open dest_path for writing", err)
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local extra_headers = nil
        if etag and etag ~= "" and target_url == primary_url then
            extra_headers = { ["If-None-Match"] = etag }
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            logger.info("Storefront: catalog unchanged (HTTP 304 Not Modified) from", target_url)
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredEtag(new_etag)
            end
            local sha = require("storefront_verify").hashFile(dest_path, "sha256")
            if sha then checkCatalogSignature(target_url, sha, "catalog") end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            logger.warn("Storefront catalog fetch to file error from", target_url, err_str)
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.fetchScreensaverCatalogToFile(dest_path)
    local urls_to_try = {
        CDN_SCREENSAVER_CATALOG_URL,
        DEFAULT_SCREENSAVER_CATALOG_URL,
        FALLBACK_SCREENSAVER_CATALOG_URL,
        LEGACY_SCREENSAVER_CATALOG_URL,
    }

    local final_cat_path = DataStorage:getDataDir() .. "/cache/storefront_screensavers_catalog.json"
    local etag = nil
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(final_cat_path, "mode") == "file" then
        etag = CatalogClient.getStoredScreensaverEtag()
    end

    local last_err = "No screensaver catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local extra_headers = nil
        if etag and etag ~= "" and target_url == urls_to_try[1] then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching screensaver catalog to file from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching screensavers catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                logger.err("Storefront: failed to open dest_path for screensaver writing", err)
                if StorefrontLogger then StorefrontLogger.err("Storefront: failed to open dest_path for screensaver writing: " .. tostring(err)) end
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            logger.info("Storefront: screensaver catalog unchanged (HTTP 304 Not Modified) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified)") end
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredScreensaverEtag(new_etag)
            end
            if StorefrontLogger then StorefrontLogger.info("Storefront: screensavers catalog downloaded successfully (HTTP 200)") end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            local is_last_url = (target_url == urls_to_try[#urls_to_try])
            local log_fn = is_last_url and logger.warn or logger.info
            log_fn("Storefront: screensaver catalog fetch error from", target_url, err_str)
            if StorefrontLogger then (is_last_url and StorefrontLogger.warn or StorefrontLogger.info)("Storefront: screensavers catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(err_str)) end
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.fetchReaderBackdropCatalogToFile(dest_path)
    local urls_to_try = {
        CDN_RB_CATALOG_URL,
        DEFAULT_RB_CATALOG_URL,
        FALLBACK_RB_CATALOG_URL,
    }

    local final_cat_path = DataStorage:getDataDir() .. "/cache/storefront_readerbackdrop_catalog.json"
    local etag = nil
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(final_cat_path, "mode") == "file" then
        etag = CatalogClient.getStoredReaderBackdropEtag()
    end

    local last_err = "No ReaderBackdrop catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local extra_headers = nil
        if etag and etag ~= "" and target_url == urls_to_try[1] then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching ReaderBackdrop catalog to file from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching ReaderBackdrop catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                logger.err("Storefront: failed to open dest_path for RB catalog writing", err)
                if StorefrontLogger then StorefrontLogger.err("Storefront: failed to open dest_path for RB catalog writing: " .. tostring(err)) end
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            logger.info("Storefront: ReaderBackdrop catalog unchanged (HTTP 304 Not Modified) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: ReaderBackdrop catalog unchanged (HTTP 304 Not Modified)") end
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredReaderBackdropEtag(new_etag)
            end
            if StorefrontLogger then StorefrontLogger.info("Storefront: ReaderBackdrop catalog downloaded successfully (HTTP 200)") end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            local is_last_url = (target_url == urls_to_try[#urls_to_try])
            local log_fn = is_last_url and logger.warn or logger.info
            log_fn("Storefront: ReaderBackdrop catalog fetch error from", target_url, err_str)
            if StorefrontLogger then (is_last_url and StorefrontLogger.warn or StorefrontLogger.info)("Storefront: ReaderBackdrop catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(err_str)) end
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.fetchCollectionsCatalogToFile(dest_path)
    local urls_to_try = {
        CDN_COLLECTIONS_CATALOG_URL,
        DEFAULT_COLLECTIONS_CATALOG_URL,
        FALLBACK_COLLECTIONS_CATALOG_URL,
    }

    local final_cat_path = DataStorage:getDataDir() .. "/cache/storefront_collections_catalog.json"
    local etag = nil
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(final_cat_path, "mode") == "file" then
        etag = CatalogClient.getStoredCollectionsEtag()
    end

    local last_err = "No collections catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local extra_headers = nil
        if etag and etag ~= "" and target_url == urls_to_try[1] then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching collections catalog to file from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching collections catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                logger.err("Storefront: failed to open dest_path for collections writing", err)
                if StorefrontLogger then StorefrontLogger.err("Storefront: failed to open dest_path for collections writing: " .. tostring(err)) end
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            logger.info("Storefront: collections catalog unchanged (HTTP 304 Not Modified) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: collections catalog unchanged (HTTP 304 Not Modified)") end
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredCollectionsEtag(new_etag)
            end
            if StorefrontLogger then StorefrontLogger.info("Storefront: collections catalog downloaded successfully (HTTP 200)") end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            local is_last_url = (target_url == urls_to_try[#urls_to_try])
            local log_fn = is_last_url and logger.warn or logger.info
            log_fn("Storefront: collections catalog fetch error from", target_url, err_str)
            if StorefrontLogger then (is_last_url and StorefrontLogger.warn or StorefrontLogger.info)("Storefront: collections catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(err_str)) end
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.hasDedicatedFontsCatalog()
    if _has_dedicated_fonts_cache == true then
        return true
    end
    local final_cat_path = DataStorage:getDataDir() .. "/cache/Storefront/storefront_fonts.json"
    local f = io.open(final_cat_path, "rb")
    if not f then
        return false
    end
    local head = f:read(256) or ""
    local size = f:seek("end") or 0
    local tail = ""
    if size > 128 then
        f:seek("set", size - 128)
        tail = f:read("*all") or ""
    end
    f:close()
    local res = (head:find('"source"%s*:%s*"fonts_lite"') ~= nil)
        or (tail:find('"source"%s*:%s*"fonts_lite"') ~= nil)
    if res then
        _has_dedicated_fonts_cache = true
    end
    return res
end

function CatalogClient.fetchFontsCatalogToFile(dest_path)
    local urls_to_try = {
        DEFAULT_FONTS_CATALOG_URL,
        FALLBACK_FONTS_CATALOG_URL,
    }

    local etag = nil
    if CatalogClient.hasDedicatedFontsCatalog() and not signatureNeedsRecheck("fonts") then
        etag = CatalogClient.getStoredFontsCatalogEtag()
    end

    local last_err = "No fonts catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local extra_headers = nil
        if etag and etag ~= "" and target_url == DEFAULT_FONTS_CATALOG_URL then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching fonts catalog to file from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching fonts catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                logger.err("Storefront: failed to open dest_path for fonts catalog writing", err)
                if StorefrontLogger then StorefrontLogger.err("Storefront: failed to open dest_path for fonts writing: " .. tostring(err)) end
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            logger.info("Storefront: fonts catalog unchanged (HTTP 304 Not Modified) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: fonts catalog unchanged (HTTP 304 Not Modified)") end
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredFontsCatalogEtag(new_etag)
            end
            if StorefrontLogger then StorefrontLogger.info("Storefront: fonts catalog downloaded successfully (HTTP 200)") end
            local sha = require("storefront_verify").hashFile(dest_path, "sha256")
            if sha then checkCatalogSignature(target_url, sha, "fonts") end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            local is_last_url = (target_url == urls_to_try[#urls_to_try])
            local log_fn = is_last_url and logger.warn or logger.info
            log_fn("Storefront: fonts catalog fetch error from", target_url, err_str)
            if StorefrontLogger then (is_last_url and StorefrontLogger.warn or StorefrontLogger.info)("Storefront: fonts catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(err_str)) end
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.hasExtractedFontPreviews()
    if _has_extracted_previews_cache == true then
        return true
    end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if not (ok_lfs and lfs and lfs.attributes and lfs.dir) then
        return false
    end
    local previews_dir = DataStorage:getDataDir() .. "/cache/Storefront/font_previews"
    if lfs.attributes(previews_dir, "mode") ~= "directory" then
        return false
    end
    for entry in lfs.dir(previews_dir) do
        if entry ~= "." and entry ~= ".." then
            local sub = previews_dir .. "/" .. entry
            local mode = lfs.attributes(sub, "mode")
            if mode == "file" and (entry:match("%.ttf$") or entry:match("%.otf$")) then
                _has_extracted_previews_cache = true
                return true
            elseif mode == "directory" then
                for f in lfs.dir(sub) do
                    if f ~= "." and f ~= ".." and (f:match("%.ttf$") or f:match("%.otf$")) then
                        if lfs.attributes(sub .. "/" .. f, "mode") == "file" then
                            _has_extracted_previews_cache = true
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

function CatalogClient.fetchFontPreviewsBundleToFile(dest_path)
    local urls_to_try = {
        DEFAULT_FONT_PREVIEWS_URL,
        FALLBACK_FONT_PREVIEWS_URL,
    }

    local etag = nil
    if CatalogClient.hasExtractedFontPreviews() then
        etag = CatalogClient.getStoredFontPreviewsEtag()
    end
    local last_err = "No font previews URLs attempted"

    for _, target_url in ipairs(urls_to_try) do
        local extra_headers = nil
        if etag and etag ~= "" and target_url == DEFAULT_FONT_PREVIEWS_URL then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching font previews bundle from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching font previews bundle from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end
        local current_file = nil
        local sink_fn = function()
            if current_file then pcall(function() current_file:close() end) end
            os.remove(dest_path)
            local f, err = io.open(dest_path, "wb")
            if not f then
                return nil
            end
            current_file = f
            return require("socketutil").file_sink(f)
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        if current_file then pcall(function() current_file:close() end); current_file = nil end

        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            os.remove(dest_path)
            return true, "not_modified"
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredFontPreviewsEtag(new_etag)
            end
            return true, "updated"
        else
            os.remove(dest_path)
            local err_str = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            last_err = err_str
        end
    end

    return false, last_err
end

function CatalogClient.fetchCollectionsCatalog(url_to_fetch)
    local urls_to_try = url_to_fetch and { url_to_fetch, FALLBACK_COLLECTIONS_CATALOG_URL } or {
        CDN_COLLECTIONS_CATALOG_URL,
        DEFAULT_COLLECTIONS_CATALOG_URL,
        FALLBACK_COLLECTIONS_CATALOG_URL,
    }
    local final_cat_path = DataStorage:getDataDir() .. "/cache/storefront_collections_catalog.json"
    local etag = nil
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(final_cat_path, "mode") == "file" then
        etag = CatalogClient.getStoredCollectionsEtag()
    end

    local last_err = "No collections catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local response_body = {}
        local sink_fn = function()
            response_body = {}
            return newTableSink(response_body)
        end

        local extra_headers = nil
        if etag and etag ~= "" and target_url == urls_to_try[1] then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching collections catalog from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching collections catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            logger.info("Storefront: collections catalog unchanged (HTTP 304) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: collections catalog unchanged (HTTP 304 Not Modified)") end
            return "not_modified", nil
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredCollectionsEtag(new_etag)
            end
            local body = table.concat(response_body)
            local ok_dec, parsed = pcall(json.decode, body)
            if ok_dec and type(parsed) == "table" and parsed.collections then
                if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: collections catalog downloaded and parsed (%d collections)", #parsed.collections)) end
                return parsed.collections, nil
            elseif ok_dec and type(parsed) == "table" then
                if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: collections catalog downloaded and parsed (%d collections)", #parsed)) end
                return parsed, nil
            else
                last_err = "Failed to parse collections catalog JSON"
                if StorefrontLogger then StorefrontLogger.warn("Storefront: failed to parse collections catalog JSON") end
            end
        else
            last_err = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            if StorefrontLogger then StorefrontLogger.warn("Storefront: collections catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(last_err)) end
        end
    end

    -- Fallback to bundled collections.lite.json if remote fetch failed
    local bundled_path = CatalogClient.getBundledCollectionsPath and CatalogClient.getBundledCollectionsPath()
    if bundled_path then
        local f = io.open(bundled_path, "r")
        if f then
            local content = f:read("*all")
            f:close()
            local ok_dec, parsed = pcall(json.decode, content)
            if ok_dec and type(parsed) == "table" then
                local list = parsed.collections or parsed
                if type(list) == "table" and #list > 0 then
                    if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: loaded fallback bundled collections (%d collections)", #list)) end
                    return list, nil
                end
            end
        end
    end

    return nil, last_err
end



function CatalogClient.fetchScreensaverCatalog(url_to_fetch)
    local urls_to_try = url_to_fetch and { url_to_fetch, FALLBACK_SCREENSAVER_CATALOG_URL } or {
        CDN_SCREENSAVER_CATALOG_URL,
        DEFAULT_SCREENSAVER_CATALOG_URL,
        FALLBACK_SCREENSAVER_CATALOG_URL,
    }
    local final_cat_path = DataStorage:getDataDir() .. "/cache/storefront_screensavers_catalog.json"
    local etag = nil
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if ok_lfs and lfs and lfs.attributes and lfs.attributes(final_cat_path, "mode") == "file" then
        etag = CatalogClient.getStoredScreensaverEtag()
    end

    local last_err = "No screensaver catalog URLs attempted"
    for _, target_url in ipairs(urls_to_try) do
        local response_body = {}
        local sink_fn = function()
            response_body = {}
            return newTableSink(response_body)
        end

        local extra_headers = nil
        if etag and etag ~= "" and target_url == urls_to_try[1] then
            extra_headers = { ["If-None-Match"] = etag }
        end

        logger.info("Storefront: fetching screensaver catalog from", target_url)
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: fetching screensavers catalog from " .. tostring(target_url) .. (extra_headers and " (with ETag)" or ""))
        end

        local ok, res_code, res_headers = requestWithRedirects(target_url, sink_fn, extra_headers)
        local code = tonumber(res_code) or 0
        if ok and code == 304 then
            logger.info("Storefront: screensaver catalog unchanged (HTTP 304) from", target_url)
            if StorefrontLogger then StorefrontLogger.info("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified)") end
            return "not_modified", nil
        elseif ok and code == 200 then
            local new_etag = res_headers and (res_headers.etag or res_headers.ETag or res_headers["etag"])
            if type(new_etag) == "string" and new_etag ~= "" then
                CatalogClient.setStoredScreensaverEtag(new_etag)
            end
            local body = table.concat(response_body)
            local ok_dec, parsed = pcall(json.decode, body)
            if ok_dec and type(parsed) == "table" and #parsed > 0 then
                if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: screensavers catalog downloaded and parsed (%d items)", #parsed)) end
                return parsed, nil
            else
                last_err = "Failed to parse screensaver catalog JSON"
                if StorefrontLogger then StorefrontLogger.warn("Storefront: failed to parse screensaver catalog JSON") end
            end
        else
            last_err = tonumber(res_code) and ("HTTP " .. tostring(res_code)) or tostring(res_code)
            if StorefrontLogger then StorefrontLogger.warn("Storefront: screensavers catalog fetch error from " .. tostring(target_url) .. ": " .. tostring(last_err)) end
        end
    end
    return nil, last_err
end

local function safeReplace(src, dest)
    local f_test = io.open(src, "rb")
    if not f_test then return false end
    f_test:close()
    os.remove(dest)
    local ok_ren = os.rename(src, dest)
    if ok_ren then return true end
    -- Fallback if rename fails (e.g. FAT32 lock)
    local sf, s_err = io.open(src, "rb")
    if not sf then return false end
    local df, d_err = io.open(dest, "wb")
    if not df then sf:close(); return false end

    local copy_ok = true
    while copy_ok do
        local chunk = sf:read(16384)
        if not chunk then break end
        copy_ok = df:write(chunk) ~= nil
    end
    copy_ok = copy_ok and df:flush() ~= nil
    sf:close()
    copy_ok = (df:close() ~= nil) and copy_ok
    if not copy_ok then
        -- Never leave a truncated cache file behind; the next read reseeds instead
        os.remove(dest)
        logger.warn("Storefront: failed to copy staged cache file into place:", dest)
        return false
    end
    os.remove(src)
    return true
end

local function catalogPaths()
    local data_dir = DataStorage:getDataDir()
    local staging = data_dir .. "/cache/Storefront/"
    return {
        plugins = { staging .. "storefront_plugins.json.tmp", staging .. "storefront_plugins.json" },
        patches = { staging .. "storefront_patches.json.tmp", staging .. "storefront_patches.json" },
        fonts = { staging .. "storefront_fonts.json.tmp", staging .. "storefront_fonts.json" },
        ss = { staging .. "storefront_screensavers_catalog.json.tmp", data_dir .. "/cache/storefront_screensavers_catalog.json" },
        rb = { staging .. "storefront_readerbackdrop_catalog.json.tmp", data_dir .. "/cache/storefront_readerbackdrop_catalog.json" },
        col = { staging .. "storefront_collections_catalog.json.tmp", data_dir .. "/cache/storefront_collections_catalog.json" },
    }
end

--- Reads which catalogs the child finished, from its "PART <name>" progress lines.
---@param raw_msg string|nil
---@return table finished set of catalog names
local function finishedParts(raw_msg)
    local parts = {}
    for name in tostring(raw_msg or ""):gmatch("\nPART (%w+)") do
        parts[name] = true
    end
    return parts
end

--- Keeps the catalogs a stopped fetch had already finished. Staging files of a catalog
--- without a PART line may be truncated, so those are left for the caller to delete.
---@param raw_msg string|nil what the child wrote before it was stopped
---@return boolean kept_any
function CatalogClient.keepFinishedCatalogs(raw_msg)
    local parts = finishedParts(raw_msg)
    if next(parts) == nil then return false end
    local paths = catalogPaths()
    local kept = {}
    local all_ok = true
    local function keep(name, path)
        if safeReplace(path[1], path[2]) then
            kept[name] = true
        else
            all_ok = false
        end
    end
    if parts.main then
        keep("main", paths.plugins)
        keep("main", paths.patches)
    end
    -- The main catalog may also have filled in a missing fonts file
    if parts.fonts then
        keep("fonts", paths.fonts)
    elseif parts.main and safeReplace(paths.fonts[1], paths.fonts[2]) then
        kept.fonts = true
    end
    for _, name in ipairs({ "ss", "rb", "col" }) do
        if parts[name] then keep(name, paths[name]) end
    end
    -- An ETag without its file would make the server say "not modified" forever
    if all_ok then CatalogClient.applyEtagsFromChildMsg(raw_msg) end

    if kept.main or kept.fonts then
        if kept.fonts then _has_dedicated_fonts_cache = nil end
        Cache.invalidate()
    end
    if parts.fonts and not parts.fp then setFontPreviewsPending(true) end
    if parts.fp then
        _has_extracted_previews_cache = nil
        setFontPreviewsPending(false)
    end
    if kept.ss or kept.rb then
        if kept.ss then CatalogClient.setLastFetchedScreensavers(os.time()) end
        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
        if ok_ss and StorefrontScreensavers and StorefrontScreensavers.invalidateMemCache then
            StorefrontScreensavers.invalidateMemCache()
        end
    end
    if kept.col then
        CatalogClient.setLastFetchedCollections(os.time())
        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
        if ok_ss and StorefrontScreensavers and StorefrontScreensavers.invalidateCollectionsMemCache then
            StorefrontScreensavers.invalidateCollectionsMemCache()
        end
    end

    local names = {}
    for name in pairs(kept) do names[#names + 1] = name end
    table.sort(names)
    if StorefrontLogger then
        StorefrontLogger.info("Storefront: catalog fetch stopped early, kept finished catalogs: " .. table.concat(names, ", "))
    end
    return #names > 0
end

--- Logs free memory and this process's private memory, to show which stage of a refresh
--- costs the most on a device that closes during one (#5102).
---@param stage string
local function logMemory(stage)
    if not StorefrontLogger then return end
    pcall(function()
        local mem = require("storefront_utils").getMemoryInfo()
        local private_kb = nil
        local f = io.open("/proc/self/statm", "r")
        if f then
            local _, resident, shared = f:read("*number", "*number", "*number")
            f:close()
            if resident then private_kb = math.max(0, resident - (shared or 0)) * 4 end -- 4 KB pages
        end
        StorefrontLogger.info(string.format("Storefront: catalog refresh [%s]: %s KB free, %s KB private",
            stage, tostring(mem and mem.available_kb), tostring(private_kb)))
    end)
end

function CatalogClient.cancelAsyncFetch()
    local UIManager = require("ui/uimanager")
    if CatalogClient._poll_func then
        UIManager:unschedule(CatalogClient._poll_func)
        CatalogClient._poll_func = nil
    end
    if CatalogClient._async_pid then
        local pid = CatalogClient._async_pid
        CatalogClient._async_pid = nil
        local ok_ffi, ffiutil = pcall(require, "ffi/util")
        if not ok_ffi then ok_ffi, ffiutil = pcall(require, "ffiutil") end
        if ok_ffi and ffiutil then
            if ffiutil.terminateSubProcess then
                pcall(ffiutil.terminateSubProcess, pid)
            end
            if ffiutil.isSubProcessDone then
                pcall(ffiutil.isSubProcessDone, pid, true)
            end
        end
    end
    if CatalogClient._poll_fd then
        local fd = CatalogClient._poll_fd
        CatalogClient._poll_fd = nil
        pcall(function()
            local ok_ffi, ffiutil = pcall(require, "ffi/util")
            if not ok_ffi then ok_ffi, ffiutil = pcall(require, "ffiutil") end
            if ok_ffi and ffiutil then
                local read_fn = ffiutil.readAllFromFD or ffiutil.readFromFD
                local ok_read, raw_msg = false, nil
                if read_fn then ok_read, raw_msg = pcall(read_fn, fd) end
                if ok_read and type(raw_msg) == "string" then
                    CatalogClient.keepFinishedCatalogs(raw_msg)
                end
            end
        end)
    end

    pcall(function()
        local DataStorage = require("datastorage")
        local cache_dir = DataStorage:getDataDir() .. "/cache/Storefront"
        os.remove(cache_dir .. "/catalog_download.json.tmp")
        os.remove(cache_dir .. "/fonts_download.json.tmp")
        os.remove(cache_dir .. "/font_previews.zip.tmp")
        os.remove(cache_dir .. "/storefront_plugins.json.tmp")
        os.remove(cache_dir .. "/storefront_patches.json.tmp")
        os.remove(cache_dir .. "/storefront_fonts.json.tmp")
        os.remove(cache_dir .. "/storefront_screensavers_catalog.json.tmp")
        os.remove(cache_dir .. "/storefront_readerbackdrop_catalog.json.tmp")
        os.remove(cache_dir .. "/storefront_collections_catalog.json.tmp")
    end)
end
CatalogClient.cancelCatalogFetch = CatalogClient.cancelAsyncFetch

function CatalogClient.isRefreshing()
    if CatalogClient._async_pid then
        return true
    end
    return false
end

function CatalogClient.processCatalogDataToStaging(catalog_data, staging_plugins_file, staging_patches_file, staging_fonts_file, is_bundled)
    if not catalog_data or type(catalog_data) ~= "table" then
        return false, "invalid catalog format"
    end
    
    -- Bundled data is stale: fetched_at = 0 makes the next freshness check refetch (same as updateCacheFromCatalog)
    local fetched_at = is_bundled and 0 or os.time()

    local function getOwnerLogin(owner)
        if type(owner) == "string" then return owner
        elseif type(owner) == "table" and owner.login then return tostring(owner.login)
        end
        return ""
    end

    -- 1. Plugins Stage: process and write first, then release
    local plugins = catalog_data.plugins or {}
    if #plugins == 0 or (not is_bundled and #plugins < 100) then
        local bundled_path = CatalogClient.getBundledCatalogPath()
        if bundled_path then
            local bf = io.open(bundled_path, "rb")
            if bf then
                local bc = bf:read("*all")
                bf:close()
                local ok_b, bundled = pcall(json.decode, bc)
                bc = nil
                if ok_b and type(bundled) == "table" and type(bundled.plugins) == "table" and #bundled.plugins > #plugins then
                    logger.warn("Storefront: incoming plugins (#=" .. tostring(#plugins) .. ") low, falling back to bundled plugins (" .. tostring(#bundled.plugins) .. ")")
                    plugins = bundled.plugins
                end
                bundled = nil
                collectgarbage("collect")
            end
        end
        if #plugins == 0 or (not is_bundled and #plugins < 100) then
            local cache_dir = DataStorage:getDataDir() .. "/cache/Storefront"
            local existing_plugins_file = cache_dir .. "/storefront_plugins.json"
            local ef = io.open(existing_plugins_file, "rb")
            if ef then
                local ec = ef:read("*all")
                ef:close()
                local ok_e, existing = pcall(json.decode, ec)
                ec = nil
                if ok_e and type(existing) == "table" and type(existing.repos) == "table" and #existing.repos > #plugins then
                    logger.warn("Storefront: incoming plugins (#=" .. tostring(#plugins) .. ") low, preserving existing cached plugins (" .. tostring(#existing.repos) .. ")")
                    plugins = existing.repos
                end
                existing = nil
                collectgarbage("collect")
            end
        end
    end
    local plugin_list = {}
    for _, repo in ipairs(plugins) do
        local version = repo.version or (repo.latest_release and repo.latest_release.tag_name) or repo.release_tag_name or repo.tag_name
        table.insert(plugin_list, {
            repo_id = tonumber(repo.id or repo.repo_id) or 0,
            kind = "plugin",
            name = tostring(repo.name or ""),
            owner = getOwnerLogin(repo.owner),
            full_name = tostring(repo.full_name or ""),
            description = repo.description ~= json.null and tostring(repo.description or "") or "",
            stars = tonumber(repo.stargazers_count) or tonumber(repo.stars) or 0,
            language = repo.language ~= json.null and tostring(repo.language or "") or "",
            homepage = repo.homepage ~= json.null and tostring(repo.homepage or "") or "",
            version = version,
            latest_release = repo.latest_release,
            user_thumbs_up = tonumber(repo.user_thumbs_up or (repo.data and repo.data.user_thumbs_up)) or 0,
            user_thumbs_down = tonumber(repo.user_thumbs_down or (repo.data and repo.data.user_thumbs_down)) or 0,
            wilson_score = tonumber(repo.wilson_score or (repo.data and repo.data.wilson_score)) or 0,
            downloads = tonumber(repo.downloads or (repo.data and repo.data.downloads)) or 0,
            fetched_at = fetched_at,
            data = repo,
        })
    end
    catalog_data.plugins = nil
    plugins = nil

    if CatalogClient._count_sink then
        CatalogClient._count_sink["cached_plugin_count"] = #plugin_list
    end
    local catalog_gen_ts = tonumber(catalog_data.generated_timestamp) or fetched_at
    local plugin_data = { fetched_at = fetched_at, generated_timestamp = catalog_gen_ts, repos = plugin_list }
    local ok_p, ser_p = pcall(json.encode, plugin_data)
    plugin_list = nil
    plugin_data = nil
    if not ok_p then return false, "plugin json encode failed" end
    local ok_wp, err_wp = writeChecked(staging_plugins_file, ser_p)
    ser_p = nil
    if not ok_wp then return false, "failed to write staging plugins: " .. tostring(err_wp) end
    collectgarbage("collect")

    -- 2. Patches Stage: process and write second, then release
    local patches = catalog_data.patches or {}
    if #patches == 0 then
        local bundled_path = CatalogClient.getBundledCatalogPath()
        if bundled_path then
            local bf = io.open(bundled_path, "rb")
            if bf then
                local bc = bf:read("*all")
                bf:close()
                local ok_b, bundled = pcall(json.decode, bc)
                bc = nil
                if ok_b and type(bundled) == "table" and type(bundled.patches) == "table" and #bundled.patches > 0 then
                    patches = bundled.patches
                end
                bundled = nil
                collectgarbage("collect")
            end
        end
        if #patches == 0 then
            local cache_dir = DataStorage:getDataDir() .. "/cache/Storefront"
            local existing_patches_file = cache_dir .. "/storefront_patches.json"
            local ef = io.open(existing_patches_file, "rb")
            if ef then
                local ec = ef:read("*all")
                ef:close()
                local ok_e, existing = pcall(json.decode, ec)
                ec = nil
                if ok_e and type(existing) == "table" and type(existing.repos) == "table" and #existing.repos > 0 then
                    patches = existing.repos
                end
                existing = nil
                collectgarbage("collect")
            end
        end
    end

    local patch_list = {}
    for _, repo in ipairs(patches) do
        local repo_id = tonumber(repo.id or repo.repo_id) or 0
        local record = {
            repo_id = repo_id,
            kind = "patch",
            name = tostring(repo.name or ""),
            owner = getOwnerLogin(repo.owner),
            full_name = tostring(repo.full_name or ""),
            description = repo.description ~= json.null and tostring(repo.description or "") or "",
            stars = tonumber(repo.stargazers_count) or tonumber(repo.stars) or 0,
            language = repo.language ~= json.null and tostring(repo.language or "") or "",
            homepage = repo.homepage ~= json.null and tostring(repo.homepage or "") or "",
            user_thumbs_up = tonumber(repo.user_thumbs_up or (repo.data and repo.data.user_thumbs_up)) or 0,
            user_thumbs_down = tonumber(repo.user_thumbs_down or (repo.data and repo.data.user_thumbs_down)) or 0,
            wilson_score = tonumber(repo.wilson_score or (repo.data and repo.data.wilson_score)) or 0,
            downloads = tonumber(repo.downloads or (repo.data and repo.data.downloads)) or 0,
            fetched_at = fetched_at,
            data = repo,
            patch_files = {},
        }
        if repo.patch_files and type(repo.patch_files) == "table" then
            local pushed_at = repo.pushed_at or repo.updated_at or ""
            local patch_files = {}
            for _, entry in ipairs(repo.patch_files) do
                table.insert(patch_files, {
                    path = tostring(entry.path or ""),
                    filename = tostring(entry.filename or ""),
                    branch = tostring(entry.branch or ""),
                    sha = tostring(entry.sha or ""),
                    size = tonumber(entry.size) or 0,
                    download_url = tostring(entry.download_url or ""),
                    fetched_at = fetched_at,
                    source_pushed_at = tostring(pushed_at),
                })
            end
            record.patch_files = patch_files
        end
        table.insert(patch_list, record)
    end
    catalog_data.patches = nil
    patches = nil

    if CatalogClient._count_sink then
        CatalogClient._count_sink["cached_patch_count"] = #patch_list
    end
    local patch_data = { fetched_at = fetched_at, repos = patch_list }
    local ok_pt, ser_pt = pcall(json.encode, patch_data)
    patch_list = nil
    patch_data = nil
    if not ok_pt then return false, "patch json encode failed" end
    local ok_wpt, err_wpt = writeChecked(staging_patches_file, ser_pt)
    ser_pt = nil
    if not ok_wpt then return false, "failed to write staging patches: " .. tostring(err_wpt) end
    collectgarbage("collect")

    -- 3. Fonts Stage: process and write third, then release
    local fonts = {}
    if catalog_data.fonts and type(catalog_data.fonts) == "table" and #catalog_data.fonts > 0 then
        fonts = catalog_data.fonts
    end
    if #fonts == 0 then
        local cache_dir = DataStorage:getDataDir() .. "/cache/Storefront"
        local existing_fonts_file = cache_dir .. "/storefront_fonts.json"
        local ef = io.open(existing_fonts_file, "rb")
        if ef then
            local ec = ef:read("*all")
            ef:close()
            local ok_e, existing = pcall(json.decode, ec)
            ec = nil
            if ok_e and type(existing) == "table" and type(existing.repos) == "table" and #existing.repos > 0 then
                fonts = existing.repos
            end
            existing = nil
            collectgarbage("collect")
        end
    end
    if #fonts == 0 then
        local bundled_path = CatalogClient.getBundledCatalogPath()
        if bundled_path then
            local bf = io.open(bundled_path, "rb")
            if bf then
                local bc = bf:read("*all")
                bf:close()
                local ok_b, bundled = pcall(json.decode, bc)
                bc = nil
                if ok_b and type(bundled) == "table" and type(bundled.fonts) == "table" then
                    fonts = bundled.fonts
                end
                bundled = nil
                collectgarbage("collect")
            end
        end
    end
    catalog_data.fonts = nil

    if staging_fonts_file then
        local ok_f_stage, err_f_stage = CatalogClient.processFontsDataToStaging(fonts, staging_fonts_file, fetched_at)
        fonts = nil
        if not ok_f_stage then return false, err_f_stage end
    else
        fonts = nil
    end

    return true, nil
end

function CatalogClient.processFontsDataToStaging(fonts, staging_fonts_file, fetched_at)
    if not staging_fonts_file or type(fonts) ~= "table" then
        return false, "invalid fonts staging args"
    end
    local function getOwner(owner)
        if type(owner) == "table" then return tostring(owner.login or "") end
        return tostring(owner or "")
    end
    fetched_at = tonumber(fetched_at) or os.time()
    local font_list = {}
    for _, repo in ipairs(fonts) do
        table.insert(font_list, {
            repo_id = tonumber(repo.id or repo.repo_id) or 0,
            kind = "font",
            name = tostring(repo.name or ""),
            font_family = tostring(repo.font_family or repo.name or ""),
            font_file = tostring(repo.font_file or ""),
            owner = getOwner(repo.owner),
            full_name = tostring(repo.full_name or ""),
            description = repo.description ~= json.null and tostring(repo.description or "") or "",
            category = tostring(repo.category or "Serif"),
            scripts = type(repo.scripts) == "table" and repo.scripts or nil,
            license = tostring(repo.license or "OFL"),
            stars = tonumber(repo.stargazers_count) or tonumber(repo.stars) or 0,
            downloads = tonumber(repo.downloads) or 0,
            download_url = tostring(repo.download_url or ""),
            digest = type(repo.digest) == "string" and repo.digest or nil,
            html_url = tostring(repo.html_url or ""),
            fetched_at = fetched_at,
            data = repo,
        })
    end

    if CatalogClient._count_sink then
        CatalogClient._count_sink["cached_font_count"] = #font_list
    end
    local font_data = { fetched_at = fetched_at, source = "fonts_lite", repos = font_list }
    local ok_f, ser_f = pcall(json.encode, font_data)
    font_list = nil
    font_data = nil
    if not ok_f then return false, "font json encode failed" end
    local ok_wf, err_wf = writeChecked(staging_fonts_file, ser_f)
    ser_f = nil
    if not ok_wf then return false, "failed to write staging fonts: " .. tostring(err_wf) end
    collectgarbage("collect")
    return true, nil
end

function CatalogClient.extractFontPreviewsArchive(bundle_path, target_dir)
    if not bundle_path or bundle_path == "" then return false end
    target_dir = target_dir or (DataStorage:getDataDir() .. "/cache/Storefront/font_previews")
    local util = require("util")
    local ok_arch, Archiver = pcall(require, "ffi/archiver")
    if not (ok_arch and Archiver and Archiver.Reader) then
        return false
    end
    local Guard = require("storefront_extract_guard")
    local extracted_any = false
    pcall(function()
        local reader = Archiver.Reader:new()
        if reader and reader:open(bundle_path) then
            util.makePath(target_dir)
            for entry in reader:iterate() do
                if entry.mode == "file" then
                    local f_path = entry.path
                    if (f_path:match("%.ttf$") or f_path:match("%.otf$")) and Guard.isSafeRelPath(f_path) then
                        local dst_sub = target_dir .. "/" .. f_path
                        local parent = dst_sub:match("^(.*)/")
                        if parent and parent ~= "" then util.makePath(parent) end
                        if reader:extractToPath(entry.path, dst_sub) then
                            extracted_any = true
                        end
                    end
                end
            end
            reader:close()
        end
    end)
    if extracted_any then
        _has_extracted_previews_cache = true
    end
    return extracted_any
end

--- Refreshes every catalog in a child process. Catalogs are downloaded and checked one at
--- a time, and each finished one is kept even if a later one fails or the child is stopped.
---@param url_to_fetch string|nil
---@param callback function|nil function(ok, status_or_err)
---@param is_background boolean|nil Automatic refresh: respects low memory and the wait after a crash
---@param opts table|nil { font_previews?: boolean } Automatic refreshes skip the font previews bundle unless set
function CatalogClient.fetchAndUpdateCacheAsync(url_to_fetch, callback, is_background, opts)
    local GitHub = require("storefront_net_github")
    if GitHub and GitHub.isDirectApiEnabled and GitHub.isDirectApiEnabled() then
        logger.info("Storefront: skipping background catalog update because Direct API mode is active")
        if callback then callback(false, "Direct API mode active") end
        return
    end

    local want_previews = not is_background or (opts ~= nil and opts.font_previews == true)

    if is_background and CatalogClient.isWaitingAfterCrash() then
        logger.info("Storefront: skipping automatic catalog refresh, KOReader closed unexpectedly during the last one")
        if callback then callback(false, "waiting_after_crash") end
        return
    end

    if is_background then
        local StorefrontUtils = require("storefront_utils")
        local is_low, avail_kb = StorefrontUtils.isLowMemory()
        if is_low then
            local ok_cond, Conductor = pcall(require, "storefront_conductor")
            if ok_cond and Conductor and Conductor.reclaimMemory then
                Conductor.reclaimMemory("soft", "storefront")
                is_low, avail_kb = StorefrontUtils.isLowMemory()
            end
        end
        if is_low then
            local msg = string.format("Storefront: available memory is critically low (%d KB), skipping background catalog fetch to prevent OOM", avail_kb or 0)
            logger.warn(msg)
            if StorefrontLogger then StorefrontLogger.warn(msg) end
            if callback then callback(false, "low_memory") end
            return
        end
    end

    local ok_dev, Device = pcall(require, "device")
    if ok_dev and Device and ((Device.isSuspended and Device:isSuspended()) or Device.screen_saver_mode) then
        logger.info("Storefront: skipping catalog fetch because device is suspended or in screensaver mode")
        if callback then callback(false, "device_suspended") end
        return
    end

    if CatalogClient._async_pid then
        logger.info("Storefront: catalog async fetch already in progress")
        if callback then callback(false, "already in progress") end
        return
    end

    local UIManager = require("ui/uimanager")
    local util = require("util")
    local ok_ffi, ffiutil = pcall(require, "ffi/util")
    if not ok_ffi then ok_ffi, ffiutil = pcall(require, "ffiutil") end

    local target_url = CatalogClient.getCatalogUrl()
    local ss_target_url = DEFAULT_SCREENSAVER_CATALOG_URL
    logger.info("Storefront: starting background catalog fetch from", target_url, "and screensavers from", ss_target_url)
    if StorefrontLogger then
        StorefrontLogger.info(string.format("Storefront: starting background catalog fetch (catalog: %s, screensavers: %s)", tostring(target_url), tostring(ss_target_url)))
    end

    local cache_dir = DataStorage:getDataDir() .. "/cache/Storefront"
    util.makePath(cache_dir)

    local staging_raw_catalog = cache_dir .. "/catalog_download.json.tmp"
    local staging_raw_fonts = cache_dir .. "/fonts_download.json.tmp"
    local staging_plugins_file = cache_dir .. "/storefront_plugins.json.tmp"
    local staging_patches_file = cache_dir .. "/storefront_patches.json.tmp"
    local staging_fonts_file = cache_dir .. "/storefront_fonts.json.tmp"
    local staging_screensavers_file = cache_dir .. "/storefront_screensavers_catalog.json.tmp"
    local staging_rb_file = cache_dir .. "/storefront_readerbackdrop_catalog.json.tmp"
    local staging_collections_file = cache_dir .. "/storefront_collections_catalog.json.tmp"
    local staging_previews_bundle = cache_dir .. "/font_previews.zip.tmp"

    local final_plugins_file = cache_dir .. "/storefront_plugins.json"
    local final_patches_file = cache_dir .. "/storefront_patches.json"
    local final_fonts_file = cache_dir .. "/storefront_fonts.json"
    local final_screensavers_file = DataStorage:getDataDir() .. "/cache/storefront_screensavers_catalog.json"
    local final_rb_file = DataStorage:getDataDir() .. "/cache/storefront_readerbackdrop_catalog.json"
    local final_collections_file = DataStorage:getDataDir() .. "/cache/storefront_collections_catalog.json"

    os.remove(staging_raw_catalog)
    os.remove(staging_raw_fonts)
    os.remove(staging_plugins_file)
    os.remove(staging_patches_file)
    os.remove(staging_fonts_file)
    os.remove(staging_screensavers_file)
    os.remove(staging_rb_file)
    os.remove(staging_collections_file)
    os.remove(staging_previews_bundle)

    if not (ok_ffi and ffiutil and ffiutil.runInSubProcess) then
        logger.warn("Storefront: ffiutil.runInSubProcess unavailable, skipping catalog fetch to avoid blocking the UI thread")
        if callback then callback(false, "subprocess_unavailable") end
        return
    end

    -- Run download AND JSON decoding AND disk writing inside child subprocess
    local pid, parent_read_fd = ffiutil.runInSubProcess(function(pid, child_write_fd)
        CatalogClient._etag_sink = {}
        CatalogClient._count_sink = {}
        local ok, err = xpcall(function()
            collectgarbage("collect")
            logMemory("start")

            -- Tells the parent a catalog is complete, so it survives a later failure.
            -- One write below PIPE_BUF is atomic, so the parent never reads half a line.
            local function finishPart(name, etag_key, ok_part)
                if ok_part then
                    if child_write_fd then
                        ffiutil.writeToFD(child_write_fd, "\nPART " .. name .. CatalogClient.etagsToChildMsg() .. "\n")
                    end
                elseif etag_key then
                    -- Not usable, so its ETag must not be saved either
                    CatalogClient._etag_sink[etag_key] = nil
                end
                logMemory(name)
            end

            local ok_f, f_status_or_err = CatalogClient.fetchFontsCatalogToFile(staging_raw_fonts)
            local fonts_not_mod = (ok_f and f_status_or_err == "not_modified")
            local fonts_proc_ok = false
            if ok_f and f_status_or_err == "updated" then
                local f_fonts = io.open(staging_raw_fonts, "rb")
                if f_fonts then
                    local fonts_content = f_fonts:read("*all")
                    f_fonts:close()
                    os.remove(staging_raw_fonts)
                    local ok_dec_f, parsed_f = pcall(json.decode, fonts_content)
                    fonts_content = nil
                    local fonts_arr = ok_dec_f and type(parsed_f) == "table" and (parsed_f.fonts or parsed_f.repos or (#parsed_f > 0 and parsed_f or nil))
                    if type(fonts_arr) == "table" and #fonts_arr > 0 then
                        fonts_proc_ok = CatalogClient.processFontsDataToStaging(fonts_arr, staging_fonts_file, os.time())
                    end
                    parsed_f = nil
                    fonts_arr = nil
                    collectgarbage("collect")
                end
            else
                os.remove(staging_raw_fonts)
            end
            if ok_f and not fonts_not_mod then finishPart("fonts", FONTS_CATALOG_ETAG_KEY, fonts_proc_ok) end

            local ok_dl, dl_status_or_err = CatalogClient.fetchCatalogToFile(target_url, staging_raw_catalog)
            local main_not_mod = (ok_dl and dl_status_or_err == "not_modified")

            local used_bundled = false
            if not ok_dl and not main_not_mod then
                local cache_peek = Cache.peekCount or Cache.countRepos
                local has_cached_catalog = (cache_peek("plugin") or 0) > 0
                    or (cache_peek("patch") or 0) > 0
                if has_cached_catalog then
                    logger.warn("Storefront: remote catalog download failed (" .. tostring(dl_status_or_err) .. "), preserving populated catalog cache")
                else
                    logger.warn("Storefront: remote catalog download failed (" .. tostring(dl_status_or_err) .. "), attempting fallback to bundled catalog")
                    local bundled_path = CatalogClient.getBundledCatalogPath()
                    if bundled_path then
                        local bf = io.open(bundled_path, "rb")
                        if bf then
                            if writeChecked(staging_raw_catalog, bf:read("*all"), "wb") then
                                ok_dl = true
                                dl_status_or_err = "updated"
                                used_bundled = true
                            end
                            bf:close()
                            collectgarbage("collect")
                        end
                    end
                end
            end

            local main_proc_ok = false
            if ok_dl and dl_status_or_err == "updated" then
                local f = io.open(staging_raw_catalog, "rb")
                if f then
                    local content = f:read("*all")
                    f:close()
                    os.remove(staging_raw_catalog)

                    local ok_dec, parsed = pcall(json.decode, content)
                    content = nil
                    collectgarbage("collect")

                    if ok_dec and type(parsed) == "table" then
                        local has_existing_fonts = false
                        local ok_lfs_f, lfs_f = pcall(require, "libs/libkoreader-lfs")
                        if not ok_lfs_f then ok_lfs_f, lfs_f = pcall(require, "lfs") end
                        if ok_lfs_f and lfs_f and lfs_f.attributes and lfs_f.attributes(final_fonts_file, "mode") == "file" then
                            has_existing_fonts = true
                        end
                        local fonts_target = (not fonts_proc_ok and not fonts_not_mod and not has_existing_fonts) and staging_fonts_file or nil
                        local ok_proc, proc_err = CatalogClient.processCatalogDataToStaging(parsed, staging_plugins_file, staging_patches_file, fonts_target, used_bundled)
                        parsed = nil
                        collectgarbage("collect")
                        if ok_proc then
                            main_proc_ok = true
                        else
                            logger.warn("Storefront: failed to process catalog data to staging:", proc_err)
                        end
                    end
                end
            end

            -- The bundled list is a stopgap, so it is not reported as a finished catalog
            if ok_dl and not main_not_mod and not used_bundled then finishPart("main", CATALOG_ETAG_KEY, main_proc_ok) end

            local ok_ss, ss_status_or_err = CatalogClient.fetchScreensaverCatalogToFile(staging_screensavers_file)
            local ss_not_mod = (ok_ss and ss_status_or_err == "not_modified")
            local ss_proc_ok = false
            if ok_ss and ss_status_or_err == "updated" then
                local f_ss = io.open(staging_screensavers_file, "rb")
                if f_ss then
                    local ss_content = f_ss:read("*all")
                    f_ss:close()
                    local ok_dec_ss, parsed_ss = pcall(json.decode, ss_content)
                    ss_content = nil
                    if ok_dec_ss and type(parsed_ss) == "table" and #parsed_ss > 0 then
                        ss_proc_ok = true
                        if CatalogClient._count_sink then
                            CatalogClient._count_sink["cached_screensaver_count"] = #parsed_ss
                        end
                    else
                        os.remove(staging_screensavers_file)
                    end
                    parsed_ss = nil
                    collectgarbage("collect")
                end
            end

            if ok_ss and not ss_not_mod then finishPart("ss", SCREENSAVER_CATALOG_ETAG_KEY, ss_proc_ok) end

            -- The unified screensaver catalog already holds every ReaderBackdrop item
            local rb_skipped = CatalogClient.fileIncludesReaderBackdrop(ss_proc_ok and staging_screensavers_file or final_screensavers_file)
            local ok_rb, rb_status_or_err = true, "skipped"
            if not rb_skipped then
                ok_rb, rb_status_or_err = CatalogClient.fetchReaderBackdropCatalogToFile(staging_rb_file)
            end
            local rb_not_mod = rb_skipped or (ok_rb and rb_status_or_err == "not_modified")

            -- Validate RB staging file
            local rb_proc_ok = false
            if ok_rb and rb_status_or_err == "updated" then
                local f_rb = io.open(staging_rb_file, "rb")
                if f_rb then
                    local rb_content = f_rb:read("*all")
                    f_rb:close()
                    local ok_dec_rb, parsed_rb = pcall(json.decode, rb_content)
                    rb_content = nil
                    if ok_dec_rb and type(parsed_rb) == "table" and #parsed_rb > 0 then
                        rb_proc_ok = true
                        if StorefrontLogger then
                            StorefrontLogger.info(string.format("Storefront: ReaderBackdrop catalog validated (%d items)", #parsed_rb))
                        end
                    else
                        os.remove(staging_rb_file)
                    end
                    parsed_rb = nil
                    collectgarbage("collect")
                end
            end

            if ok_rb and not rb_not_mod then finishPart("rb", RB_CATALOG_ETAG_KEY, rb_proc_ok) end

            local ok_col, col_status_or_err = CatalogClient.fetchCollectionsCatalogToFile(staging_collections_file)
            local col_not_mod = (ok_col and col_status_or_err == "not_modified")

            -- Validate Collections staging file
            local col_proc_ok = false
            if ok_col and col_status_or_err == "updated" then
                local f_col = io.open(staging_collections_file, "rb")
                if f_col then
                    local col_content = f_col:read("*all")
                    f_col:close()
                    local ok_dec_col, parsed_col = pcall(json.decode, col_content)
                    col_content = nil
                    if ok_dec_col and type(parsed_col) == "table" then
                        col_proc_ok = true
                        if StorefrontLogger then
                            local c_count = parsed_col.collections and #parsed_col.collections or #parsed_col
                            StorefrontLogger.info(string.format("Storefront: collections catalog validated (%d collections)", c_count))
                        end
                    else
                        os.remove(staging_collections_file)
                    end
                    parsed_col = nil
                    collectgarbage("collect")
                end
            end

            if ok_col and not col_not_mod then finishPart("col", COLLECTIONS_CATALOG_ETAG_KEY, col_proc_ok) end

            local ok_fp, fp_status_or_err = true, "skipped"
            if want_previews then
                ok_fp, fp_status_or_err = CatalogClient.fetchFontPreviewsBundleToFile(staging_previews_bundle)
            end
            local fp_not_mod = (not want_previews) or (ok_fp and fp_status_or_err == "not_modified")

            -- Unpack font previews bundle if updated
            local fp_proc_ok = false
            if ok_fp and fp_status_or_err == "updated" then
                fp_proc_ok = CatalogClient.extractFontPreviewsArchive(staging_previews_bundle, DataStorage:getDataDir() .. "/cache/Storefront/font_previews")
                os.remove(staging_previews_bundle)
                finishPart("fp", FONT_PREVIEWS_ETAG_KEY, fp_proc_ok)
            end

            collectgarbage("collect")

            local res_main = main_proc_ok and (used_bundled and "bundled" or "updated") or (main_not_mod and "not_modified" or ("err:" .. tostring(dl_status_or_err)))
            local res_ss = ss_proc_ok and "updated" or (ss_not_mod and "not_modified" or ("err:" .. tostring(ss_status_or_err)))
            local res_rb = rb_proc_ok and "updated" or (rb_skipped and "skipped") or (rb_not_mod and "not_modified" or ("err:" .. tostring(rb_status_or_err)))
            local res_col = col_proc_ok and "updated" or (col_not_mod and "not_modified" or ("err:" .. tostring(col_status_or_err)))
            local res_fonts = fonts_proc_ok and "updated" or (fonts_not_mod and "not_modified" or ("err:" .. tostring(f_status_or_err)))
            local res_fp = fp_proc_ok and "updated" or (not want_previews and "skipped") or (fp_not_mod and "not_modified" or ("err:" .. tostring(fp_status_or_err)))

            local result_msg
            if main_not_mod and ss_not_mod and rb_not_mod and col_not_mod and fonts_not_mod and fp_not_mod then
                result_msg = "OK_NOT_MODIFIED"
            elseif main_proc_ok or ss_proc_ok or rb_proc_ok or col_proc_ok or fonts_proc_ok or fp_proc_ok then
                result_msg = string.format("OK:main=%s,ss=%s,rb=%s,col=%s,fonts=%s,fp=%s", res_main, res_ss, res_rb, res_col, res_fonts, res_fp)
            -- A skipped catalog says nothing about the server, so it can't make a failed refresh look fine
            elseif main_not_mod or ss_not_mod or (rb_not_mod and not rb_skipped) or col_not_mod or fonts_not_mod
                or (fp_not_mod and want_previews) then
                result_msg = string.format("OK_NOT_MODIFIED:main=%s,ss=%s,rb=%s,col=%s,fonts=%s,fp=%s", res_main, res_ss, res_rb, res_col, res_fonts, res_fp)
            else
                result_msg = "ERR_DOWNLOAD: " .. tostring(dl_status_or_err)
            end
            logMemory("child finished")
            if child_write_fd then ffiutil.writeToFD(child_write_fd, result_msg .. CatalogClient.etagsToChildMsg(), true) end
        end, debug.traceback)

        if not ok then
            if child_write_fd then ffiutil.writeToFD(child_write_fd, "ERR_FATAL: " .. tostring(err), true) end
        end
    end, true)

    if not pid then
        logger.warn("Storefront: failed to launch background process for catalog fetch")
        if StorefrontLogger then StorefrontLogger.warn("Storefront: failed to launch background process for catalog fetch") end
        if callback then callback(false, "Failed to launch background process") end
        return
    end

    CatalogClient._async_pid = pid
    CatalogClient._poll_fd = parent_read_fd

    local poll_attempts = 0
    local MAX_POLL_ATTEMPTS = 120  -- 2-minute hard ceiling
    local poll_func
    poll_func = function()
        local ok_dev, Device = pcall(require, "device")
        if ok_dev and Device and ((Device.isSuspended and Device:isSuspended()) or Device.screen_saver_mode) then
            logger.info("Storefront: device entered suspend during catalog fetch, cancelling subprocess")
            CatalogClient.cancelCatalogFetch()
            if callback then callback(false, "device_suspended") end
            return
        end

        poll_attempts = poll_attempts + 1
        if poll_attempts > MAX_POLL_ATTEMPTS then
            CatalogClient.cancelCatalogFetch()
            logger.warn("Storefront: catalog subprocess timed out after 120s, aborting poll and terminating child")
            if StorefrontLogger then StorefrontLogger.warn("Storefront: catalog subprocess timed out") end
            if callback then callback(false, "subprocess timeout") end
            return
        end

        if CatalogClient._async_pid ~= pid then
            -- Fetch was cancelled or superseded
            if parent_read_fd and CatalogClient._poll_fd == parent_read_fd then
                CatalogClient._poll_fd = nil
                CatalogClient._poll_func = nil
                if ok_ffi and ffiutil then
                    if ffiutil.terminateSubProcess then
                        pcall(ffiutil.terminateSubProcess, pid)
                    end
                    if ffiutil.isSubProcessDone then
                        pcall(ffiutil.isSubProcessDone, pid, true)
                    end
                    local close_func = ffiutil.readAllFromFD or ffiutil.readFromFD
                    if close_func then
                        pcall(close_func, parent_read_fd)
                    end
                end
            end
            return
        end

        if ffiutil.isSubProcessDone(pid) then
            CatalogClient._async_pid = nil
            CatalogClient._poll_func = nil
            CatalogClient._poll_fd = nil

            local read_func = ffiutil.readAllFromFD or ffiutil.readFromFD
            local ok_read, raw_msg = pcall(function()
                if read_func and parent_read_fd then
                    return read_func(parent_read_fd)
                elseif read_func then
                    return read_func(pid)
                end
            end)
            local child_msg = (ok_read and type(raw_msg) == "string" and raw_msg ~= "") and raw_msg or "SUBPROCESS_NO_MSG"
            local parts = finishedParts(child_msg)
            local etag_msg = child_msg
            child_msg = child_msg:gsub("\nPART [^\n]*", ""):gsub("\nETAG [^\n]*", ""):gsub("\nCOUNT [^\n]*", ""):gsub("^\n+", "")
            logger.info("Storefront: catalog subprocess finished with msg:", tostring(child_msg))
            if StorefrontLogger then StorefrontLogger.info("Storefront: catalog subprocess finished with msg: " .. tostring(child_msg)) end

            -- The child died (or hit an error) partway: keep only what it had finished
            if next(parts) ~= nil and not child_msg:find("^OK") then
                if child_msg == "" then child_msg = "SUBPROCESS_NO_MSG" end
                CatalogClient.keepFinishedCatalogs(etag_msg)
                CatalogClient.cancelAsyncFetch() -- deletes the unfinished staging files
                logger.warn("Storefront: catalog subprocess ended early:", child_msg)
                if callback then callback(false, child_msg) end
                return
            end
            CatalogClient.applyEtagsFromChildMsg(etag_msg)
            logMemory("before swap")

            local ok_swap_p = safeReplace(staging_plugins_file, final_plugins_file)
            local ok_swap_pt = safeReplace(staging_patches_file, final_patches_file)
            local ok_swap_f = safeReplace(staging_fonts_file, final_fonts_file)
            local ok_swap_ss = safeReplace(staging_screensavers_file, final_screensavers_file)
            local ok_swap_rb = safeReplace(staging_rb_file, final_rb_file)
            local ok_swap_col = safeReplace(staging_collections_file, final_collections_file)

            if child_msg:find("fonts=updated", 1, true) and child_msg:find("fp=skipped", 1, true) then
                setFontPreviewsPending(true)
            elseif child_msg:find("fp=updated", 1, true) or child_msg:find("fp=not_modified", 1, true)
                or (want_previews and child_msg == "OK_NOT_MODIFIED") then
                setFontPreviewsPending(false)
            end

            local is_ok_not_modified = (child_msg == "OK_NOT_MODIFIED" or child_msg:find("^OK_NOT_MODIFIED") ~= nil)
            local is_ok = (child_msg == "OK" or child_msg:find("^OK") ~= nil)

            -- Bundled fallback: drop the stored ETag so the next fetch can't 304 and freeze the bundled list as fresh.
            -- Cleared here, not in the child: the next fork inherits the parent's in-memory settings.
            if child_msg:find("main=bundled", 1, true) then
                CatalogClient.clearStoredEtag()
            end

            if is_ok_not_modified and not (ok_swap_p or ok_swap_pt or ok_swap_f or ok_swap_ss or ok_swap_rb or ok_swap_col) then
                CatalogClient.setLastFetchedScreensavers(os.time())
                CatalogClient.setLastFetchedCollections(os.time())
                local ok_c, Cache = pcall(require, "storefront_cache")
                if ok_c and Cache and Cache.touchLastFetched then
                    Cache.touchLastFetched(os.time())
                end
                logger.info("Storefront: catalog unchanged (HTTP 304 Not Modified)")
                if StorefrontLogger then
                    StorefrontLogger.info("Storefront: main catalog unchanged (HTTP 304 Not Modified)")
                    local s_count = 0
                    pcall(function()
                        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                        if ok_ss and StorefrontScreensavers and StorefrontScreensavers.getCachedCount then
                            s_count = StorefrontScreensavers.getCachedCount()
                        end
                    end)
                    StorefrontLogger.info(string.format("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified, %d screensavers cached)", s_count))
                end
                CatalogClient.clearCrashWait()
                if callback then callback(true, "not_modified") end
            elseif is_ok and (ok_swap_p or ok_swap_pt or ok_swap_f or ok_swap_ss or ok_swap_rb or ok_swap_col or child_msg:find("fp=updated", 1, true) ~= nil or is_ok_not_modified) then
                if ok_swap_p or ok_swap_pt or ok_swap_f then
                    if ok_swap_f then
                        _has_dedicated_fonts_cache = nil
                    end
                    Cache.invalidate()
                    if StorefrontLogger then StorefrontLogger.info("Storefront: main catalog cache updated and swapped into place") end
                elseif child_msg:find("main=not_modified") or is_ok_not_modified then
                    local ok_c, Cache = pcall(require, "storefront_cache")
                    if ok_c and Cache and Cache.touchLastFetched then
                        Cache.touchLastFetched(os.time())
                    end
                    if StorefrontLogger then StorefrontLogger.info("Storefront: main catalog unchanged (HTTP 304 Not Modified)") end
                end

                if child_msg:find("fp=updated") then
                    _has_extracted_previews_cache = true
                    pcall(function()
                        local ok_sli, StorefrontListItem = pcall(require, "storefront_list_item")
                        if ok_sli and StorefrontListItem and StorefrontListItem.clearFontFacePathCache then
                            StorefrontListItem.clearFontFacePathCache()
                        end
                    end)
                    if StorefrontLogger then StorefrontLogger.info("Storefront: font previews bundle updated and extracted to cache") end
                end

                if ok_swap_ss or ok_swap_rb then
                    CatalogClient.setLastFetchedScreensavers(os.time())
                    local s_count = 0
                    pcall(function()
                        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                        if ok_ss and StorefrontScreensavers then
                            StorefrontScreensavers.invalidateMemCache()
                            if StorefrontScreensavers.getCachedCount then
                                s_count = StorefrontScreensavers.getCachedCount()
                            end
                        end
                    end)
                    if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: screensavers catalog updated (%d screensavers cached)", s_count)) end
                elseif child_msg:find("ss=not_modified") or is_ok_not_modified then
                    CatalogClient.setLastFetchedScreensavers(os.time())
                    local s_count = 0
                    pcall(function()
                        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                        if ok_ss and StorefrontScreensavers and StorefrontScreensavers.getCachedCount then
                            s_count = StorefrontScreensavers.getCachedCount()
                        end
                    end)
                    if StorefrontLogger then StorefrontLogger.info(string.format("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified, %d screensavers cached)", s_count)) end
                elseif child_msg:find("ss=err") then
                    local ss_err_part = child_msg:match("ss=err:([^,;]+)") or "unknown"
                    if StorefrontLogger then StorefrontLogger.warn("Storefront: screensavers catalog update failed: " .. tostring(ss_err_part)) end
                end

                if ok_swap_col then
                    CatalogClient.setLastFetchedCollections(os.time())
                    pcall(function()
                        local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                        if ok_ss and StorefrontScreensavers and StorefrontScreensavers.invalidateCollectionsMemCache then
                            StorefrontScreensavers.invalidateCollectionsMemCache()
                        end
                    end)
                    if StorefrontLogger then StorefrontLogger.info("Storefront: collections catalog swapped into final location") end
                elseif child_msg:find("col=not_modified") or (is_ok_not_modified and not child_msg:find("col=err")) then
                    CatalogClient.setLastFetchedCollections(os.time())
                    if StorefrontLogger then StorefrontLogger.info("Storefront: collections catalog unchanged (HTTP 304 Not Modified)") end
                end

                if ok_swap_rb then
                    if StorefrontLogger then StorefrontLogger.info("Storefront: ReaderBackdrop catalog swapped into final location") end
                elseif child_msg:find("rb=not_modified") or (is_ok_not_modified and not child_msg:find("rb=err")) then
                    if StorefrontLogger then StorefrontLogger.info("Storefront: ReaderBackdrop catalog unchanged (HTTP 304 Not Modified)") end
                elseif child_msg:find("rb=err") then
                    local rb_err_part = child_msg:match("rb=err:([^,;]+)") or "unknown"
                    if StorefrontLogger then StorefrontLogger.warn("Storefront: ReaderBackdrop catalog update failed: " .. tostring(rb_err_part)) end
                end

                collectgarbage("step", 100)
                logger.info("Storefront: background catalog update finished and cache swap complete")
                if StorefrontLogger then StorefrontLogger.info("Storefront: background catalog update finished and cache swap complete") end
                CatalogClient.clearCrashWait()
                logMemory("after swap")
                if callback then callback(true, "updated") end
            else
                os.remove(staging_plugins_file)
                os.remove(staging_patches_file)
                os.remove(staging_fonts_file)
                os.remove(staging_raw_catalog)
                os.remove(staging_screensavers_file)
                os.remove(staging_rb_file)
                os.remove(staging_collections_file)

                local err_msg = "Catalog async fetch failed (msg: " .. tostring(child_msg) .. ")"
                logger.warn("Storefront " .. err_msg .. ", preserving existing catalog cache")
                if StorefrontLogger then StorefrontLogger.warn("Storefront " .. err_msg .. ", preserving existing catalog cache") end

                if callback then callback(false, child_msg or "async fetch failed") end
            end
        else
            UIManager:scheduleIn(1.0, poll_func)
        end
    end

    CatalogClient._poll_func = poll_func
    CatalogClient._poll_fd = parent_read_fd

    UIManager:scheduleIn(1.0, poll_func)
end

function CatalogClient.getBundledCatalogPath()
    local info = debug.getinfo(1, "S")
    local src = (info and info.source) and info.source:gsub("^@", "") or ""
    local dir = src:match("^(.*[/\\])") or ""

    local candidates = {
        dir .. "catalog.json",
        dir .. "../catalog.json",
    }

    local ok_sf, Storefront = pcall(require, "main")
    local instance_path = (ok_sf and Storefront and Storefront.instance and Storefront.instance.path) or nil
    if instance_path then
        table.insert(candidates, instance_path .. "/catalog.json")
        table.insert(candidates, instance_path .. "/storefront.koplugin/catalog.json")
    end

    local ok_pp, PluginPaths = pcall(require, "storefront_plugin_paths")
    if ok_pp and PluginPaths and PluginPaths.getLookupPaths then
        local lookup_paths = PluginPaths.getLookupPaths() or {}
        for _, p in ipairs(lookup_paths) do
            table.insert(candidates, p .. "/storefront.koplugin/catalog.json")
            table.insert(candidates, p .. "/storefront.koplugin/storefront.koplugin/catalog.json")
        end
    end

    table.insert(candidates, DataStorage:getDataDir() .. "/plugins/storefront.koplugin/catalog.json")
    table.insert(candidates, DataStorage:getDataDir() .. "/plugins/storefront.koplugin/storefront.koplugin/catalog.json")

    for _, path in ipairs(candidates) do
        local f = io.open(path, "r")
        if f then
            f:close()
            return path
        end
    end
    return nil
end

function CatalogClient.getBundledCollectionsPath()
    local info = debug.getinfo(1, "S")
    local src = (info and info.source) and info.source:gsub("^@", "") or ""
    local dir = src:match("^(.*[/\\])") or ""

    local candidates = {
        dir .. "collections.lite.json",
        dir .. "../collections.lite.json",
    }

    local ok_sf, Storefront = pcall(require, "main")
    local instance_path = (ok_sf and Storefront and Storefront.instance and Storefront.instance.path) or nil
    if instance_path then
        table.insert(candidates, instance_path .. "/collections.lite.json")
        table.insert(candidates, instance_path .. "/storefront.koplugin/collections.lite.json")
    end

    local ok_pp, PluginPaths = pcall(require, "storefront_plugin_paths")
    if ok_pp and PluginPaths and PluginPaths.getLookupPaths then
        local lookup_paths = PluginPaths.getLookupPaths() or {}
        for _, p in ipairs(lookup_paths) do
            table.insert(candidates, p .. "/storefront.koplugin/collections.lite.json")
            table.insert(candidates, p .. "/storefront.koplugin/storefront.koplugin/collections.lite.json")
        end
    end

    table.insert(candidates, DataStorage:getDataDir() .. "/plugins/storefront.koplugin/collections.lite.json")
    table.insert(candidates, DataStorage:getDataDir() .. "/plugins/storefront.koplugin/storefront.koplugin/collections.lite.json")

    for _, path in ipairs(candidates) do
        local f = io.open(path, "r")
        if f then
            f:close()
            return path
        end
    end
    return nil
end

local BUNDLE_STAT_KEYS = { plugin = "total_plugins", patch = "total_patches", font = "total_fonts" }

-- Categories the bundled file declares empty in its leading "stats" block.
-- Reading the head avoids decoding the whole catalog just to find nothing to add.
local function bundledEmptyKinds(path)
    local empty = {}
    local f = io.open(path, "rb")
    if not f then return empty end
    local head = f:read(512) or ""
    f:close()
    for kind, key in pairs(BUNDLE_STAT_KEYS) do
        if tonumber(head:match('"' .. key .. '"%s*:%s*(%d+)')) == 0 then
            empty[kind] = true
        end
    end
    return empty
end

--- Fills empty cache categories from the bundled catalog.
---@return boolean ok, string|nil err, boolean|nil changed  changed is true only if something was written
function CatalogClient.loadBundledCatalog(preserve_kinds)
    preserve_kinds = type(preserve_kinds) == "table" and preserve_kinds or {}
    local missing = {}
    for _, kind in ipairs({ "plugin", "patch", "font" }) do
        if preserve_kinds[kind] == nil and Cache.peekCount(kind) > 0 then
            preserve_kinds[kind] = true
        end
        if not preserve_kinds[kind] then
            table.insert(missing, kind)
        end
    end
    if #missing == 0 then
        return true, nil, false
    end

    local path = CatalogClient.getBundledCatalogPath()
    if not path then
        logger.warn("Storefront: bundled catalog.json not found")
        return false, "bundled catalog.json not found"
    end

    local empty_in_bundle = bundledEmptyKinds(path)
    local can_fill = false
    for _, kind in ipairs(missing) do
        if empty_in_bundle[kind] then
            preserve_kinds[kind] = true
        else
            can_fill = true
        end
    end
    if not can_fill then
        return true, nil, false
    end

    local f, err = io.open(path, "rb")
    if not f then
        logger.warn("Storefront: failed to open bundled catalog", err)
        return false, err
    end

    local content = f:read("*all")
    f:close()

    if not content or content == "" then
        return false, "empty catalog file"
    end

    local ok, parsed = pcall(json.decode, content)
    if not ok or type(parsed) ~= "table" then
        logger.warn("Storefront: failed to parse bundled catalog JSON", parsed)
        return false, "failed to parse catalog JSON"
    end

    logger.info("Storefront: seeding cache from bundled catalog.json at", path)
    local ok_update, update_err = CatalogClient.updateCacheFromCatalog(parsed, true, preserve_kinds)
    return ok_update, update_err, ok_update == true
end

function CatalogClient.fetchAndUpdateCache(url_to_fetch)
    local GitHub = require("storefront_net_github")
    if GitHub and GitHub.isDirectApiEnabled and GitHub.isDirectApiEnabled() then
        logger.info("Storefront: catalog fetch skipped in Direct API mode")
        return false, "Direct API mode active"
    end
    local catalog, err = CatalogClient.fetchCatalog(url_to_fetch)
    local ss_data, ss_err = CatalogClient.fetchScreensaverCatalog()

    local main_not_mod = (catalog == "not_modified")
    local ss_not_mod = (ss_data == "not_modified")

    if main_not_mod and ss_not_mod then
        CatalogClient.setLastFetchedScreensavers(os.time())
        local ok_c, Cache = pcall(require, "storefront_cache")
        if ok_c and Cache and Cache.touchLastFetched then
            Cache.touchLastFetched(os.time())
        end
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: main catalog unchanged (HTTP 304 Not Modified)")
            StorefrontLogger.info("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified)")
        end
        return true, "not_modified"
    end

    local updated = false
    if not catalog and not main_not_mod then
        logger.info("Storefront: remote catalog fetch failed, attempting fallback to bundled catalog.json")
        local ok_b, b_err = CatalogClient.loadBundledCatalog()
        if ok_b then updated = true end
    elseif catalog and catalog ~= "not_modified" then
        local ok, update_err = CatalogClient.updateCacheFromCatalog(catalog)
        if ok then
            updated = true
            if StorefrontLogger then StorefrontLogger.info("Storefront: main catalog cache updated and swapped into place") end
        end
    elseif main_not_mod then
        local ok_c, Cache = pcall(require, "storefront_cache")
        if ok_c and Cache and Cache.touchLastFetched then
            Cache.touchLastFetched(os.time())
        end
        if StorefrontLogger then StorefrontLogger.info("Storefront: main catalog unchanged (HTTP 304 Not Modified)") end
    end

    if ss_data and ss_data ~= "not_modified" and type(ss_data) == "table" and #ss_data > 0 then
        local final_screensavers_file = DataStorage:getDataDir() .. "/cache/storefront_screensavers_catalog.json"
        local ser_ss_ok, ser_ss = pcall(json.encode, ss_data)
        if ser_ss_ok and ser_ss then
            local ok_wss, err_wss = writeAtomic(final_screensavers_file, ser_ss)
            if not ok_wss then
                logger.warn("Storefront: failed to write screensavers catalog:", err_wss)
            else
                updated = true
                CatalogClient.setLastFetchedScreensavers(os.time())
                pcall(function()
                    local ok_ss_ui, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                    if ok_ss_ui and StorefrontScreensavers and StorefrontScreensavers.invalidateMemCache then
                        StorefrontScreensavers.invalidateMemCache()
                    end
                end)
                if StorefrontLogger then
                    StorefrontLogger.info(string.format("Storefront: screensavers catalog updated (%d screensavers cached)", #ss_data))
                end
            end
        end
    elseif ss_not_mod then
        CatalogClient.setLastFetchedScreensavers(os.time())
        if StorefrontLogger then
            StorefrontLogger.info("Storefront: screensavers catalog unchanged (HTTP 304 Not Modified)")
        end
    end

    local col_data, col_err = CatalogClient.fetchCollectionsCatalog()
    if col_data and col_data ~= "not_modified" and type(col_data) == "table" and #col_data > 0 then
        local final_col_file = DataStorage:getDataDir() .. "/cache/storefront_collections_catalog.json"
        local ser_col_ok, ser_col = pcall(json.encode, col_data)
        if ser_col_ok and ser_col then
            local ok_wcol, err_wcol = writeAtomic(final_col_file, ser_col)
            if not ok_wcol then
                logger.warn("Storefront: failed to write collections catalog:", err_wcol)
            else
                updated = true
                CatalogClient.setLastFetchedCollections(os.time())
                pcall(function()
                    local ok_ss, StorefrontScreensavers = pcall(require, "storefront_screensavers_ui")
                    if ok_ss and StorefrontScreensavers and StorefrontScreensavers.invalidateCollectionsMemCache then
                        StorefrontScreensavers.invalidateCollectionsMemCache()
                    end
                end)
                if StorefrontLogger then
                    StorefrontLogger.info(string.format("Storefront: collections catalog updated (%d collections cached)", #col_data))
                end
            end
        end
    elseif col_data == "not_modified" then
        CatalogClient.setLastFetchedCollections(os.time())
    end

    if updated then
        return true, "updated"
    elseif main_not_mod or ss_not_mod or (col_data == "not_modified") then
        return true, "not_modified"
    else
        return false, err or ss_err or col_err or "Catalog fetch failed"
    end
end

function CatalogClient.syncMissingFromBundledCatalog()
    local path = CatalogClient.getBundledCatalogPath()
    if not path then return end

    local f = io.open(path, "rb")
    if not f then return end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return end

    local ok, parsed = pcall(json.decode, content)
    if not ok or type(parsed) ~= "table" then return end

    local Cache = require("storefront_cache")
    local changed = false

    local kinds = { "plugin", "patch", "font" }
    local plural_map = { plugin = "plugins", patch = "patches", font = "fonts" }

    for _, kind in ipairs(kinds) do
        local plural = plural_map[kind]
        local catalog_entries = parsed[plural]
        if type(catalog_entries) == "table" and #catalog_entries > 0 then
            local current_repos = Cache.listRepos(kind) or {}
            local existing_names = {}
            for _, r in ipairs(current_repos) do
                local n = r.name or r.full_name
                if n then existing_names[n:lower()] = true end
            end

            local new_entries = {}
            for _, cat_repo in ipairs(catalog_entries) do
                local name = cat_repo.name or cat_repo.full_name
                if name and not existing_names[name:lower()] then
                    table.insert(new_entries, cat_repo)
                end
            end

            if #new_entries > 0 then
                for _, ne in ipairs(new_entries) do
                    table.insert(current_repos, ne)
                end
                Cache.storeRepos(kind, current_repos)
                changed = true
            end
        end
    end
    return changed
end

return CatalogClient

