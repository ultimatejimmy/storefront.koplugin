local Archiver = require("ffi/archiver")
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local Cache = require("storefront_cache")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local GitHub = require("storefront_net_github")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local InstallStore = require("storefront_installs")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local NetworkMgr = require("ui/network/manager")
local PluginPaths = require("storefront_plugin_paths")
local StorefrontLogger = require("storefront_logger")
local StorefrontUtils = require("storefront_utils")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Localization = require("localization_storefront")
local _ = function(key, ...) return Localization:t(key, ...) end

local ffiutil = require("ffi/util")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")
local startDownloadProgress = require("storefront_download_progress").start

local ok_rapid, rapidjson = pcall(require, "rapidjson")
local ok_json, json_mod = pcall(require, "json")
local json = (ok_rapid and rapidjson) or (ok_json and json_mod) or nil

local M = {}

local function ensureCacheDir()
    local ok_ds, DataStorage = pcall(require, "datastorage")
    local data_dir = ok_ds and DataStorage:getDataDir() or ".config/koreader"
    local base = data_dir .. "/cache/Storefront"
    local util = require("util")
    util.makePath(base)
    return base
end

-- Extracts a 40-character commit SHA from the zip End-of-Central-Directory (EOCD)
-- comment embedded by GitHub's codeload archive service.
-- Returns 40-char SHA string or nil.
local function extractGitHubZipCommitSha(zip_path)
    if not zip_path then return nil end
    local f = io.open(zip_path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    if not size or size < 22 then
        f:close()
        return nil
    end
    -- Standard EOCD is at least 22 bytes; with 40-byte comment it is 62 bytes. Read up to 256 bytes from end.
    local read_len = math.min(size, 256)
    f:seek("set", size - read_len)
    local tail = f:read(read_len)
    f:close()
    if not tail then return nil end

    -- Locate EOCD signature: "PK\x05\x06"
    local eocd_pos = tail:find("PK\005\006", 1, true)
    while eocd_pos do
        if #tail >= eocd_pos + 21 then
            local comment_len = tail:byte(eocd_pos + 20) + (tail:byte(eocd_pos + 21) * 256)
            local comment_start = eocd_pos + 22
            local comment_end = comment_start + comment_len - 1
            if comment_len >= 40 and #tail >= comment_end then
                local comment = tail:sub(comment_start, comment_end)
                local sha = comment:match("(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)")
                if sha then
                    return sha:lower()
                end
            end
        end
        eocd_pos = tail:find("PK\005\006", eocd_pos + 1, true)
    end
    return nil
end

local _staged_native_libs = {}
local _native_libs_unlinked = false
local _exit_hook_installed = false
local _main_pid = nil

local function isNativeLibraryPath(path)
    if not path or type(path) ~= "string" then return false end
    local filename = path:match("([^/\\]+)$") or path
    filename = filename:lower()
    return (filename:match("%.so$") ~= nil) or (filename:match("%.so%.[%d%.]+$") ~= nil)
end

local function getStagedNativeLibsPath()
    local cache_dir = ensureCacheDir()
    return cache_dir .. "/staged_native_libs.json"
end

local function saveStagedNativeLibsQueue(queue)
    local path = getStagedNativeLibsPath()
    if not queue or #queue == 0 then
        os.remove(path)
        return
    end
    local serialized = nil
    if json and json.encode then
        pcall(function() serialized = json.encode(queue) end)
    end
    if serialized then
        local f = io.open(path, "w")
        if f then
            f:write(serialized)
            f:close()
        end
    end
end

local function loadStagedNativeLibsQueue()
    local path = getStagedNativeLibsPath()
    local f = io.open(path, "r")
    if not f then return {} end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return {} end
    local data = nil
    if json and json.decode then
        pcall(function() data = json.decode(content) end)
    end
    if type(data) == "table" then
        return data
    end
    return {}
end

local function stageNativeLibrary(staged_path, target_path)
    if not staged_path or not target_path then return end
    for _, item in ipairs(_staged_native_libs) do
        if item.target == target_path then
            item.staged = staged_path
            saveStagedNativeLibsQueue(_staged_native_libs)
            return
        end
    end
    table.insert(_staged_native_libs, {
        staged = staged_path,
        target = target_path,
    })
    saveStagedNativeLibsQueue(_staged_native_libs)
end

local function markNativeLibraryUnlinked(path)
    _native_libs_unlinked = true
end

local function hasPendingNativeLibExitHazard()
    return (_staged_native_libs and #_staged_native_libs > 0) or (_native_libs_unlinked == true)
end

local function getStagedNativeLibs()
    return _staged_native_libs
end

local function clearStagedNativeLibs()
    _staged_native_libs = {}
    _native_libs_unlinked = false
    os.remove(getStagedNativeLibsPath())
end

local function swapFile(staged, target)
    if not staged or not target then return false end
    if lfs.attributes(staged, "mode") ~= "file" then return false end

    os.remove(target)
    local ok, err = os.rename(staged, target)
    if ok then
        return true
    end

    local f_in = io.open(staged, "rb")
    if not f_in then return false, err end
    local f_out = io.open(target, "wb")
    if not f_out then
        f_in:close()
        return false, "failed to open target for write"
    end
    local chunk_size = 65536
    while true do
        local chunk = f_in:read(chunk_size)
        if not chunk then break end
        f_out:write(chunk)
    end
    f_in:close()
    f_out:close()
    os.remove(staged)
    return true
end

local function applyStagedNativeLibs()
    if not _staged_native_libs or #_staged_native_libs == 0 then
        local disk_queue = loadStagedNativeLibsQueue()
        if disk_queue and #disk_queue > 0 then
            _staged_native_libs = disk_queue
        end
    end

    if _staged_native_libs and #_staged_native_libs > 0 then
        for _, item in ipairs(_staged_native_libs) do
            if item.staged and item.target then
                if lfs.attributes(item.staged, "mode") == "file" then
                    swapFile(item.staged, item.target)
                end
            end
        end
    end
    clearStagedNativeLibs()
end

local function getCurrentPid()
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi and ffi.C then
        local ok_pid, pid = pcall(function() return ffi.C.getpid() end)
        if ok_pid and pid then
            return tonumber(pid)
        end
    end
    return nil
end

local function declarePosixExit()
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi then
        pcall(function()
            ffi.cdef[[
                int getpid(void);
                void _exit(int status);
            ]]
        end)
    end
end

local function installSafeExitHook()
    if _exit_hook_installed then return end
    declarePosixExit()
    _main_pid = getCurrentPid()
    local orig_os_exit = _G.os.exit

    _G.os.exit = function(code, close_state)
        local cur_pid = getCurrentPid()
        local is_main_proc = (not _main_pid) or (not cur_pid) or (cur_pid == _main_pid)

        if is_main_proc and hasPendingNativeLibExitHazard() then
            pcall(collectgarbage, "stop")
            applyStagedNativeLibs()
            pcall(function()
                if io.stdout then io.stdout:flush() end
                if io.stderr then io.stderr:flush() end
            end)

            local status = 0
            if type(code) == "number" then
                status = code
            elseif code == false then
                status = 1
            elseif code == true then
                status = 0
            end

            local ok_ffi, ffi = pcall(require, "ffi")
            if ok_ffi and ffi and ffi.C and ffi.C._exit and not _G._STOREFRONT_TEST_NO_POSIX_EXIT then
                ffi.C._exit(status)
                return
            end

            if type(orig_os_exit) == "function" then
                return orig_os_exit(status, false)
            end
            return
        end

        if type(orig_os_exit) == "function" then
            return orig_os_exit(code, close_state)
        end
    end
    _exit_hook_installed = true
end

local function recoverStagedNativeLibsOnStartup()
    local disk_queue = loadStagedNativeLibsQueue()
    if not disk_queue or #disk_queue == 0 then return end

    local remaining = {}
    for _, item in ipairs(disk_queue) do
        local staged_mode = item.staged and lfs.attributes(item.staged, "mode")
        local target_mode = item.target and lfs.attributes(item.target, "mode")
        if staged_mode == "file" then
            if target_mode ~= "file" then
                swapFile(item.staged, item.target)
            else
                table.insert(remaining, item)
            end
        end
    end

    _staged_native_libs = remaining
    saveStagedNativeLibsQueue(remaining)
    if #remaining > 0 then
        installSafeExitHook()
    end
end

local function normalizeAssetVariantKey(filename)
    if not filename or filename == "" then return "" end
    local clean = filename:lower()
    clean = clean:gsub("%.zip$", "")
    -- Strip semver tags e.g. -v1.2.3, _v1.2.3, -1.2.3, .1.2.3, -2026.07
    -- Only match digits and dots in the version segment so variant suffixes (e.g. -arm, -x86) are preserved
    clean = clean:gsub("[%-_%.][vV]?%d+[%d%.]*", "")
    return clean
end

local function findMatchingAssetForUpdate(installed_asset_name, candidate_assets)
    if not candidate_assets or #candidate_assets == 0 then
        return nil
    end
    if #candidate_assets == 1 then
        return candidate_assets[1]
    end
    if not installed_asset_name or installed_asset_name == "" then
        return nil
    end

    local installed_clean = installed_asset_name:lower()
    -- 1. Exact filename match
    for _, asset in ipairs(candidate_assets) do
        if asset.name and asset.name:lower() == installed_clean then
            return asset
        end
    end

    -- 2. Version-stripped variant matching
    local installed_key = normalizeAssetVariantKey(installed_asset_name)
    if installed_key ~= "" then
        for _, asset in ipairs(candidate_assets) do
            if asset.name and normalizeAssetVariantKey(asset.name) == installed_key then
                return asset
            end
        end
    end

    return nil
end


--- Downloads url to local_path in one attempt.
--- opts.expected: hash from storefront_verify (mismatch is only logged unless
--- opts.enforce_hash or require_verification)
--- opts.max_bytes: published size of the file, if known
--- Returns ok, err, sha256, whether it matched opts.expected, the HTTP status
--- code (0 when the connection failed before an answer) and whether retrying
--- through another host could help.
local function downloadToFileDirect(url, local_path, opts, require_verification)
    opts = opts or {}
    if not url or url == "" then
        return false, _("Missing URL"), nil, nil, nil, false
    end
    if not local_path or local_path == "" then
        return false, _("Missing target path"), nil, nil, nil, false
    end

    local dir = local_path:match("^(.*)/")
    if dir and dir ~= "" then
        util.makePath(dir)
    end

    local temp_path = local_path .. ".tmp"
    pcall(os.remove, temp_path)

    local file, err = io.open(temp_path, "wb")
    if not file then
        return false, err or "failed to open file for writing", nil, nil, nil, false
    end

    -- Stop runaway downloads. The limit is generous so a file re-uploaded since
    -- the catalog was built still fits.
    local limit = 300 * 1024 * 1024
    if tonumber(opts.max_bytes) and tonumber(opts.max_bytes) > 0 then
        limit = tonumber(opts.max_bytes) * 2 + 10 * 1024 * 1024
    end
    local file_sink = socketutil.file_sink(file)
    local received = 0
    local too_large = false
    local function capped_sink(chunk, sink_err)
        if chunk then
            received = received + #chunk
            if received > limit then
                too_large = true
                return nil, "download too large"
            end
        end
        return file_sink(chunk, sink_err)
    end

    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT or 15, socketutil.FILE_TOTAL_TIMEOUT or 180)
    local request = {
        url = url,
        method = "GET",
        sink = capped_sink,
        redirect = true,
        headers = {
            ["User-Agent"] = socketutil.USER_AGENT or "Mozilla/5.0 (compatible; KOReader-Storefront/1.0)",
            ["Accept"] = "application/zip, application/octet-stream, */*",
        },
    }
    local code, headers, status = socket.skip(1, http.request(request))
    socketutil:reset_timeout()

    pcall(function() file:close() end)

    if too_large then
        pcall(os.remove, temp_path)
        return false, "download too large", nil, nil, nil, false
    end

    if code == socketutil.TIMEOUT_CODE
        or code == socketutil.SSL_HANDSHAKE_CODE
        or code == socketutil.SINK_TIMEOUT_CODE then
        pcall(os.remove, temp_path)
        return false, status or code or "timeout", nil, nil, tonumber(code) or 0, true
    end

    if not headers then
        pcall(os.remove, temp_path)
        local err_text = status or code or "network error"
        return false, err_text, nil, nil, tonumber(code) or 0,
            not (tonumber(code) and tonumber(code) >= 400 and tonumber(code) < 500)
    end

    local res_code = tonumber(code) or 0
    if res_code ~= 200 then
        pcall(os.remove, temp_path)
        return false, status or ("HTTP " .. tostring(code)), nil, nil, res_code,
            not (res_code >= 400 and res_code < 500)
    end

    -- Check before the file is moved into place: patches download straight into
    -- the live patches folder.
    local Verify = require("storefront_verify")
    local verified, sha256 = false, nil
    if opts.expected then
        local ok, check_status, actual = Verify.check(temp_path, opts.expected)
        verified = ok
        if opts.expected.kind == "sha256" then
            sha256 = actual
        end
        if not ok then
            logger.warn("Storefront: download failed hash check", url, check_status)
            if opts.enforce_hash or require_verification then
                pcall(os.remove, temp_path)
                return false, _("Download verification failed. The file did not match the expected checksum."),
                    sha256, false, res_code, true
            end
        end
    end
    sha256 = sha256 or Verify.hashFile(temp_path, "sha256")

    pcall(os.remove, local_path)
    local rename_ok = os.rename(temp_path, local_path)
    if not rename_ok then
        local in_f = io.open(temp_path, "rb")
        local out_f = io.open(local_path, "wb")
        if in_f and out_f then
            while true do
                local chunk = in_f:read(16384)
                if not chunk then break end
                out_f:write(chunk)
            end
            in_f:close()
            out_f:close()
            pcall(os.remove, temp_path)
            return true, nil, sha256, verified, res_code, false
        end
        pcall(os.remove, temp_path)
        return false, _("Failed to save downloaded file"), nil, nil, res_code, false
    end

    return true, nil, sha256, verified, res_code, false
end

--- Downloads url to local_path. When the download has a published hash and a
--- mirror is configured, a failed GitHub download is retried once through the
--- mirror; the mirrored file must match the hash or it is rejected. With the
--- "always use mirror" setting the mirror is tried first, with the direct
--- GitHub URL as the fallback. Downloads without a hash never use the mirror.
local function downloadToFile(url, local_path, opts)
    local Mirror = nil
    local prefix = nil
    if opts and opts.expected then
        local ok_mirror, mod = pcall(require, "storefront_download_mirror")
        if ok_mirror and mod and mod.isMirrorable(url) then
            local configured = mod.getPrefix()
            if configured then
                Mirror = mod
                prefix = configured
            end
        end
    end

    if not Mirror then
        local ok, err, sha256, verified = downloadToFileDirect(url, local_path, opts)
        return ok, err, sha256, verified
    end

    if Mirror.isAlwaysEnabled() then
        local mirror_url = Mirror.fallbackUrl(url, nil, prefix)
        if mirror_url then
            logger.info("Storefront: downloading through the configured mirror")
            local m_ok, m_err, m_sha, m_verified = downloadToFileDirect(mirror_url, local_path, opts, true)
            if m_ok then
                return true, nil, m_sha, m_verified
            end
            local d_ok, d_err, d_sha, d_verified = downloadToFileDirect(url, local_path, opts)
            if d_ok then
                return true, nil, d_sha, d_verified
            end
            logger.warn("Storefront: mirror download failed:", tostring(m_err))
            return false, string.format("%s (mirror: %s)", tostring(d_err), tostring(m_err)), d_sha, d_verified
        end
    end

    local ok, err, sha256, verified, http_code, retryable = downloadToFileDirect(url, local_path, opts)
    if ok or not retryable then
        return ok, err, sha256, verified
    end
    local mirror_url = Mirror.fallbackUrl(url, http_code, prefix)
    if not mirror_url then
        return ok, err, sha256, verified
    end
    logger.info("Storefront: direct download failed (" .. tostring(err) .. "), retrying via the configured mirror")
    local m_ok, m_err, m_sha, m_verified = downloadToFileDirect(mirror_url, local_path, opts, true)
    if m_ok then
        return true, nil, m_sha, m_verified
    end
    logger.warn("Storefront: mirror download failed:", tostring(m_err))
    return false, string.format("%s (mirror: %s)", tostring(err), tostring(m_err)), m_sha, m_verified
end

local function extractReleaseNameFallback(repo)
    if repo and repo.name then
        return repo.name
    end
    return "plugin"
end

local function appendExtraPluginsWarning(msg, info)
    if not info or type(info.extra_plugins) ~= "table" or #info.extra_plugins == 0 then
        return msg
    end
    local skipped_str = table.concat(info.extra_plugins, ", ")
    StorefrontLogger.warn(string.format("Archive contained extra plugin folder(s) that were skipped: %s", skipped_str))
    local warning_text = string.format(_("Note: Archive contained extra plugin folder(s) that were skipped: %s"), skipped_str)
    if type(msg) == "string" and msg ~= "" then
        return msg .. "\n\n" .. warning_text
    end
    return warning_text
end

local function detectPluginFromArchive(reader, repo)
    if not reader then return nil, _("Invalid archive reader") end
    local meta_entry = nil
    local meta_depth = nil
    local meta_is_plugin = false
    local meta_matches_repo = false
    local meta_is_core = false
    local root_dirs = {}
    local encountered_koplugins = {}

    local core_plugins = nil
    local ok_m, sm = pcall(require, "storefront_match")
    if ok_m and sm and type(sm.CORE_KOREADER_PLUGINS) == "table" then
        core_plugins = sm.CORE_KOREADER_PLUGINS
    else
        core_plugins = {}
    end

    local repo_base_lower = nil
    if repo and repo.name and repo.name ~= "" then
        repo_base_lower = repo.name:gsub("%.koplugin$", ""):lower()
    end

    for entry in reader:iterate() do
        local path = entry.path
        if path then
            local root = path:match("^([^/]+)/")
            if root then root_dirs[root] = true end

            local kop_prefix, kop_name = path:match("^(.-/?([^/]+%.koplugin))/")
            if kop_prefix and kop_name then
                encountered_koplugins[kop_prefix] = kop_name
            end

            if entry.mode == "file" and (path == "_meta.lua" or path:match("/_meta%.lua$")) then
                local _, depth = path:gsub("/", "")
                local is_plugin = path:match("%.koplugin/_meta%.lua$") ~= nil
                local enclosing_dir = path:match("([^/]+)/_meta%.lua$") or ""
                local enclosing_base = enclosing_dir:gsub("%.koplugin$", ""):lower()
                local matches_repo = (repo_base_lower ~= nil and enclosing_base == repo_base_lower)
                local is_core = (core_plugins[enclosing_base .. ".koplugin"] == true) or (core_plugins[enclosing_base] == true)

                local preferred_tie = false
                if depth == meta_depth then
                    if is_plugin ~= meta_is_plugin then
                        preferred_tie = is_plugin
                    elseif matches_repo ~= meta_matches_repo then
                        preferred_tie = matches_repo
                    elseif is_core ~= meta_is_core then
                        preferred_tie = not is_core
                    else
                        preferred_tie = (path < meta_entry.path)
                    end
                end

                -- Embedded components can have metadata too. The outer plugin
                -- owns the install directory and must include those components.
                -- At equal depth prefer .koplugin, repo match, non-core, then lexical.
                if not meta_depth or depth < meta_depth or preferred_tie then
                    meta_entry = entry
                    meta_depth = depth
                    meta_is_plugin = is_plugin
                    meta_matches_repo = matches_repo
                    meta_is_core = is_core
                end
            end
        end
    end

    local plugin_dirname = nil
    if meta_entry then
        plugin_dirname = meta_entry.path:match("([^/]+%.koplugin)/_meta%.lua$")
            or meta_entry.path:match("([^/]+)/_meta%.lua$")
    end

    if not plugin_dirname then
        for root in pairs(root_dirs) do
            if root:match("%.koplugin$") then
                plugin_dirname = root
                break
            end
        end
    end

    if not plugin_dirname then
        local fallback = extractReleaseNameFallback(repo)
        if fallback and fallback ~= "" then
            plugin_dirname = fallback:match("%.koplugin$") and fallback or (fallback .. ".koplugin")
        end
    end

    if not plugin_dirname then
        return nil, _("Could not detect .koplugin folder in archive")
    end

    local prefix = nil
    if meta_entry then
        prefix = meta_entry.path:match("^(.*_meta%.lua)$"):gsub("_meta%.lua$", "")
    else
        prefix = plugin_dirname .. "/"
    end

    if plugin_dirname then
        if repo and repo.name and repo.name ~= "" then
            local repo_dirname = repo.name:match("%.koplugin$") and repo.name or (repo.name .. ".koplugin")
            local clean_repo_base = repo.name:gsub("%.koplugin$", "")
            if plugin_dirname:find(clean_repo_base, 1, true) then
                plugin_dirname = repo_dirname
            end
        end

        local koplugin_match = plugin_dirname:match("(.*%.koplugin)")
        if koplugin_match then
            plugin_dirname = koplugin_match
        else
            plugin_dirname = plugin_dirname:gsub("%-[%w_%-]+$", "")
            if not plugin_dirname:match("%.koplugin$") then
                plugin_dirname = plugin_dirname .. ".koplugin"
            end
        end
    end

    local extra_map = {}
    local norm_chosen = plugin_dirname and plugin_dirname:lower()
    for kop_path, kop_name in pairs(encountered_koplugins) do
        local is_inside_prefix = false
        if prefix and prefix ~= "" then
            if kop_path:sub(1, #prefix) == prefix then
                is_inside_prefix = true
            end
        end
        if not is_inside_prefix and kop_name:lower() ~= norm_chosen then
            extra_map[kop_name] = true
        end
    end

    local extra_plugins = nil
    local extra_list = {}
    for name in pairs(extra_map) do
        table.insert(extra_list, name)
    end
    if #extra_list > 0 then
        table.sort(extra_list)
        extra_plugins = extra_list
    end

    return {
        plugin_dirname = plugin_dirname,
        prefix = prefix,
        meta_entry = meta_entry,
        extra_plugins = extra_plugins,
    }
end

local function extractPluginToUserDir(reader, info, dest_root)
    if not reader or not info or not info.plugin_dirname then
        return false, _("Invalid extraction parameters")
    end

    -- Refuse the whole archive before writing anything if part of it could
    -- escape the plugin folder.
    local safe, reason = require("storefront_extract_guard").checkArchive(reader, info.plugin_dirname, info.prefix)
    if not safe then
        logger.warn("Storefront: refusing plugin archive:", reason)
        return false, _("Invalid plugin archive.")
    end

    local target_dir = dest_root .. "/" .. info.plugin_dirname
    util.makePath(target_dir)

    local prefix = info.prefix or ""
    local extracted_any = false

    local protected_configs = {
        ["storefront_config.lua"] = true,
        ["storefront_configuration.lua"] = true,
    }

    for entry in reader:iterate() do
        local path = entry.path
        if path and path:sub(1, #prefix) == prefix then
            local rel_path = path:sub(#prefix + 1)
            if rel_path and rel_path ~= "" then
                local full_dst = target_dir .. "/" .. rel_path
                if entry.mode == "directory" then
                    util.makePath(full_dst)
                elseif entry.mode == "file" then
                    local is_protected = protected_configs[rel_path] and (lfs.attributes(full_dst, "mode") == "file")
                    if not is_protected then
                        local parent = full_dst:match("^(.*)/")
                        if parent then util.makePath(parent) end

                        local dst_to_extract = full_dst
                        local is_native = isNativeLibraryPath(rel_path)
                        local target_exists = (lfs.attributes(full_dst, "mode") == "file")

                        if is_native and target_exists then
                            dst_to_extract = full_dst .. ".new"
                            os.remove(dst_to_extract)
                        end

                        reader:extractToPath(entry.path, dst_to_extract)
                        extracted_any = true

                        if is_native and target_exists then
                            stageNativeLibrary(dst_to_extract, full_dst)
                            installSafeExitHook()
                        else
                            os.remove(full_dst .. ".new")
                        end
                    end
                end
            end
        end
    end

    if not extracted_any then
        return false, _("No plugin files were extracted")
    end

    return true, target_dir
end

function M:init(Storefront)
    recoverStagedNativeLibsOnStartup()
    installSafeExitHook()
    function Storefront:resolveNewInstallDestination(callback, on_cancel)
        local REMEMBERED_PLUGIN_INSTALL_PATH_KEY = "remembered_plugin_install_path"
        local ok_cfg, StorefrontConfig = pcall(require, "storefront_config")
        if not ok_cfg then
            ok_cfg, StorefrontConfig = pcall(require, "storefront_configuration")
        end
        if not ok_cfg then
            StorefrontConfig = {}
        end

        local ok_settings, StorefrontSettings = pcall(require, "storefront_settings")
        if not ok_settings or not StorefrontSettings then
            local ok_ls, LuaSettings = pcall(require, "luasettings")
            StorefrontSettings = ok_ls and LuaSettings:open(DataStorage:getSettingsDir() .. "/Storefront.lua")
        end

        local config_override = StorefrontConfig.plugin_install_path
        local remembered_path = StorefrontSettings and StorefrontSettings:readSetting(REMEMBERED_PLUGIN_INSTALL_PATH_KEY)
        local hidden_paths = (StorefrontSettings and StorefrontSettings:readSetting(PluginPaths.HIDDEN_PLUGIN_PATHS_KEY)) or {}

        local dest_root, needs_prompt, candidates, all_hidden =
            PluginPaths.resolveInstallDestination(config_override, remembered_path, hidden_paths)

        if all_hidden then
            self:showConfirmDialog{
                title = _("Install to Default?"),
                text = _("All of your custom plugin folders are currently hidden (see Manage plugin paths). Install to the default plugin folder anyway?"),
                ok_text = _("Install to default"),
                cancel_text = _("Cancel"),
                ok_callback = function()
                    callback(PluginPaths.getDefaultPluginsRoot())
                end,
                cancel_callback = function()
                    if on_cancel then on_cancel() end
                end,
            }
            return
        end

        if not needs_prompt then
            callback(dest_root)
            return
        end

        local options = {}
        for _, p in ipairs(candidates or {}) do
            table.insert(options, p)
        end
        table.insert(options, PluginPaths.getDefaultPluginsRoot())

        local remember_choice = false
        local dialog
        local buttons = {}
        for _, path_option in ipairs(options) do
            local chosen_path = path_option
            table.insert(buttons, {
                {
                    text = chosen_path,
                    background = Blitbuffer.COLOR_WHITE,
                    callback = function()
                        UIManager:close(dialog)
                        if remember_choice and StorefrontSettings then
                            StorefrontSettings:saveSetting(REMEMBERED_PLUGIN_INSTALL_PATH_KEY, chosen_path)
                            StorefrontSettings:flush()
                        end
                        callback(chosen_path)
                    end,
                },
            })
        end

        table.insert(buttons, {
            {
                text = _("Cancel"),
                background = Blitbuffer.COLOR_WHITE,
                callback = function()
                    UIManager:close(dialog)
                    if on_cancel then on_cancel() end
                end,
            },
        })

        dialog = ButtonDialog:new{
            title = _("Multiple custom plugin folders are configured. Where should this plugin be installed?"),
            title_align = "center",
            buttons = buttons,
        }

        local CheckButton = require("ui/widget/checkbutton")
        local remember_checkbox = CheckButton:new{
            text = _("Always install here (don't ask again)"),
            checked = false,
            parent = dialog,
            callback = function()
                remember_choice = not remember_choice
            end,
        }
        dialog:addWidget(remember_checkbox)

        UIManager:show(dialog)
    end

    function Storefront:renderAssetPickerModal(repo, release, custom_assets, saved_ctx)
        local storefront_theme = require("storefront_theme")
        local sc = function(val) return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val end
        local item_key = repo and repo.name or ""
        local initial_preferred = InstallStore.getPreferredAsset(item_key)

        local selected_asset = custom_assets and custom_assets[1]
        if initial_preferred and custom_assets then
            for _, a in ipairs(custom_assets) do
                if a.name and (a.name == initial_preferred or a.name:find(initial_preferred, 1, true)) then
                    selected_asset = a
                    break
                end
            end
        end

        local sw = Device.screen:getWidth()
        local sh = Device.screen:getHeight()
        local dialog_w = math.min(sw - sc(20), sc(440))

        local ui_font_size = storefront_theme.face_label_size or 18
        local title_font_size = storefront_theme.title_font_size or 22

        local StorefrontUtils = require("storefront_utils")
        local card_padding = sc(14)
        local card_border = storefront_theme.border_window or sc(2)
        local inner_w = dialog_w - (card_padding * 2) - (card_border * 2)

        local title_text = string.format(_("Choose Build — %s"), repo and repo.name or "Plugin")
        local dynamic_title_size = StorefrontUtils.calcDynamicFontSize(title_text, inner_w, "cfont", title_font_size, 12, true)
        local title_label = TextBoxWidget:new{
            text = title_text,
            face = Font:getFace("cfont", dynamic_title_size),
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
            width = inner_w,
            alignment = "center",
        }

        local title_container = FrameContainer:new{
            padding = 0,
            bordersize = 0,
            width = inner_w,
            title_label,
        }

        local list_vg = VerticalGroup:new{ align = "left" }
        local overlay
        local row_widgets = {}

        local function update_rows()
            for _, rw in ipairs(row_widgets) do
                local is_selected = selected_asset and rw.asset.name == selected_asset.name
                local indicator = is_selected and "● " or "○ "
                local size_fmt = rw.asset.size and string.format(" (%d KB)", math.floor(rw.asset.size / 1024)) or ""
                local display_text = indicator .. rw.asset.name .. size_fmt

                rw.text_widget:setText(display_text)
                rw.frame.bordersize = is_selected and (storefront_theme.border_btn or sc(2)) or sc(1)
            end
            UIManager:setDirty(overlay, "ui")
        end

        local text_avail_w = inner_w - sc(24)

        for _, asset in ipairs(custom_assets) do
            local is_selected = selected_asset and asset.name == selected_asset.name
            local indicator = is_selected and "● " or "○ "
            local size_fmt = asset.size and string.format(" (%d KB)", math.floor(asset.size / 1024)) or ""
            local display_text = indicator .. asset.name .. size_fmt

            local dynamic_font_size = StorefrontUtils.calcDynamicFontSize(display_text, text_avail_w, "cfont", ui_font_size, 12, true)
            local text_w = TextWidget:new{
                text = display_text,
                face = Font:getFace("cfont", dynamic_font_size),
                bold = is_selected,
                fgcolor = Blitbuffer.COLOR_BLACK,
            }

            local row_frame = FrameContainer:new{
                padding = sc(8),
                padding_left = sc(12),
                padding_right = sc(12),
                bordersize = is_selected and (storefront_theme.border_btn or sc(2)) or sc(1),
                radius = sc(8),
                background = Blitbuffer.COLOR_WHITE,
                color = Blitbuffer.COLOR_BLACK,
                width = inner_w,
                LeftContainer:new{
                    dimen = Geom:new{ w = text_avail_w, h = sc(22) },
                    text_w,
                },
            }

            local asset_ref = asset
            local item = InputContainer:new{ row_frame }
            item.frame = row_frame
            item.asset = asset_ref
            table.insert(row_widgets, {
                asset = asset_ref,
                frame = row_frame,
                text_widget = text_w,
                item = item,
            })

            item.ges_events = {
                Tap = {
                    GestureRange:new{
                        ges = "tap",
                        range = function()
                            local dim = item.dimen
                            if not dim then return Geom:new{ x = -1, y = -1, w = 1, h = 1 } end
                            return Geom:new{
                                x = dim.x or 0,
                                y = dim.y or 0,
                                w = inner_w,
                                h = row_frame:getSize().h or sc(38),
                            }
                        end
                    }
                }
            }

            item.onTap = function()
                selected_asset = asset_ref
                update_rows()
                return true
            end
            item.isFocusable = function(self)
                return true
            end
            item.onFocus = function(self)
                if self.frame then
                    self.frame.invert = true
                    UIManager:setDirty(self.show_parent or self, "fast")
                end
                return true
            end
            item.onUnfocus = function(self)
                if self.frame then
                    self.frame.invert = false
                    UIManager:setDirty(self.show_parent or self, "fast")
                end
                return true
            end
            item.onTapSelect = function(self)
                selected_asset = asset_ref
                update_rows()
                return true
            end

            table.insert(list_vg, item)
            table.insert(list_vg, VerticalSpan:new{ width = sc(6) })
        end

        local btn_gap = sc(10)
        local btn_w = math.floor((inner_w - btn_gap) / 2)

        local install_btn = Button:new{
            text = _("Install"),
            text_font_color = Blitbuffer.COLOR_WHITE,
            background = Blitbuffer.COLOR_BLACK,
            bordersize = 0,
            radius = storefront_theme.radius_btn or sc(18),
            padding = sc(10),
            width = btn_w,
            callback = function()
                UIManager:close(overlay, "ui")
                self.pending_install_context = saved_ctx
                if selected_asset then
                    self:installPluginFromReleaseAsset(repo, release, selected_asset)
                else
                    self:_installPluginFromRepoInternal(repo)
                end
            end,
        }
        if install_btn.label_widget then
            install_btn.label_widget.fgcolor = Blitbuffer.COLOR_WHITE
        end

        local cancel_btn = Button:new{
            text = _("Cancel"),
            bordersize = sc(1),
            radius = storefront_theme.radius_btn or sc(18),
            padding = sc(10),
            width = btn_w,
            callback = function()
                UIManager:close(overlay, "ui")
                if saved_ctx and saved_ctx.batch_callback then
                    local cb = saved_ctx.batch_callback
                    saved_ctx.batch_callback = nil
                    cb(false, "Cancelled asset selection")
                else
                    self.pending_install_context = nil
                end
            end,
        }

        local btn_row = HorizontalGroup:new{
            align = "center",
            install_btn,
            HorizontalSpan:new{ width = btn_gap },
            cancel_btn,
        }

        local btn_container = FrameContainer:new{
            padding = 0,
            bordersize = 0,
            width = inner_w,
            btn_row,
        }

        local content_vg = VerticalGroup:new{
            align = "center",
            title_container,
            VerticalSpan:new{ width = sc(10) },
            LineWidget:new{
                dimen = Geom:new{ w = inner_w, h = sc(1) },
                background = Blitbuffer.COLOR_BLACK,
            },
            VerticalSpan:new{ width = sc(12) },
            list_vg,
            VerticalSpan:new{ width = sc(6) },
            btn_container,
        }

        local card = FrameContainer:new{
            padding = card_padding,
            radius = storefront_theme.radius_window or sc(12),
            bordersize = card_border,
            color = Blitbuffer.COLOR_BLACK,
            background = storefront_theme.color_bg or Blitbuffer.COLOR_WHITE,
            content_vg,
        }

        local FocusManager = require("ui/widget/focusmanager")
        local layout = {}
        for _, rw in ipairs(row_widgets) do
            table.insert(layout, { rw.item })
        end
        table.insert(layout, { install_btn, cancel_btn })

        local Input = Device and Device.input
        local key_events = {
            Close = { { "Back" }, { "Escape" } }
        }
        if Input and Input.group and Input.group.Back then
            table.insert(key_events.Close, { Input.group.Back })
        end

        overlay = FocusManager:new{
            align = "center",
            vertical_align = "center",
            dimen = Geom:new{ w = sw, h = sh },
            layout = layout,
            selected = { x = 1, y = 1 },
            key_events = key_events,
            card,
        }

        for _, rw in ipairs(row_widgets) do
            rw.item.show_parent = overlay
        end
        install_btn.show_parent = overlay
        cancel_btn.show_parent = overlay

        overlay.onClose = function()
            UIManager:close(overlay, "ui")
            if saved_ctx and saved_ctx.batch_callback then
                local cb = saved_ctx.batch_callback
                saved_ctx.batch_callback = nil
                cb(false, "Cancelled asset selection")
            else
                self.pending_install_context = nil
            end
            return true
        end

        UIManager:show(overlay, "ui")
    end

    function Storefront:renderBranchPickerModal(repo, branches, default_branch)
        local storefront_theme = require("storefront_theme")
        local sc = function(val) return (Device and Device.screen and Device.screen.scaleBySize and Device.screen:scaleBySize(val)) or val end
        local sw = Device.screen:getWidth()
        local sh = Device.screen:getHeight()
        local dialog_w = math.min(sw - sc(20), sc(440))

        local ui_font_size = storefront_theme.face_label_size or 18
        local title_font_size = storefront_theme.title_font_size or 22

        local selected_branch = (branches and branches[1] and branches[1].name) or default_branch
        local current_page = 1
        local all_branches = branches or {}
        local total_items = #all_branches

        local card_padding = sc(14)
        local card_border = storefront_theme.border_window or sc(2)
        local inner_w = dialog_w - (card_padding * 2) - (card_border * 2)

        -- Determine items per page based on available screen height
        local max_dialog_h = sh - sc(40)
        local fixed_header_h = sc(60)
        local fixed_footer_h = sc(55)
        local pagination_h = sc(40)
        local row_h = sc(46)
        local available_list_h = max_dialog_h - fixed_header_h - fixed_footer_h - pagination_h
        local items_per_page = math.max(3, math.min(6, math.floor(available_list_h / row_h)))
        local total_pages = math.max(1, math.ceil(total_items / items_per_page))

        local overlay
        local refreshModal

        refreshModal = function()
            if overlay then
                local old_overlay = overlay
                overlay = nil
                old_overlay.onClose = nil
                UIManager:close(old_overlay, "ui")
            end

            if current_page > total_pages then current_page = total_pages end
            if current_page < 1 then current_page = 1 end

            local StorefrontUtils = require("storefront_utils")
            local title_text = string.format(_("Choose Branch — %s"), repo and repo.name or "Plugin")
            local dynamic_title_size = StorefrontUtils.calcDynamicFontSize(title_text, inner_w, "cfont", title_font_size, 12, true)
            local title_label = TextBoxWidget:new{
                text = title_text,
                face = Font:getFace("cfont", dynamic_title_size),
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
                width = inner_w,
                alignment = "center",
            }

            local title_container = FrameContainer:new{
                padding = 0,
                bordersize = 0,
                width = inner_w,
                title_label,
            }

            local list_vg = VerticalGroup:new{ align = "left" }
            local row_widgets = {}

            local function update_rows()
                for _, rw in ipairs(row_widgets) do
                    local is_selected = selected_branch and rw.branch_name == selected_branch
                    local indicator = is_selected and "● " or "○ "
                    local is_def = rw.branch_name == default_branch
                    local def_fmt = is_def and " ★" or ""
                    local display_text = indicator .. rw.branch_name .. def_fmt

                    rw.text_widget:setText(display_text)
                    rw.frame.bordersize = is_selected and (storefront_theme.border_btn or sc(2)) or sc(1)
                end
                if overlay then
                    UIManager:setDirty(overlay, "ui")
                end
            end

            local text_avail_w = inner_w - sc(24)
            local start_idx = (current_page - 1) * items_per_page + 1
            local end_idx = math.min(total_items, current_page * items_per_page)

            for i = start_idx, end_idx do
                local branch_obj = all_branches[i]
                local bname = branch_obj.name or ""
                local is_selected = selected_branch and bname == selected_branch
                local indicator = is_selected and "● " or "○ "
                local is_def = bname == default_branch
                local def_fmt = is_def and " ★" or ""
                local display_text = indicator .. bname .. def_fmt

                local dynamic_font_size = StorefrontUtils.calcDynamicFontSize(display_text, text_avail_w, "cfont", ui_font_size, 12, true)
                local text_w = TextWidget:new{
                    text = display_text,
                    face = Font:getFace("cfont", dynamic_font_size),
                    bold = is_selected,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                }

                local row_frame = FrameContainer:new{
                    padding = sc(8),
                    padding_left = sc(12),
                    padding_right = sc(12),
                    bordersize = is_selected and (storefront_theme.border_btn or sc(2)) or sc(1),
                    radius = sc(8),
                    background = Blitbuffer.COLOR_WHITE,
                    color = Blitbuffer.COLOR_BLACK,
                    width = inner_w,
                    LeftContainer:new{
                        dimen = Geom:new{ w = text_avail_w, h = sc(22) },
                        text_w,
                    },
                }

                local branch_ref = bname
                local item = InputContainer:new{ row_frame }
                item.frame = row_frame
                item.branch_name = branch_ref
                table.insert(row_widgets, {
                    branch_name = branch_ref,
                    frame = row_frame,
                    text_widget = text_w,
                    item = item,
                })

                item.ges_events = {
                    Tap = {
                        GestureRange:new{
                            ges = "tap",
                            range = function()
                                local dim = item.dimen
                                if not dim then return Geom:new{ x = -1, y = -1, w = 1, h = 1 } end
                                return Geom:new{
                                    x = dim.x or 0,
                                    y = dim.y or 0,
                                    w = inner_w,
                                    h = row_frame:getSize().h or sc(38),
                                }
                            end
                        }
                    }
                }

                item.onTap = function()
                    selected_branch = branch_ref
                    update_rows()
                    return true
                end
                item.isFocusable = function(self)
                    return true
                end
                item.onFocus = function(self)
                    if self.frame then
                        self.frame.invert = true
                        UIManager:setDirty(self.show_parent or self, "fast")
                    end
                    return true
                end
                item.onUnfocus = function(self)
                    if self.frame then
                        self.frame.invert = false
                        UIManager:setDirty(self.show_parent or self, "fast")
                    end
                    return true
                end
                item.onTapSelect = function(self)
                    selected_branch = branch_ref
                    update_rows()
                    return true
                end

                table.insert(list_vg, item)
                table.insert(list_vg, VerticalSpan:new{ width = sc(6) })
            end

            -- Pagination Row (when total_pages > 1)
            local pagination_container
            local prev_page_btn, next_page_btn
            if total_pages > 1 then
                local is_prev_active = current_page > 1
                local is_next_active = current_page < total_pages
                local pag_btn_w = sc(38)

                prev_page_btn = Button:new{
                    text = "‹",
                    text_font_size = 18,
                    bold = true,
                    bordersize = sc(1),
                    color = is_prev_active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_LIGHT_GRAY,
                    radius = sc(3),
                    padding = sc(3),
                    width = pag_btn_w,
                    background = is_prev_active and Blitbuffer.COLOR_WHITE or Blitbuffer.Color8(240),
                    text_font_color = is_prev_active and Blitbuffer.COLOR_BLACK or Blitbuffer.Color8(160),
                    callback = function()
                        if current_page > 1 then
                            current_page = current_page - 1
                            refreshModal()
                        end
                    end,
                }

                local page_text = TextWidget:new{
                    text = string.format(_("Page %d of %d"), current_page, total_pages),
                    face = Font:getFace("cfont", 14),
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                }

                next_page_btn = Button:new{
                    text = "›",
                    text_font_size = 18,
                    bold = true,
                    bordersize = sc(1),
                    color = is_next_active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_LIGHT_GRAY,
                    radius = sc(3),
                    padding = sc(3),
                    width = pag_btn_w,
                    background = is_next_active and Blitbuffer.COLOR_WHITE or Blitbuffer.Color8(240),
                    text_font_color = is_next_active and Blitbuffer.COLOR_BLACK or Blitbuffer.Color8(160),
                    callback = function()
                        if current_page < total_pages then
                            current_page = current_page + 1
                            refreshModal()
                        end
                    end,
                }

                local pag_hg = HorizontalGroup:new{
                    align = "center",
                    prev_page_btn,
                    HorizontalSpan:new{ width = sc(16) },
                    page_text,
                    HorizontalSpan:new{ width = sc(16) },
                    next_page_btn,
                }
                pagination_container = FrameContainer:new{
                    padding = 0,
                    bordersize = 0,
                    width = inner_w,
                    CenterContainer:new{
                        dimen = Geom:new{ w = inner_w, h = sc(32) },
                        pag_hg,
                    }
                }
            end

            local btn_gap = sc(10)
            local btn_w = math.floor((inner_w - btn_gap) / 2)
            local install_btn = Button:new{
                text = _("Install"),
                text_font_color = Blitbuffer.COLOR_WHITE,
                background = Blitbuffer.COLOR_BLACK,
                bordersize = 0,
                radius = storefront_theme.radius_btn or sc(18),
                padding = sc(10),
                width = btn_w,
                callback = function()
                    if not selected_branch then return end
                    UIManager:close(overlay, "ui")

                    self:showConfirmDialog{
                        title = string.format(_("confirm_branch_install_title"), selected_branch),
                        text = _("confirm_branch_install_body"),
                        ok_text = _("Install"),
                        cancel_text = _("Cancel"),
                        ok_callback = function()
                            self:installPluginFromBranch(repo, selected_branch)
                        end,
                    }
                end,
            }
            if install_btn.label_widget then
                install_btn.label_widget.fgcolor = Blitbuffer.COLOR_WHITE
            end

            local cancel_btn = Button:new{
                text = _("Cancel"),
                bordersize = sc(1),
                radius = storefront_theme.radius_btn or sc(18),
                padding = sc(10),
                width = btn_w,
                callback = function()
                    UIManager:close(overlay, "ui")
                end,
            }

            local btn_row = HorizontalGroup:new{
                align = "center",
                install_btn,
                HorizontalSpan:new{ width = btn_gap },
                cancel_btn,
            }

            local btn_container = FrameContainer:new{
                padding = 0,
                bordersize = 0,
                width = inner_w,
                btn_row,
            }

            local content_items = {
                title_container,
                VerticalSpan:new{ width = sc(10) },
                LineWidget:new{
                    dimen = Geom:new{ w = inner_w, h = sc(1) },
                    background = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = sc(12) },
                list_vg,
            }
            if pagination_container then
                table.insert(content_items, pagination_container)
                table.insert(content_items, VerticalSpan:new{ width = sc(6) })
            else
                table.insert(content_items, VerticalSpan:new{ width = sc(6) })
            end
            table.insert(content_items, btn_container)

            local content_vg = VerticalGroup:new(content_items)
            content_vg.align = "center"

            local card = FrameContainer:new{
                padding = card_padding,
                radius = storefront_theme.radius_window or sc(12),
                bordersize = card_border,
                color = Blitbuffer.COLOR_BLACK,
                background = storefront_theme.color_bg or Blitbuffer.COLOR_WHITE,
                content_vg,
            }

            local FocusManager = require("ui/widget/focusmanager")
            local layout = {}
            for _, rw in ipairs(row_widgets) do
                table.insert(layout, { rw.item })
            end
            if prev_page_btn and next_page_btn then
                table.insert(layout, { prev_page_btn, next_page_btn })
            end
            table.insert(layout, { install_btn, cancel_btn })

            local Input = Device and Device.input
            local key_events = {
                Close = { { "Back" }, { "Escape" } },
            }
            if total_pages > 1 then
                key_events.NextPage = { { "PageDown" } }
                key_events.PrevPage = { { "PageUp" } }
            end
            if Input and Input.group then
                if Input.group.Back then
                    table.insert(key_events.Close, { Input.group.Back })
                end
                if total_pages > 1 then
                    if Input.group.PgFwd then
                        table.insert(key_events.NextPage, { Input.group.PgFwd })
                    end
                    if Input.group.PgBack then
                        table.insert(key_events.PrevPage, { Input.group.PgBack })
                    end
                end
            end

            overlay = FocusManager:new{
                align = "center",
                vertical_align = "center",
                dimen = Geom:new{ w = sw, h = sh },
                layout = layout,
                selected = { x = 1, y = 1 },
                key_events = key_events,
                card,
            }

            for _, rw in ipairs(row_widgets) do
                rw.item.show_parent = overlay
            end
            if prev_page_btn then prev_page_btn.show_parent = overlay end
            if next_page_btn then next_page_btn.show_parent = overlay end
            install_btn.show_parent = overlay
            cancel_btn.show_parent = overlay

            overlay.onNextPage = function()
                if current_page < total_pages then
                    current_page = current_page + 1
                    refreshModal()
                    return true
                end
            end

            overlay.onPrevPage = function()
                if current_page > 1 then
                    current_page = current_page - 1
                    refreshModal()
                    return true
                end
            end

            overlay.onClose = function()
                UIManager:close(overlay, "ui")
                return true
            end

            UIManager:show(overlay, "ui")
        end

        refreshModal()
    end

    function Storefront:showBranchPickerDialog(repo)
        if not repo then return end
        local owner = repo.owner or (repo.data and repo.data.owner and (type(repo.data.owner) == "string" and repo.data.owner or repo.data.owner.login))
        local repo_name = repo.name or (repo.data and repo.data.name)
        if not owner or not repo_name then
            UIManager:show(InfoMessage:new{ text = _("Missing repository metadata."), timeout = 4 })
            return
        end

        local default_branch = repo.default_branch or (repo.data and repo.data.default_branch) or "main"

        NetworkMgr:runWhenOnline(function()
            local Toast = require("storefront_toast")
            local progress_toast = Toast.show(_("fetching_branches"), 0)
            if UIManager.forceRePaint then UIManager:forceRePaint() end

            local branches, err = GitHub.fetchBranches(owner, repo_name)
            if progress_toast and progress_toast.close then progress_toast:close() end

            if not branches or #branches == 0 then
                -- If branches endpoint failed or returned empty, fallback to offering the default branch
                branches = { { name = default_branch } }
            else
                -- Float default branch to the top
                local reordered = {}
                local seen = {}
                for _, b in ipairs(branches) do
                    if b.name == default_branch then
                        table.insert(reordered, b)
                        seen[b.name] = true
                        break
                    end
                end
                for _, b in ipairs(branches) do
                    if not seen[b.name] then
                        table.insert(reordered, b)
                        seen[b.name] = true
                    end
                end
                branches = reordered
            end

            local function openModal()
                local ok_render, render_err = pcall(function()
                    self:renderBranchPickerModal(repo, branches, default_branch)
                end)
                if not ok_render then
                    logger.warn("Failed to render branch picker modal", render_err)
                    UIManager:show(InfoMessage:new{
                        text = _("Failed to display branch list.") .. "\n" .. tostring(render_err),
                        timeout = 6,
                    })
                end
            end

            if UIManager.nextTick then
                UIManager:nextTick(openModal)
            else
                openModal()
            end
        end)
    end

    function Storefront:promptPluginInstallOptions(repo, release_override, force_show_picker)
        if not repo then
            if self.pending_install_context and self.pending_install_context.batch_callback then
                local cb = self.pending_install_context.batch_callback
                self.pending_install_context.batch_callback = nil
                cb(false, "Missing repository metadata")
            end
            return
        end

        local owner = repo.owner or (repo.data and repo.data.owner and (type(repo.data.owner) == "string" and repo.data.owner or repo.data.owner.login))
        if not owner or not repo.name then
            UIManager:show(InfoMessage:new{ text = _("Missing repository metadata for installation."), timeout = 4 })
            if self.pending_install_context and self.pending_install_context.batch_callback then
                local cb = self.pending_install_context.batch_callback
                self.pending_install_context.batch_callback = nil
                cb(false, "Missing repository metadata for installation")
            end
            return
        end

        local saved_ctx = self.pending_install_context

        NetworkMgr:runWhenOnline(function()
            self.pending_install_context = saved_ctx
            local ok_run, run_err = pcall(function()
                local release, release_err
                if release_override and type(release_override) == "table" then
                    release = release_override
                    local override_tag = release.tag_name or release.release_tag_name
                    if (not release.assets or #release.assets == 0) and override_tag then
                        local full_release = GitHub.fetchReleaseByTag and GitHub.fetchReleaseByTag(owner, repo.name, override_tag)
                        if full_release and type(full_release) == "table" and full_release.assets and #full_release.assets > 0 then
                            release = full_release
                        end
                    end
                else
                    local ctx_record = saved_ctx and saved_ctx.plugin and InstallStore.get(saved_ctx.plugin.dirname)
                    local allow_prerelease = self.isPreReleaseAllowedForPlugin and self:isPreReleaseAllowedForPlugin(repo, ctx_record, saved_ctx and saved_ctx.plugin and saved_ctx.plugin.dirname)

                    local catalog_mode = GitHub.getCatalogMode and GitHub.getCatalogMode() or "static"
                    local catalog_repo = Cache.getRepo and (
                        Cache.getRepo("plugin", repo.full_name or repo.name)
                        or (repo.owner and repo.name and Cache.getRepo("plugin", repo.owner .. "/" .. repo.name))
                    )
                    local catalog_release = nil
                    if catalog_mode == "static" then
                        if allow_prerelease then
                            catalog_release = (repo and repo.latest_prerelease)
                                or (repo and repo.data and repo.data.latest_prerelease)
                                or (catalog_repo and catalog_repo.latest_prerelease)
                                or (catalog_repo and catalog_repo.data and catalog_repo.data.latest_prerelease)
                        end
                        if not catalog_release then
                            catalog_release = (repo and repo.latest_release)
                                or (repo and repo.data and repo.data.latest_release)
                                or (catalog_repo and catalog_repo.latest_release)
                                or (catalog_repo and catalog_repo.data and catalog_repo.data.latest_release)
                        end
                    end

                    local has_catalog_assets = catalog_release and type(catalog_release) == "table"
                        and catalog_release.assets and type(catalog_release.assets) == "table" and #catalog_release.assets > 0

                    if has_catalog_assets then
                        release = catalog_release
                    else
                        local progress = self:showFetchingProgress(_("Fetching release info…"))
                        if allow_prerelease then
                            local rels, err = GitHub.fetchReleases(owner, repo.name, { per_page = 10, max_pages = 1 })
                            if rels and #rels > 0 then
                                local filtered = StorefrontUtils.filterPluginReleases(rels)
                                for _, rel in ipairs(filtered) do
                                    if not rel.draft then
                                        release = rel
                                        break
                                    end
                                end
                            end
                            if release and (not release.assets or #release.assets == 0) and release.tag_name then
                                local full_rel = GitHub.fetchReleaseByTag and GitHub.fetchReleaseByTag(owner, repo.name, release.tag_name)
                                if full_rel and type(full_rel) == "table" and full_rel.assets and #full_rel.assets > 0 then
                                    release = full_rel
                                end
                            end
                        end
                        if not release then
                            release, release_err = GitHub.fetchLatestRelease(owner, repo.name)
                            if release and not StorefrontUtils.isPluginRelease(release) then
                                local rels, _rel_err = GitHub.fetchReleases(owner, repo.name, { per_page = 10, max_pages = 1 })
                                if rels and #rels > 0 then
                                    local filtered = StorefrontUtils.filterPluginReleases(rels)
                                    local matched_stable
                                    for _, rel in ipairs(filtered) do
                                        if not rel.draft and not rel.prerelease then
                                            matched_stable = rel
                                            break
                                        end
                                    end
                                    if matched_stable then
                                        release = matched_stable
                                    end
                                end
                            end
                        end
                        if progress and progress.close then
                            progress.close()
                        end
                    end
                end

                local assets = release and release.assets
                local custom_assets = {}
                local koplugin_assets = {}

                if type(assets) == "table" then
                    for _, asset in ipairs(assets) do
                        local name = asset and asset.name
                        local url = asset and asset.browser_download_url
                        if name and url and name:lower():match("%.zip$") then
                            table.insert(custom_assets, asset)
                            if name:lower():find("koplugin", 1, true) then
                                table.insert(koplugin_assets, asset)
                            end
                        end
                    end
                end

                local is_update = saved_ctx and saved_ctx.mode == "update"
                local target_candidates = (#koplugin_assets > 0) and koplugin_assets or custom_assets

                if #target_candidates == 1 then
                    self.pending_install_context = saved_ctx
                    self:installPluginFromReleaseAsset(repo, release, target_candidates[1])
                    return
                end

                if #target_candidates > 1 then
                    local prev_asset = nil
                    if is_update then
                        local plugin_dir = saved_ctx.plugin and saved_ctx.plugin.dirname
                        local rec = plugin_dir and InstallStore.get and InstallStore.get(plugin_dir)
                        prev_asset = (rec and rec.asset_filename)
                            or (plugin_dir and InstallStore.getPreferredAsset(plugin_dir))
                            or InstallStore.getPreferredAsset(repo.name)
                    else
                        prev_asset = InstallStore.getPreferredAsset(repo.name)
                    end

                    local matched_asset = findMatchingAssetForUpdate(prev_asset, target_candidates)
                    if matched_asset then
                        self.pending_install_context = saved_ctx
                        self:installPluginFromReleaseAsset(repo, release, matched_asset)
                        return
                    end

                    self:renderAssetPickerModal(repo, release, target_candidates, saved_ctx)
                    return
                end

                local tag_name = (release and release.release_tag_name and release.release_tag_name ~= "") and release.release_tag_name
                    or ((release and release.tag_name and release.tag_name ~= "") and release.tag_name or nil)
                local download_url = (release and release.zipball_url) or (tag_name and string.format("https://github.com/%s/%s/archive/refs/tags/%s.zip", owner, repo.name, tag_name))
                
                if download_url then
                    local display_tag = (release and (release.version or release.tag_name)) or tag_name or "latest"
                    local source_code_name = string.format("Source code (%s.zip)", display_tag)
                    self.pending_install_context = saved_ctx
                    self:installPluginFromReleaseAsset(repo, release or { tag_name = tag_name }, {
                        name = source_code_name,
                        browser_download_url = download_url,
                    })
                else
                    self.pending_install_context = saved_ctx
                    self:_installPluginFromRepoInternal(repo)
                end
            end)
            if not ok_run then
                StorefrontLogger.err(string.format("promptPluginInstallOptions error: %s", tostring(run_err)))
                if saved_ctx and saved_ctx.batch_callback then
                    local cb = saved_ctx.batch_callback
                    saved_ctx.batch_callback = nil
                    cb(false, tostring(run_err))
                end
            end
        end)
    end

    function Storefront:installPluginFromRepo(repo)
        if not repo then
            return
        end
        self:promptPluginInstallOptions(repo, nil, true)
    end

    function Storefront:_installPluginFromRepoInternal(repo)
        local download_result
        local is_repo_batch = (_G.G_storefront_batch_updating == true) or (self.pending_install_context and self.pending_install_context.is_batch)

        if (repo.kind or "plugin") ~= "plugin" then
            if not is_repo_batch then
                UIManager:show(InfoMessage:new{
                    text = _("Installation is currently only supported for plugins."),
                    timeout = 4,
                })
            end
            if self.pending_install_context and self.pending_install_context.batch_callback then
                local cb = self.pending_install_context.batch_callback
                self.pending_install_context.batch_callback = nil
                cb(false, "Installation is currently only supported for plugins")
            end
            return
        end

        local owner = repo.owner or (repo.data and repo.data.owner and repo.data.owner.login)
        if not owner or not repo.name then
            if not is_repo_batch then
                UIManager:show(InfoMessage:new{
                    text = _("Missing repository metadata for installation."),
                    timeout = 4,
                })
            end
            if self.pending_install_context and self.pending_install_context.batch_callback then
                local cb = self.pending_install_context.batch_callback
                self.pending_install_context.batch_callback = nil
                cb(false, "Missing repository metadata for installation")
            end
            return
        end

        StorefrontLogger.action(string.format("INSTALL direct repo starting: %s/%s", owner, repo.name))

        local url
        local branch = repo.default_branch or (repo.data and repo.data.default_branch) or "main"
        local release = repo.latest_release or (repo.data and repo.data.latest_release)

        if release and type(release) == "table" then
            if release.download_url and release.download_url ~= "" then
                url = release.download_url
            elseif release.assets and type(release.assets) == "table" and #release.assets > 0 then
                for _, asset in ipairs(release.assets) do
                    if asset.name and asset.name:match("%.zip$") and asset.browser_download_url then
                        url = asset.browser_download_url
                        break
                    end
                end
                if not url and release.assets[1] then
                    url = release.assets[1].browser_download_url
                end
            elseif release.zipball_url and release.zipball_url ~= "" then
                url = release.zipball_url
            elseif release.tag_name and release.tag_name ~= "" then
                url = string.format("https://github.com/%s/%s/archive/refs/tags/%s.zip", owner, repo.name, release.tag_name)
            end
        end

        local is_default_branch_fallback = false
        if not url or url == "" then
            is_default_branch_fallback = true
            if GitHub.isDirectApiEnabled() then
                url = string.format("https://api.github.com/repos/%s/%s/zipball", owner, repo.name)
            else
                url = string.format("https://github.com/%s/%s/archive/refs/heads/%s.zip", owner, repo.name, branch)
            end
        end

        local cache_dir = ensureCacheDir()
        local downloads_dir = cache_dir .. "/downloads"
        if lfs.attributes(downloads_dir, "mode") ~= "directory" then
            lfs.mkdir(downloads_dir)
        end
        local zip_path = string.format("%s/%s-%d.zip", downloads_dir, repo.name, os.time())
        local plugin_display_name = repo and (repo.name or repo.full_name) or "plugin"

        local function doInstall(ok, err)
            if not ok then
                util.removeFile(zip_path)
                util.removeFile(zip_path .. ".tmp")
                if not is_repo_batch then
                    UIManager:show(InfoMessage:new{
                        text = _("Download failed: ") .. tostring(err),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, tostring(err))
                end
                return
            end

            local reader = Archiver.Reader:new()
            if not reader:open(zip_path) then
                util.removeFile(zip_path)
                if not is_repo_batch then
                    UIManager:show(InfoMessage:new{
                        text = _("Failed to open downloaded archive."),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, "Failed to open downloaded archive")
                end
                return
            end

            local info, detect_err = detectPluginFromArchive(reader, repo)
            if not info then
                reader:close()
                util.removeFile(zip_path)
                if not is_repo_batch then
                    UIManager:show(InfoMessage:new{
                        text = detect_err or _("Could not detect plugin inside archive."),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, detect_err or "Could not detect plugin inside archive")
                end
                return
            end

            if self.pending_install_context and self.pending_install_context.mode == "update" then
                local ctx_plugin = self.pending_install_context.plugin
                if ctx_plugin and ctx_plugin.dirname and ctx_plugin.dirname ~= "" then
                    info.plugin_dirname = ctx_plugin.dirname
                end
            end

            local function proceedWithInstall(dest_root)
                local install_display_name = info and info.plugin_name or (repo and repo.name) or "plugin"
                local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
                local install_progress
                if batch_toast then
                    if batch_toast.setText then
                        batch_toast:setText(string.format(_("Installing %s…"), install_display_name))
                    end
                elseif not is_repo_batch then
                    local Toast = require("storefront_toast")
                    install_progress = Toast.show(string.format(_("Installing %s…"), install_display_name), 0)
                    if UIManager.forceRePaint then UIManager:forceRePaint() end
                end

                local ok_extract, dest_or_err = extractPluginToUserDir(reader, info, dest_root)
                reader:close()
                util.removeFile(zip_path)

                if install_progress and install_progress.close then install_progress:close() end

                if not ok_extract then
                    if not is_repo_batch then
                        UIManager:show(InfoMessage:new{
                            text = _("Installation failed: ") .. tostring(dest_or_err),
                            timeout = 6,
                        })
                    end
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, tostring(dest_or_err))
                    end
                    return
                end

                info.plugin_name = info.plugin_name or ((info.plugin_dirname or "plugin"):gsub("%.koplugin$", ""))
                local msg
                if self.pending_install_context and self.pending_install_context.mode == "update" then
                    if info.plugin_version and info.plugin_version ~= "" then
                        msg = string.format(_("Updated plugin \"%s\" to version %s."), info.plugin_name, info.plugin_version)
                    else
                        msg = string.format(_("Updated plugin \"%s\"."), info.plugin_name)
                    end
                else
                    if info.plugin_version and info.plugin_version ~= "" then
                        msg = string.format(_("msg_installed_plugin_version"), info.plugin_name, info.plugin_version)
                    else
                        msg = string.format(_("msg_installed_plugin"), info.plugin_name)
                    end
                end

                local is_batch = (_G.G_storefront_batch_updating == true) or (self.pending_install_context and self.pending_install_context.is_batch == true)
                msg = appendExtraPluginsWarning(msg, info)
                msg = appendExtraPluginsWarning(msg, info)
                StorefrontLogger.action(msg)
                if not is_batch and not _G.G_storefront_batch_updating then
                    self:showRestartConfirmation(msg)
                end

                if is_default_branch_fallback then
                    info.source = "branch"
                    info.branch = branch
                    if head_sha then
                        info.sha = head_sha
                    end
                end

                info.zip_sha256 = download_result and download_result.sha256
                info.hash_verified = (download_result and download_result.verified) or false
                self:handlePostInstall(info, repo)
                if self.updates_menu then
                    self:updateUpdatesDialog()
                end
            end

            if self.pending_install_context and self.pending_install_context.mode == "update" then
                local ctx_plugin = self.pending_install_context.plugin
                local update_root = ctx_plugin and ctx_plugin.root
                if (not update_root or update_root == "") and ctx_plugin and ctx_plugin.dirname and type(self.listInstalledPlugins) == "function" then
                    for _, p in ipairs(self:listInstalledPlugins() or {}) do
                        if p.dirname == ctx_plugin.dirname and p.root then
                            update_root = p.root
                            break
                        end
                    end
                end
                if (not update_root or update_root == "") and info and info.plugin_dirname == "storefront.koplugin" and self.path then
                    update_root = self.path:match("^(.*)[/\\]storefront%.koplugin/?$")
                end
                proceedWithInstall(update_root or PluginPaths.getDefaultPluginsRoot())
            else
                self:resolveNewInstallDestination(proceedWithInstall, function()
                    reader:close()
                    util.removeFile(zip_path)
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, "Cancelled destination selection")
                    end
                end)
            end
        end

        local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
        local dl_msg = string.format(_("Downloading %s…\nTap screen to cancel."), plugin_display_name)

        local trap_widget
        if batch_toast then
            if batch_toast.setText then
                batch_toast:setText(dl_msg)
            end
            trap_widget = batch_toast
        else
            local Toast = require("storefront_toast")
            trap_widget = Toast.show(dl_msg, 0, { show_cancel = true })
        end

        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local stop_progress = startDownloadProgress(trap_widget, dl_msg, zip_path, nil)
            local completed, res = Trapper:dismissableRunInSubprocess(function()
                -- If the URL is one of the release's assets, its hash and size are known.
                local release_asset
                if type(release) == "table" and type(release.assets) == "table" then
                    for _, a in ipairs(release.assets) do
                        if a.browser_download_url == url then
                            release_asset = a
                            break
                        end
                    end
                end
                local dl_ok, dl_err, dl_sha, dl_verified = downloadToFile(url, zip_path, {
                    expected = require("storefront_verify").fromAsset(release_asset),
                    max_bytes = release_asset and release_asset.size,
                })
                local head_sha
                if dl_ok and is_default_branch_fallback then
                    head_sha = extractGitHubZipCommitSha(zip_path) or GitHub.fetchBranchSHA(owner, repo.name, branch)
                end
                return { ok = dl_ok, err = dl_err, head_sha = head_sha, sha256 = dl_sha, verified = dl_verified }
            end, trap_widget)
            stop_progress()

            if trap_widget and trap_widget ~= batch_toast and trap_widget.close then
                trap_widget:close()
            end

            if not completed then
                util.removeFile(zip_path)
                util.removeFile(zip_path .. ".tmp")
                local Toast = require("storefront_toast")
                Toast.show(_("Download cancelled."), 3)
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, "Cancelled by user")
                end
                return
            end
            download_result = res
            doInstall(res and res.ok, res and res.err, res and res.head_sha)
        end)
    end

    function Storefront:installPluginFromReleaseAsset(repo, release, asset)
        local download_result
        local is_batch = (_G.G_storefront_batch_updating == true) or (self.pending_install_context and self.pending_install_context.is_batch == true)

        if not repo or not asset or not asset.browser_download_url then
            if not is_batch then
                UIManager:show(InfoMessage:new{ text = _("Missing asset download URL."), timeout = 4 })
            end
            if self.pending_install_context and self.pending_install_context.batch_callback then
                local cb = self.pending_install_context.batch_callback
                self.pending_install_context.batch_callback = nil
                cb(false, "Missing asset download URL")
            end
            return
        end

        local asset_name = asset.name or _("release asset")
        StorefrontLogger.action(string.format("INSTALL release asset starting: %s (%s)", tostring(asset_name), tostring(repo.name)))

        local cache_dir = ensureCacheDir()
        local downloads_dir = cache_dir .. "/downloads"
        if lfs.attributes(downloads_dir, "mode") ~= "directory" then
            lfs.mkdir(downloads_dir)
        end
        local zip_path = string.format("%s/%s-%d.zip", downloads_dir, repo.name or "plugin", os.time())

        local display_name = repo and (repo.name or repo.full_name) or asset_name
        local size_str = (asset.size and asset.size > 0)
            and string.format(" (%d KB)", math.floor(asset.size / 1024))
            or ""

        local function doInstall(ok, err)
            if not ok then
                util.removeFile(zip_path)
                if not is_batch then
                    UIManager:show(InfoMessage:new{
                        text = _("Download failed: ") .. tostring(err),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, tostring(err))
                end
                return
            end

            local reader = Archiver.Reader:new()
            if not reader:open(zip_path) then
                util.removeFile(zip_path)
                if not is_batch then
                    UIManager:show(InfoMessage:new{
                        text = _("Failed to open downloaded archive."),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, "Failed to open downloaded archive")
                end
                return
            end

            local info, detect_err = detectPluginFromArchive(reader, repo)
            if not info then
                reader:close()
                util.removeFile(zip_path)
                if not is_batch then
                    UIManager:show(InfoMessage:new{
                        text = detect_err or _("Could not detect plugin inside archive."),
                        timeout = 6,
                    })
                end
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, detect_err or "Could not detect plugin inside archive")
                end
                return
            end

            info.asset_filename = asset.name
            info.plugin_release_tag = (release and (release.tag_name or release.name)) or info.plugin_release_tag

            if self.pending_install_context and self.pending_install_context.mode == "update" then
                local ctx_plugin = self.pending_install_context.plugin
                if ctx_plugin and ctx_plugin.dirname and ctx_plugin.dirname ~= "" then
                    info.plugin_dirname = ctx_plugin.dirname
                end
            end

            local function proceedWithInstall(dest_root)
                local pname = info and info.plugin_name or (repo and repo.name) or "plugin"
                local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
                local install_progress
                if batch_toast then
                    if batch_toast.setText then
                        batch_toast:setText(string.format(_("Installing %s…"), pname))
                    end
                elseif not is_batch then
                    local Toast = require("storefront_toast")
                    install_progress = Toast.show(string.format(_("Installing %s…"), pname), 0)
                    if UIManager.forceRePaint then UIManager:forceRePaint() end
                end

                local ok_extract, dest_or_err = extractPluginToUserDir(reader, info, dest_root)
                reader:close()
                util.removeFile(zip_path)

                if install_progress and install_progress.close then install_progress:close() end

                if not ok_extract then
                    if not is_batch then
                        UIManager:show(InfoMessage:new{
                            text = _("Installation failed: ") .. tostring(dest_or_err),
                            timeout = 6,
                        })
                    end
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, tostring(dest_or_err))
                    end
                    return
                end

                info.plugin_name = info.plugin_name or ((info.plugin_dirname or "plugin"):gsub("%.koplugin$", ""))
                local msg
                if self.pending_install_context and self.pending_install_context.mode == "update" then
                    if info.plugin_version and info.plugin_version ~= "" then
                        msg = string.format(_("Updated plugin \"%s\" to version %s."), info.plugin_name, info.plugin_version)
                    else
                        msg = string.format(_("Updated plugin \"%s\"."), info.plugin_name)
                    end
                else
                    if info.plugin_version and info.plugin_version ~= "" then
                        msg = string.format(_("msg_installed_plugin_version"), info.plugin_name, info.plugin_version)
                    else
                        msg = string.format(_("msg_installed_plugin"), info.plugin_name)
                    end
                end

                msg = appendExtraPluginsWarning(msg, info)
                StorefrontLogger.action(msg)
                if not is_batch and not _G.G_storefront_batch_updating then
                    self:showRestartConfirmation(msg)
                end

                info.zip_sha256 = download_result and download_result.sha256
                info.hash_verified = (download_result and download_result.verified) or false
                self:handlePostInstall(info, repo)
                if self.updates_menu then
                    self:updateUpdatesDialog()
                end
            end

            if self.pending_install_context and self.pending_install_context.mode == "update" then
                local ctx_plugin = self.pending_install_context.plugin
                local update_root = ctx_plugin and ctx_plugin.root
                if (not update_root or update_root == "") and ctx_plugin and ctx_plugin.dirname and type(self.listInstalledPlugins) == "function" then
                    for _, p in ipairs(self:listInstalledPlugins() or {}) do
                        if p.dirname == ctx_plugin.dirname and p.root then
                            update_root = p.root
                            break
                        end
                    end
                end
                if (not update_root or update_root == "") and info and info.plugin_dirname == "storefront.koplugin" and self.path then
                    update_root = self.path:match("^(.*)[/\\]storefront%.koplugin/?$")
                end
                proceedWithInstall(update_root or PluginPaths.getDefaultPluginsRoot())
            else
                self:resolveNewInstallDestination(proceedWithInstall, function()
                    reader:close()
                    util.removeFile(zip_path)
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, "Cancelled destination selection")
                    end
                end)
            end
        end

        local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
        local dl_msg = string.format(_("Downloading %s%s…\nTap screen to cancel."), display_name, size_str)

        local trap_widget
        if batch_toast then
            if batch_toast.setText then
                batch_toast:setText(dl_msg)
            end
            trap_widget = batch_toast
        else
            local Toast = require("storefront_toast")
            trap_widget = Toast.show(dl_msg, 0)
        end

        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local stop_progress = startDownloadProgress(trap_widget, dl_msg, zip_path, asset.size)
            local completed, res = Trapper:dismissableRunInSubprocess(function()
                local dl_ok, dl_err, dl_sha, dl_verified = downloadToFile(asset.browser_download_url, zip_path, {
                    expected = require("storefront_verify").fromAsset(asset),
                    max_bytes = asset.size,
                })
                return { ok = dl_ok, err = dl_err, sha256 = dl_sha, verified = dl_verified }
            end, trap_widget)
            stop_progress()

            if trap_widget and trap_widget ~= batch_toast and trap_widget.close then
                trap_widget:close()
            end

            if not completed then
                util.removeFile(zip_path)
                util.removeFile(zip_path .. ".tmp")
                local Toast = require("storefront_toast")
                Toast.show(_("Download cancelled."), 3)
                if self.pending_install_context and self.pending_install_context.batch_callback then
                    local cb = self.pending_install_context.batch_callback
                    self.pending_install_context.batch_callback = nil
                    cb(false, "Cancelled by user")
                end
                return
            end
            download_result = res
            doInstall(res and res.ok, res and res.err)
        end)
    end

    function Storefront:installPluginFromBranch(repo, branch_name)
        local download_result
        if not repo then return end
        branch_name = branch_name or repo.default_branch or (repo.data and repo.data.default_branch) or "main"

        local owner = repo.owner or (repo.data and repo.data.owner and (type(repo.data.owner) == "string" and repo.data.owner or repo.data.owner.login))
        local repo_name = repo.name or (repo.data and repo.data.name)
        if not owner or not repo_name then
            UIManager:show(InfoMessage:new{ text = _("Missing repository metadata for installation."), timeout = 4 })
            return
        end

        local is_batch = (_G.G_storefront_batch_updating == true) or (self.pending_install_context and self.pending_install_context.is_batch == true)
        StorefrontLogger.action(string.format("INSTALL from branch starting: %s/%s@%s", owner, repo_name, branch_name))

        NetworkMgr:runWhenOnline(function()
            local url
            if GitHub.isDirectApiEnabled() then
                url = string.format("https://api.github.com/repos/%s/%s/zipball/%s", owner, repo_name, branch_name)
            else
                url = string.format("https://github.com/%s/%s/archive/refs/heads/%s.zip", owner, repo_name, branch_name)
            end

            local cache_dir = ensureCacheDir()
            local downloads_dir = cache_dir .. "/downloads"
            if lfs.attributes(downloads_dir, "mode") ~= "directory" then
                lfs.mkdir(downloads_dir)
            end
            local zip_path = string.format("%s/%s-%s-%d.zip", downloads_dir, repo_name, branch_name, os.time())
            local plugin_display_name = repo.name or repo.full_name or "plugin"

            local function doInstall(ok, err, head_sha)
                if not ok then
                    util.removeFile(zip_path)
                    if not is_batch then
                        UIManager:show(InfoMessage:new{
                            text = _("Download failed: ") .. tostring(err),
                            timeout = 6,
                        })
                    end
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, tostring(err))
                    end
                    return
                end

                local reader = Archiver.Reader:new()
                if not reader:open(zip_path) then
                    util.removeFile(zip_path)
                    if not is_batch then
                        UIManager:show(InfoMessage:new{
                            text = _("Failed to open downloaded archive."),
                            timeout = 6,
                        })
                    end
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, "Failed to open downloaded archive")
                    end
                    return
                end

                local info, detect_err = detectPluginFromArchive(reader, repo)
                if not info then
                    reader:close()
                    util.removeFile(zip_path)
                    if not is_batch then
                        UIManager:show(InfoMessage:new{
                            text = detect_err or _("Could not detect plugin inside archive."),
                            timeout = 6,
                        })
                    end
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, detect_err or "Could not detect plugin inside archive")
                    end
                    return
                end

                if not head_sha or head_sha == "" then
                    StorefrontLogger.warn(string.format("Could not resolve commit SHA for %s/%s@%s", owner, repo_name, branch_name))
                end

                info.source = "branch"
                info.branch = branch_name
                info.sha = head_sha
                info.plugin_release_tag = branch_name

                if self.pending_install_context and self.pending_install_context.mode == "update" then
                    local ctx_plugin = self.pending_install_context.plugin
                    if ctx_plugin and ctx_plugin.dirname and ctx_plugin.dirname ~= "" then
                        info.plugin_dirname = ctx_plugin.dirname
                    end
                else
                    local records = (InstallStore.list and InstallStore.list()) or {}
                    for _, rec in pairs(records) do
                        if rec.owner and rec.repo and owner and repo_name
                           and rec.owner:lower() == owner:lower()
                           and rec.repo:lower() == repo_name:lower() then
                            if rec.dirname and rec.dirname ~= "" then
                                info.plugin_dirname = rec.dirname
                                break
                            end
                        end
                    end
                end

                local function proceedWithInstall(dest_root)
                    local install_display_name = info and info.plugin_name or (repo and repo.name) or "plugin"
                    local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
                    local install_progress
                    if batch_toast then
                        if batch_toast.setText then
                            batch_toast:setText(string.format(_("Installing %s…"), install_display_name))
                        end
                    elseif not is_batch then
                        local Toast = require("storefront_toast")
                        install_progress = Toast.show(string.format(_("Installing %s…"), install_display_name), 0)
                        if UIManager.forceRePaint then UIManager:forceRePaint() end
                    end

                    local ok_extract, dest_or_err = extractPluginToUserDir(reader, info, dest_root)
                    reader:close()
                    util.removeFile(zip_path)

                    if install_progress and install_progress.close then install_progress:close() end

                    if not ok_extract then
                        if not is_batch then
                            UIManager:show(InfoMessage:new{
                                text = _("Installation failed: ") .. tostring(dest_or_err),
                                timeout = 6,
                            })
                        end
                        if self.pending_install_context and self.pending_install_context.batch_callback then
                            local cb = self.pending_install_context.batch_callback
                            self.pending_install_context.batch_callback = nil
                            cb(false, tostring(dest_or_err))
                        end
                        return
                    end

                    info.plugin_name = info.plugin_name or ((info.plugin_dirname or "plugin"):gsub("%.koplugin$", ""))
                    local short_sha = head_sha and head_sha:sub(1, 7) or ""
                    local version_display = (short_sha ~= "") and (branch_name .. "@" .. short_sha) or branch_name
                    local msg
                    if self.pending_install_context and self.pending_install_context.mode == "update" then
                        msg = string.format(_("Updated plugin \"%s\" to %s."), info.plugin_name, version_display)
                    else
                        msg = string.format(_("Installed plugin \"%s\" (%s)."), info.plugin_name, version_display)
                    end

                    StorefrontLogger.action(msg)
                    if not is_batch and not _G.G_storefront_batch_updating then
                        self:showRestartConfirmation(msg)
                    end

                    info.zip_sha256 = download_result and download_result.sha256
                    info.hash_verified = (download_result and download_result.verified) or false
                    self:handlePostInstall(info, repo)
                    if self.updates_menu then
                        self:updateUpdatesDialog()
                    end
                end

                if self.pending_install_context and self.pending_install_context.mode == "update" and self.pending_install_context.plugin and self.pending_install_context.plugin.root then
                    proceedWithInstall(self.pending_install_context.plugin.root)
                else
                    self:resolveNewInstallDestination(proceedWithInstall, function()
                        reader:close()
                        util.removeFile(zip_path)
                        if self.pending_install_context and self.pending_install_context.batch_callback then
                            local cb = self.pending_install_context.batch_callback
                            self.pending_install_context.batch_callback = nil
                            cb(false, "Cancelled destination selection")
                        end
                    end)
                end
            end

            local batch_toast = self.pending_install_context and self.pending_install_context.batch_toast
            local dl_msg = string.format(_("Downloading %s (%s)…\nTap screen to cancel."), plugin_display_name, branch_name)

            local trap_widget
            if batch_toast then
                if batch_toast.setText then
                    batch_toast:setText(dl_msg)
                end
                trap_widget = batch_toast
            else
                local Toast = require("storefront_toast")
                trap_widget = Toast.show(dl_msg, 0)
            end

            local Trapper = require("ui/trapper")
            Trapper:wrap(function()
                local stop_progress = startDownloadProgress(trap_widget, dl_msg, zip_path, nil)
                local completed, res = Trapper:dismissableRunInSubprocess(function()
                    -- Branch archives have no published hash.
                    local dl_ok, dl_err, dl_sha = downloadToFile(url, zip_path)
                    local head_sha
                    if dl_ok then
                        head_sha = extractGitHubZipCommitSha(zip_path) or GitHub.fetchBranchSHA(owner, repo_name, branch_name)
                    end
                    return { ok = dl_ok, err = dl_err, head_sha = head_sha, sha256 = dl_sha }
                end, trap_widget)
                stop_progress()

                if trap_widget and trap_widget ~= batch_toast and trap_widget.close then
                    trap_widget:close()
                end

                if not completed then
                    util.removeFile(zip_path)
                    util.removeFile(zip_path .. ".tmp")
                    local Toast = require("storefront_toast")
                    Toast.show(_("Download cancelled."), 3)
                    if self.pending_install_context and self.pending_install_context.batch_callback then
                        local cb = self.pending_install_context.batch_callback
                        self.pending_install_context.batch_callback = nil
                        cb(false, "Cancelled by user")
                    end
                    return
                end
                download_result = res
                doInstall(res and res.ok, res and res.err, res and res.head_sha)
            end)
        end)
    end
end

M.extractGitHubZipCommitSha = extractGitHubZipCommitSha
M.downloadToFile = downloadToFile
M.detectPluginFromArchive = detectPluginFromArchive
M.extractPluginToUserDir = extractPluginToUserDir
M.isNativeLibraryPath = isNativeLibraryPath
M.stageNativeLibrary = stageNativeLibrary
M.getStagedNativeLibs = getStagedNativeLibs
M.clearStagedNativeLibs = clearStagedNativeLibs
M.applyStagedNativeLibs = applyStagedNativeLibs
M.markNativeLibraryUnlinked = markNativeLibraryUnlinked
M.hasPendingNativeLibExitHazard = hasPendingNativeLibExitHazard
M.installSafeExitHook = installSafeExitHook
M.recoverStagedNativeLibsOnStartup = recoverStagedNativeLibsOnStartup

return M
