local DataStorage = require("datastorage")
local ffiUtil = require("ffi/util")
local util = require("util")
local json = require("json")
local logger = require("logger")

local Cache = {}

local DB_DIRECTORY = ffiUtil.joinPath(DataStorage:getDataDir(), "cache/Storefront")
local PLUGINS_FILE = ffiUtil.joinPath(DB_DIRECTORY, "storefront_plugins.json")
local PATCHES_FILE = ffiUtil.joinPath(DB_DIRECTORY, "storefront_patches.json")
local FONTS_FILE = ffiUtil.joinPath(DB_DIRECTORY, "storefront_fonts.json")
local CACHE_FILES = {
    plugin = PLUGINS_FILE,
    patch = PATCHES_FILE,
    font = FONTS_FILE,
}
local _loaded = false
local _data = {
    plugin = { fetched_at = 0, repos = {} },
    patch = { fetched_at = 0, repos = {} },
    font = { fetched_at = 0, repos = {} },
}

local _by_id = {}
local _by_name = {}
local _by_plugin_name = {}
local _sorted_cache = {}

local function ensureDirectory()
    local ok, err = util.makePath(DB_DIRECTORY)
    if not ok then
        logger.warn("Storefront cache directory creation failed", err)
    end
end

local function writeJsonFile(filepath, data)
    ensureDirectory()
    local ok, serialized = pcall(json.encode, data)
    if not ok then
        logger.err("Storefront: failed to serialize cache", serialized)
        return false
    end
    -- On a full disk the old file stays in place instead of being replaced by a truncated one
    local ok_write, write_err = require("storefront_utils").writeFileAtomic(filepath, serialized)
    if not ok_write then
        logger.err("Storefront: failed to write cache file", filepath, write_err)
        return false
    end
    return true
end

local function readJsonFile(filepath)
    local file = io.open(filepath, "r")
    if not file then
        return nil
    end
    local content = file:read("*all")
    file:close()
    if not content or content == "" then
        return nil
    end
    local ok, decoded = pcall(json.decode, content)
    if not ok then
        logger.err("Storefront: failed to decode cache file", decoded)
        return nil
    end
    return decoded
end

local _seeding_in_progress = false
local _seed_deferred = false

--- Whether a background catalog fetch is running (its child process is building the cache).
---@param CatalogClient table|nil|false already-loaded storefront_net_catalog, if any
---@return boolean
local function isCatalogFetchRunning(CatalogClient)
    if CatalogClient == nil then
        CatalogClient = package.loaded["storefront_net_catalog"]
    end
    if type(CatalogClient) ~= "table" or type(CatalogClient.isRefreshing) ~= "function" then
        return false
    end
    local ok, running = pcall(CatalogClient.isRefreshing)
    return ok and running == true
end

local function saveCachedCount(kind, count)
    local ok_set, StorefrontSettings = pcall(require, "storefront_settings")
    if ok_set and StorefrontSettings and StorefrontSettings.saveSetting then
        StorefrontSettings:saveSetting("cached_" .. tostring(kind) .. "_count", count)
        StorefrontSettings:flush()
    end
end

local function buildIndices()
    _by_id = {}
    _by_name = {}
    _by_plugin_name = {}
    
    local function indexRepos(repos, kind)
        for _, repo in ipairs(repos) do
            local s = tonumber(repo.stars) or 0
            if s == 0 and repo.data then
                s = tonumber(repo.data.stargazers_count) or tonumber(repo.data.stars) or 0
                repo.stars = s
            end
            if repo.repo_id then
                _by_id[repo.repo_id] = repo
            end
            if repo.owner and repo.name then
                local key = string.format("%s/%s", repo.owner:lower(), repo.name:lower())
                _by_name[key] = repo
            end
            if kind == "plugin" and repo.name then
                local clean = repo.name:gsub("%.koplugin$", ""):lower()
                if not _by_plugin_name[clean] or (tonumber(repo.stars) or 0) > (tonumber(_by_plugin_name[clean].stars) or 0) then
                    _by_plugin_name[clean] = repo
                    _by_plugin_name[clean .. ".koplugin"] = repo
                end
            end
        end
    end
    
    if _data.plugin and _data.plugin.repos then
        indexRepos(_data.plugin.repos, "plugin")
    end
    if _data.patch and _data.patch.repos then
        indexRepos(_data.patch.repos, "patch")
    end
    if _data.font and _data.font.repos then
        indexRepos(_data.font.repos, "font")
    end
