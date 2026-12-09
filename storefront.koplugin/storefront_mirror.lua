--- storefront_mirror.lua
--- Optional download mirror for GitHub.
---
--- In some regions github.com release assets and archives are slow or
--- unreachable, so installs time out. When the user configures a mirror
--- prefix (e.g. "https://gh-proxy.com/"), a failed GitHub download is retried
--- once as <prefix><original url>, the URL scheme the common GitHub proxy
--- services share. Nothing changes unless a mirror is configured.

local Mirror = {}

Mirror.SETTING_KEY = "github_download_mirror"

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

--- Normalizes user input to "<scheme>://<host>[/path]/", or nil when invalid.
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
    if not prefix:match("^https?://[^/%s]+") or prefix:find("%s") then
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
---@return boolean ok False when the value is not a valid http(s) URL
function Mirror.setPrefix(value)
    local settings = getSettings()
    if not settings then
        return false
    end
    local trimmed = type(value) == "string" and value:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if trimmed == "" then
        settings:delSetting(Mirror.SETTING_KEY)
        settings:flush()
        return true
    end
    local prefix = Mirror.normalizePrefix(trimmed)
    if not prefix then
        return false
    end
    settings:saveSetting(Mirror.SETTING_KEY, prefix)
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
---@param err any Error returned by the direct download
---@return boolean
function Mirror.isRetryableError(err)
    local text = tostring(err or "")
    if text:match("%f[%d]4%d%d%f[%D]") then
        return false
    end
    return true
end

--- Returns the mirrored URL to retry with, or nil when no retry should happen.
---@param url string Original download URL
---@param err any Error returned by the direct download
---@param prefix string|nil Mirror prefix (defaults to the configured one)
---@return string|nil
function Mirror.fallbackUrl(url, err, prefix)
    prefix = Mirror.normalizePrefix(prefix) or Mirror.getPrefix()
    if not prefix or not Mirror.isMirrorable(url) then
        return nil
    end
    if url:sub(1, #prefix) == prefix then
        return nil
    end
    if not Mirror.isRetryableError(err) then
        return nil
    end
    return prefix .. url
end

--- Short label for the settings row, e.g. "gh-proxy.com".
---@return string|nil
function Mirror.getDisplayName()
    local prefix = Mirror.getPrefix()
    if not prefix then
        return nil
    end
    return prefix:match("^https?://([^/]+)")
end

return Mirror
