--- storefront_download_mirror.lua
--- Optional download mirror for GitHub.
---
--- In some regions github.com release assets and archives are slow or
--- unreachable, so installs time out. When the user configures a mirror
--- prefix (e.g. "https://mirror.example/") and a download has a published
--- hash, a failed download is retried once as <prefix><original url>, the URL
--- scheme the common GitHub proxy services share. Nothing changes unless a
--- mirror is configured, and downloads without a hash are never mirrored.

local Mirror = {}

Mirror.SETTING_KEY = "github_download_mirror"
Mirror.ALWAYS_KEY = "github_download_mirror_always"

-- Hosts the common mirror services can proxy.
local MIRRORABLE_HOSTS = {
    ["github.com"] = true,
    ["codeload.github.com"] = true,
    ["raw.githubusercontent.com"] = true,
    ["gist.githubusercontent.com"] = true,
}

local function getSettings()
    local ok, StorefrontSettings = pcall(require, "storefront_settings")
    if ok and StorefrontSettings then
        return StorefrontSettings
    end
    return nil
end

--- Normalizes user input to "https://<host>[/path]/", or nil when invalid.
--- Only HTTPS mirrors are accepted: installed files are executed as Lua, so a
--- plain HTTP mirror would let anyone on the network path tamper with them.
---@param value string|nil
---@return string|nil
function Mirror.normalizePrefix(value)
    if type(value) ~= "string" then
        return nil
    end
    local prefix = value:gsub("^%s+", ""):gsub("%s+$", "")
    if prefix == "" then
        return nil
    end
    if prefix:find("%s") or prefix:find("[?#]") then
        return nil
    end
    if not prefix:match("^https://[^/]+") then
        return nil
    end
    if prefix:sub(-1) ~= "/" then
        prefix = prefix .. "/"
    end
    return prefix
end

---@return string|nil prefix The configured mirror prefix, or nil when unset
function Mirror.getPrefix()
    local settings = getSettings()
    if not settings then
        return nil
    end
    return Mirror.normalizePrefix(settings:readSetting(Mirror.SETTING_KEY))
end

--- Saves the mirror prefix. An empty value clears it.
---@param value string|nil
---@return boolean ok False when the value is not a valid https:// URL
function Mirror.setPrefix(value)
    local settings = getSettings()
    if not settings then
        return false
    end
    local trimmed = type(value) == "string" and value:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if trimmed == "" then
        settings:delSetting(Mirror.SETTING_KEY)
        settings:delSetting(Mirror.ALWAYS_KEY)
        settings:flush()
        return true
    end
    local prefix = Mirror.normalizePrefix(trimmed)
    if not prefix then
        return false
    end
    if settings:readSetting(Mirror.SETTING_KEY) ~= prefix then
        settings:delSetting(Mirror.ALWAYS_KEY)
    end
    settings:saveSetting(Mirror.SETTING_KEY, prefix)
    settings:flush()
    return true
end

--- Whether every verified download should try the mirror before GitHub.
---@return boolean
function Mirror.isAlwaysEnabled()
    local settings = getSettings()
    if not settings then
        return false
    end
    return settings:readSetting(Mirror.ALWAYS_KEY) == true
end

---@param enabled boolean
---@return boolean ok
function Mirror.setAlwaysEnabled(enabled)
    local settings = getSettings()
    if not settings then
        return false
    end
    if enabled then
        settings:saveSetting(Mirror.ALWAYS_KEY, true)
    else
        settings:delSetting(Mirror.ALWAYS_KEY)
    end
    settings:flush()
    return true
end

---@param url string|nil
---@return boolean
function Mirror.isMirrorable(url)
    if type(url) ~= "string" then
        return false
    end
    local host = url:match("^https://([^/:]+)")
    return host ~= nil and MIRRORABLE_HOSTS[host:lower()] == true
end

--- A 4xx answer means the request reached GitHub; a mirror would not help.
---@param http_code number|nil HTTP status of the direct attempt, if any
---@return boolean
function Mirror.isRetryable(http_code)
    local code = tonumber(http_code)
    if code and code >= 400 and code < 500 then
        return false
    end
    return true
end

--- Returns the mirrored URL to retry with, or nil when no retry should happen.
---@param url string Original download URL
---@param http_code number|nil HTTP status of the direct attempt, if any
---@param prefix string|nil Mirror prefix (defaults to the configured one)
---@return string|nil
function Mirror.fallbackUrl(url, http_code, prefix)
    prefix = Mirror.normalizePrefix(prefix) or Mirror.getPrefix()
    if not prefix or not Mirror.isMirrorable(url) then
        return nil
    end
    if not Mirror.isRetryable(http_code) then
        return nil
    end
    return prefix .. url
end

--- Short label for the settings row, e.g. "mirror.example".
---@return string|nil
function Mirror.getDisplayName()
    local prefix = Mirror.getPrefix()
    if not prefix then
        return nil
    end
    return prefix:match("^https://([^/]+)")
end

return Mirror