end

function Cache.init()
    if _seeding_in_progress then return end
    if _loaded and _seed_deferred and not isCatalogFetchRunning() then
        -- The fetch we waited for ended without swapping in new files: seed now
        _loaded = false
    end
    if _loaded then
        return
    end
    ensureDirectory()
    local plugins_data = readJsonFile(PLUGINS_FILE)
    if plugins_data then
        _data.plugin = plugins_data
    end
    local patches_data = readJsonFile(PATCHES_FILE)
    if patches_data then
        _data.patch = patches_data
    end
    local fonts_data = readJsonFile(FONTS_FILE)
    if fonts_data then
        _data.font = fonts_data
    end
    
    local has_plugins = _data.plugin and _data.plugin.repos and #_data.plugin.repos > 0
    local has_patches = _data.patch and _data.patch.repos and #_data.patch.repos > 0
    local has_fonts   = _data.font and _data.font.repos and #_data.font.repos > 0
    
    _seed_deferred = false
    if not has_plugins or not has_patches or not has_fonts then
        local ok_cat, CatalogClient = pcall(require, "storefront_net_catalog")
        if isCatalogFetchRunning(ok_cat and CatalogClient) then
            -- A catalog fetch is already building fresh files in its child process.
            -- Parsing the bundled catalog here too would put both at their memory peak
            -- together; the fetch's swap invalidates this cache when it finishes.
            _seed_deferred = true
            logger.info("Storefront cache incomplete, waiting for the running catalog fetch instead of seeding")
        end
    end
    if (not has_plugins or not has_patches or not has_fonts) and not _seed_deferred then
        _seeding_in_progress = true
        logger.info("Storefront cache incomplete (plugins:", tostring(has_plugins), "patches:", tostring(has_patches), "fonts:", tostring(has_fonts), "), seeding from bundled catalog...")
        local ok_cat, CatalogClient = pcall(require, "storefront_net_catalog")
        if ok_cat and CatalogClient and CatalogClient.loadBundledCatalog then
            CatalogClient.loadBundledCatalog({
                plugin = has_plugins,
                patch = has_patches,
                font = has_fonts,
            })
            plugins_data = readJsonFile(PLUGINS_FILE)
            if plugins_data then _data.plugin = plugins_data end
            patches_data = readJsonFile(PATCHES_FILE)
            if patches_data then _data.patch = patches_data end
            fonts_data = readJsonFile(FONTS_FILE)
            if fonts_data then _data.font = fonts_data end
        end
        _seeding_in_progress = false
    end

    buildIndices()
    _loaded = true
    for _, k in ipairs({"plugin", "patch", "font"}) do
        if _data[k] and _data[k].repos then
            saveCachedCount(k, #_data[k].repos)
        end
    end
end
function Cache.peekCount(kind)
    kind = kind or "plugin"
    if _loaded and _data[kind] and type(_data[kind].repos) == "table" then
        return #_data[kind].repos
    end
    local path = CACHE_FILES[kind]
    if not path then return 0 end
    local data = readJsonFile(path)
    return data and type(data.repos) == "table" and #data.repos or 0
end
function Cache.hasAnyMissing()
    for _, kind in ipairs({ "plugin", "patch", "font" }) do
        if Cache.peekCount(kind) == 0 then
            return true
        end
    end
    return false
end



function Cache.purgeMem()
    _data = {
        plugin = { fetched_at = 0, repos = {} },
        patch = { fetched_at = 0, repos = {} },
        font = { fetched_at = 0, repos = {} },
    }
    _by_id = {}
    _by_name = {}
    _by_plugin_name = {}
    _sorted_cache = {}
    _loaded = false
end

function Cache.storeRepos(kind, repos, custom_fetched_at, custom_generated_ts)
    if not kind or type(repos) ~= "table" then return end
    Cache.init()
    
    local fetched_at = tonumber(custom_fetched_at) or os.time()
    local generated_ts = tonumber(custom_generated_ts) or fetched_at
    local list = {}
    
    local existing_patches = {}
    if kind == "patch" and _data.patch and _data.patch.repos then
        for _, r in ipairs(_data.patch.repos) do
            if r.repo_id and r.patch_files then
                existing_patches[r.repo_id] = r.patch_files
            end
        end
    end
    
    local function getOwnerLogin(owner)
        if type(owner) == "string" then
            return owner
        elseif type(owner) == "table" and owner.login then
            return tostring(owner.login)
        end
        return ""
    end
    
    local existing_latest_releases = {}
    if _data[kind] and _data[kind].repos then
        for _, r in ipairs(_data[kind].repos) do
            if r.latest_release then
                if r.repo_id and r.repo_id ~= 0 then
                    existing_latest_releases[tostring(r.repo_id)] = r.latest_release
                end
                if r.full_name and r.full_name ~= "" then
                    existing_latest_releases[r.full_name:lower()] = r.latest_release
                end
                if r.name and r.name ~= "" then
                    existing_latest_releases[r.name:lower()] = r.latest_release
                end
            end
        end
    end

    for _, repo in ipairs(repos) do
        local owner_login = getOwnerLogin(repo.owner)
        local repo_id = tonumber(repo.id or repo.repo_id) or 0
        local key_id = tostring(repo_id)
        local key_fn = tostring(repo.full_name or ""):lower()
        local key_nm = tostring(repo.name or ""):lower()
        local latest_rel = repo.latest_release
            or (repo.data and repo.data.latest_release)
            or existing_latest_releases[key_id]
            or (key_fn ~= "" and existing_latest_releases[key_fn])
            or (key_nm ~= "" and existing_latest_releases[key_nm])
        local version = repo.version or (latest_rel and latest_rel.tag_name) or repo.release_tag_name or repo.tag_name or (repo.data and repo.data.version)
        local record = {
            repo_id = repo_id,
            kind = kind,
            name = tostring(repo.name or ""),
            owner = owner_login,
            full_name = tostring(repo.full_name or ""),
            description = repo.description ~= json.null and tostring(repo.description or "") or "",
            stars = tonumber(repo.stargazers_count) or tonumber(repo.stars) or 0,
            language = repo.language ~= json.null and tostring(repo.language or "") or "",
            homepage = repo.homepage ~= json.null and tostring(repo.homepage or "") or "",
            version = version,
            latest_release = latest_rel,
            user_thumbs_up = tonumber(repo.user_thumbs_up or (repo.data and repo.data.user_thumbs_up)) or 0,
            user_thumbs_down = tonumber(repo.user_thumbs_down or (repo.data and repo.data.user_thumbs_down)) or 0,
            wilson_score = tonumber(repo.wilson_score or (repo.data and repo.data.wilson_score)) or 0,
            downloads = tonumber(repo.downloads or (repo.data and repo.data.downloads)) or 0,
            fetched_at = fetched_at,
            data = repo,
        }
        if kind == "patch" then
            record.patch_files = existing_patches[repo_id] or {}
        elseif kind == "font" then
            record.font_family = tostring(repo.font_family or repo.name or "")
            record.font_file = tostring(repo.font_file or "")
            record.category = tostring(repo.category or "Serif")
            record.license = tostring(repo.license or "OFL")
            record.download_url = tostring(repo.download_url or "")
        end
        table.insert(list, record)
    end
    
    _data[kind] = {
        fetched_at = fetched_at,
        generated_timestamp = generated_ts,
        repos = list,
    }
    saveCachedCount(kind, #list)
    
    local file_path = (kind == "plugin" and PLUGINS_FILE) or (kind == "patch" and PATCHES_FILE) or FONTS_FILE
    writeJsonFile(file_path, _data[kind])
    
    _sorted_cache = {}
    buildIndices()
end

function Cache.isLegacyFormat(kind)
    kind = kind or "plugin"
    Cache.init()
    local repos = _data[kind] and _data[kind].repos or {}
    if #repos == 0 then return false end
    
    local check_count = math.min(#repos, 30)
    local has_any_release = false
    for i = 1, check_count do
        if repos[i].latest_release ~= nil then
            has_any_release = true
            break
        end
    end
    return not has_any_release
end

function Cache.listRepos(kind)
    kind = kind or "plugin"
    Cache.init()
    if _sorted_cache[kind] then
        return _sorted_cache[kind]
    end
    local repos = _data[kind] and _data[kind].repos or {}
    local copy = {}
    for _, r in ipairs(repos) do
        table.insert(copy, r)
    end
    table.sort(copy, function(a, b)
        local sa = (a.stars and a.stars > 0) and a.stars or (a.data and tonumber(a.data.stargazers_count) or 0)
        local sb = (b.stars and b.stars > 0) and b.stars or (b.data and tonumber(b.data.stargazers_count) or 0)
        if sa ~= sb then
            return sa > sb
        end
        return tostring(a.name):lower() < tostring(b.name):lower()
    end)
    _sorted_cache[kind] = copy
    return copy
end

function Cache.getRepo(repo_id)
    repo_id = tonumber(repo_id)
    if not repo_id then return nil end
    Cache.init()
    return _by_id[repo_id]
end

function Cache.getRepoByName(owner, name)
    if not owner or not name then return nil end
    Cache.init()
    local low_owner = owner:lower()
    local low_name  = name:lower()
    local key = string.format("%s/%s", low_owner, low_name)
    if _by_name[key] then
        return _by_name[key]
    end
    local clean_name = low_name:gsub("%.koplugin$", "")
    local clean_key  = string.format("%s/%s", low_owner, clean_name)
    if _by_name[clean_key] then
        return _by_name[clean_key]
    end
    local plugin_key = string.format("%s/%s.koplugin", low_owner, clean_name)
    if _by_name[plugin_key] then
        return _by_name[plugin_key]
    end
    return nil
end

function Cache.getRepoByPluginName(name)
    if not name or name == "" then return nil end
    Cache.init()
    local clean = name:gsub("%.koplugin$", ""):lower()
    if _by_plugin_name[clean] then
        return _by_plugin_name[clean]
    end
    if _by_plugin_name[clean .. ".koplugin"] then
        return _by_plugin_name[clean .. ".koplugin"]
    end
    return nil
end

function Cache.getLastFetched(kind)
    kind = kind or "plugin"
    Cache.init()
    return _data[kind] and _data[kind].fetched_at or 0
end

function Cache.getGeneratedTimestamp(kind)
    kind = kind or "plugin"
    Cache.init()
    local d = _data[kind]
    if not d then return 0 end
    return tonumber(d.generated_timestamp) or tonumber(d.fetched_at) or 0
end

function Cache.setLastFetched(kind, timestamp)
    kind = kind or "plugin"
    Cache.init()
    timestamp = tonumber(timestamp) or os.time()
    if _data[kind] then
        _data[kind].fetched_at = timestamp
        local file_map = {
            plugin = PLUGINS_FILE,
            patch = PATCHES_FILE,
            font = FONTS_FILE,
        }
        if file_map[kind] then
            writeJsonFile(file_map[kind], _data[kind])
        end
    end
end

function Cache.touchLastFetched(timestamp)
    timestamp = tonumber(timestamp) or os.time()
    for _, k in ipairs({"plugin", "patch", "font"}) do
        Cache.setLastFetched(k, timestamp)
    end
end

function Cache.isLoaded()
    return _loaded == true
end

function Cache.getCachedCount(kind)
    kind = kind or "plugin"
    if _loaded and _data[kind] and _data[kind].repos then
        return #_data[kind].repos
    end
    local ok_set, StorefrontSettings = pcall(require, "storefront_settings")
    if ok_set and StorefrontSettings and StorefrontSettings.readSetting then
        local count = StorefrontSettings:readSetting("cached_" .. tostring(kind) .. "_count")
        if count and tonumber(count) and tonumber(count) >= 0 then
            return tonumber(count)
        end
    end
    return 0
end

function Cache.countRepos(kind)
    kind = kind or "plugin"
    Cache.init()
    return _data[kind] and _data[kind].repos and #_data[kind].repos or 0
end

-- Mirrors is_installable_patch_path() in tools/build_catalog.py; keep the two in sync.
local DEV_FOLDER_NAMES = {
    spec = true, specs = true, test = true, tests = true,
    tools = true, scripts = true, [".github"] = true,
}
local DEV_FILENAMES = { ["spec_helper.lua"] = true, ["spec_runner.lua"] = true }

---True for test/build code shipped inside patch repos (spec/, tests/, *_spec.lua, ...).
---@param path string|nil repo-relative path
---@return boolean
function Cache.isDevLuaPath(path)
    if type(path) ~= "string" or path == "" then return false end
    local normalized = path:gsub("\\", "/"):lower()
    for segment in normalized:gmatch("([^/]+)/") do
        if DEV_FOLDER_NAMES[segment] then return true end
    end
    local filename = (normalized:match("([^/]+)$") or normalized):gsub("%.disabled$", "")
    return DEV_FILENAMES[filename] == true
        or filename:match("_spec%.lua$") ~= nil
        or filename:match("_test%.lua$") ~= nil
end

---True when a repo path is a user patch KOReader would run: frontend/userpatch.lua
---only executes "<digits>-<name>.lua" (".disabled" is how users switch one off).
---@param path string|nil repo-relative path
---@return boolean
function Cache.isInstallablePatchPath(path)
    if type(path) ~= "string" or path == "" then return false end
    local filename = path:gsub("\\", "/"):match("([^/]+)$")
    if not filename then return false end
    local base = filename:gsub("%.disabled$", "")
    if not base:match("^%d+%-.+%.lua$") then return false end
    return not Cache.isDevLuaPath(path)
end

local function isInstallableEntry(entry)
    return type(entry) == "table"
        and Cache.isInstallablePatchPath(entry.path ~= "" and entry.path or entry.filename)
end

function Cache.storePatchFiles(repo_id, entries, source_pushed_at, skip_save)
    repo_id = tonumber(repo_id)
    if not repo_id then return end
    Cache.init()
    
    local repo = _by_id[repo_id]
    if not repo then
        return
    end
    
    local fetched_at = os.time()
    local patch_files = {}
    if entries then
        for _, entry in ipairs(entries) do
            -- Every writer (catalog import, tree refetch, patch manager) passes through here.
            if isInstallableEntry(entry) then
                table.insert(patch_files, {
                    path = tostring(entry.path or ""),
                    filename = tostring(entry.filename or ""),
                    branch = tostring(entry.branch or ""),
                    sha = tostring(entry.sha or ""),
                    size = tonumber(entry.size) or 0,
                    download_url = tostring(entry.download_url or ""),
                    fetched_at = fetched_at,
                    source_pushed_at = tostring(source_pushed_at or ""),
                })
            end
        end
    end
    repo.patch_files = patch_files
    repo._sorted_patch_files = nil
    if not skip_save then
        writeJsonFile(PATCHES_FILE, _data.patch)
    end
end

function Cache.savePatchFiles()
    if _data.patch then
        writeJsonFile(PATCHES_FILE, _data.patch)
    end
end

function Cache.getPatchFilePushedAt(repo_id)
    repo_id = tonumber(repo_id)
    if not repo_id then return nil end
    Cache.init()
    local repo = _by_id[repo_id]
    if not repo or not repo.patch_files or #repo.patch_files == 0 then
        return nil
    end
    local val = repo.patch_files[1].source_pushed_at
    if val == "" or val == nil then return nil end
    return val
end

function Cache.countPatchFiles(repo_id)
    repo_id = tonumber(repo_id)
    if not repo_id then return 0 end
    Cache.init()
    local repo = _by_id[repo_id]
    return repo and repo.patch_files and #repo.patch_files or 0
end

function Cache.listPatchFiles(repo_id)
    repo_id = tonumber(repo_id)
    if not repo_id then return {} end
    Cache.init()
    local repo = _by_id[repo_id]
    if not repo or not repo.patch_files then
        return {}
    end
    if repo._sorted_patch_files then
        return repo._sorted_patch_files
    end
    local copy = {}
    for _, file in ipairs(repo.patch_files) do
        -- Rows cached before the filter existed may still hold dev/helper files.
        if isInstallableEntry(file) then
            table.insert(copy, file)
        end
    end
    table.sort(copy, function(a, b)
        return tostring(a.filename):lower() < tostring(b.filename):lower()
    end)
    repo._sorted_patch_files = copy
    return copy
end

function Cache.pruneOrphanPatchFiles(valid_repo_ids)
    valid_repo_ids = valid_repo_ids or {}
    local lookup = {}
    for _, id in ipairs(valid_repo_ids) do
        local numeric = tonumber(id)
        if numeric then
            lookup[numeric] = true
        end
    end
    Cache.init()
    
    local changed = false
    for _, repo in ipairs(_data.patch.repos) do
        if repo.repo_id and not lookup[repo.repo_id] then
            if repo.patch_files and #repo.patch_files > 0 then
                repo.patch_files = {}
                changed = true
            end
        end
    end
    if changed then
        writeJsonFile(PATCHES_FILE, _data.patch)
    end
end

function Cache.clearPatchFiles(kind)
    if kind == "plugin" then return end
    Cache.init()
    local changed = false
    for _, repo in ipairs(_data.patch.repos) do
        if repo.patch_files and #repo.patch_files > 0 then
            repo.patch_files = {}
            changed = true
        end
    end
    if changed then
        writeJsonFile(PATCHES_FILE, _data.patch)
    end
end

function Cache.findPatchRepoAndFile(filename)
    if not filename or filename == "" then return nil, nil end
    Cache.init()
    local best_repo, best_file
    for _, repo in ipairs(_data.patch.repos) do
        if repo.patch_files then
            for _, file in ipairs(repo.patch_files) do
                if file.filename == filename then
                    if not best_repo or (repo.stars or 0) > (best_repo.stars or 0) then
                        best_repo = repo
                        best_file = file
                    end
                end
            end
        end
    end
    if best_repo then
        local file_map = {
            path = best_file.path,
            branch = best_file.branch,
            sha = best_file.sha,
            download_url = best_file.download_url,
        }
        return best_repo, file_map
    end
    return nil, nil
end

function Cache.invalidate()
    _loaded = false
    _sorted_cache = {}
    _data = {
        plugin = { fetched_at = 0, repos = {} },
        patch = { fetched_at = 0, repos = {} },
        font = { fetched_at = 0, repos = {} },
    }
    _by_id = {}
    _by_name = {}
    _by_plugin_name = {}
end

function Cache.clear()
    _loaded = false
    _sorted_cache = {}
    _data = {
        plugin = { fetched_at = 0, repos = {} },
        patch = { fetched_at = 0, repos = {} },
        font = { fetched_at = 0, repos = {} },
    }
    _by_id = {}
    _by_name = {}
    _by_plugin_name = {}
    os.remove(PLUGINS_FILE)
    os.remove(PATCHES_FILE)
    os.remove(FONTS_FILE)
    local ok_set, StorefrontSettings = pcall(require, "storefront_settings")
    if ok_set and StorefrontSettings and StorefrontSettings.delSetting then
        StorefrontSettings:delSetting("cached_plugin_count")
        StorefrontSettings:delSetting("cached_patch_count")
        StorefrontSettings:delSetting("cached_font_count")
        StorefrontSettings:flush()
    end
end

return Cache
