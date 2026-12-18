--- storefront_conductor.lua
--- Cooperative and transparent Memory Conductor for KOReader plugins.
--- Prevents Kindle OOM / memory watchdog crashes by:
---   1. Transparently intercepting UIManager:scheduleIn / unschedule and
---      ffiutil.runInSubProcess / isSubProcessDone / terminateSubProcess.
---   2. Serializing background plugin work into a priority-ordered single lane.
---   3. Stabilizing LuaJIT heap before fork() to minimize Copy-On-Write RAM spikes.
---   4. Broadcasting Event("MemoryReclaim", level) and fanning out onMemoryReclaim
---      across active containers when available RAM drops below safe thresholds.
---   5. Learning which plugin timers are heavy (start a child process, or are slow or
---      memory-hungry) and holding only those while another child process runs, memory
---      is low, or the user is interacting. Cheap timers always run on time.
---   6. Keeping a small session-state file so the next start can report what was
---      running if KOReader was killed.

local logger = require("logger")
local CORE_KOREADER_PLUGINS = require("storefront_core_plugins")
local Profiles = require("storefront_timer_profiles")
local CrashReport = require("storefront_crash_report")

local ok_log, StorefrontLogger = pcall(require, "storefront_logger")
if not ok_log then StorefrontLogger = nil end

local Conductor = {}

--- API version, for feature detection by plugins that integrate optionally.
--- 3: cancel and on_cancel_bg receive a reason; job cost is measured from the job's own
---    memory; skipped jobs' learned cost decays; interactive jobs wait less for room.
--- 2: heavy-timer learning, setManageOtherPlugins, reclaim tells each plugin once,
---    reclaimMemory returns plugins_notified and heap_freed_kb.
Conductor.API_VERSION = 3

-- Ensure a single shared instance regardless of require path (e.g. "storefront_conductor")
if not package.loaded["storefront_conductor"] then
    package.loaded["storefront_conductor"] = Conductor
end

local PRIORITY_WEIGHT = {
    foreground     = 3,
    interactive_bg = 2,
    idle_bg        = 1,
}

local DEFAULT_LOW_MEM_SOFT_KB     = 45 * 1024
local DEFAULT_LOW_MEM_CRITICAL_KB = 28 * 1024
local DEFAULT_STD_SOFT_KB         = 30 * 1024
local DEFAULT_STD_CRITICAL_KB     = 18 * 1024
local DEFAULT_COOLDOWN_S          = 1.5
local DEFAULT_SLOT_LEASE_S        = 45
local SUBPROCESS_PROBE_AFTER_S    = 5
local HARD_SUBPROCESS_CEILING_S   = 600
local MICRO_TIMER_THRESHOLD_S     = 0.25
local STABILIZE_COOLDOWN_S        = 2.0
local RECLAIM_SOFT_COOLDOWN_S     = 5.0
local RECLAIM_CRITICAL_COOLDOWN_S = 10.0
local PRUNE_INTERVAL_S            = 0.25
local MAX_TRANSPARENT_DEFERRALS   = 3
local DEFERRAL_BACKOFF_S          = 0.5
local MEMORY_CHECK_TTL_S          = 1.0
local MAX_HEAVY_HOLD_S            = 30
local USER_ACTIVE_WINDOW_S        = 2.0
local COST_SAMPLE_INTERVAL_S      = 1.0
local MAX_COST_DEFERRALS          = 4      -- waits of 2, 4, 8 and 16 s for room to run
local MAX_COST_DEFERRALS_INTERACTIVE = 2  -- interactive jobs wait only 2 and 4 s
local SKIPPED_COST_DECAY          = 0.7   -- learned cost multiplier each time a job is skipped for room
local WATCH_INTERVAL_S            = 1.0
local INPUT_MEM_CHECK_INTERVAL_S  = 5.0
local CHILD_OOM_SCORE_ADJ         = 800    -- the kernel kills a background child before KOReader
local PROFILES_FILE               = "storefront_timer_profiles.json"
local SESSION_STATE_FILE          = "storefront_session_state.json"

local KNOWN_PREFIXES = {
    "storefront",
    "xray",
    "nimbus",
    "sink",
    "backup",
    "beeline",
}

local _enabled = true
local _timer_interception = true
local _is_suspended = false
local _is_conductor_internal = false
local _meminfo_path_override = nil
local _clock_fn = nil
local _cooldown_s = DEFAULT_COOLDOWN_S
local _slot_lease_s = DEFAULT_SLOT_LEASE_S
local _last_bg_finish_ts = 0
local _last_stabilize_ts = -999
local _last_soft_reclaim_ts = -999
local _last_critical_reclaim_ts = -999
local _last_prune_ts = -999
local _thresholds_cache = {}
local _tight_checked_at = nil
local _tight_cached = false
local _last_input_ts = -999
local _fork_counter = 0
local _slot_run_depth = 0
local _mem_level = "ok"
local _last_avail_kb = nil
local _session_started = false
local _previous_session = nil
local _timer_keys = setmetatable({}, { __mode = "k" })
local _watcher_running = false
local _last_input_mem_check = -999
local _proc_root = "/proc"

local _seq = 0
local _queue = {}
local _active_task = nil
local _active_fg_count = 0
local _pump_scheduled = false
local _registered_plugins = {}
local _active_subprocesses = {}
local _action_map = setmetatable({}, { __mode = "k" })

local _orig_scheduleIn = nil
local _orig_isSubProcessDone = nil

local function newStats()
    return {
        slots_requested = 0,
        slots_completed = 0,
        slots_deduplicated = 0,
        slots_rejected_low_mem = 0,
        slots_deferred_low_mem = 0,
        timers_passed_through = 0,
        timers_measured = 0,
        timers_held_heavy = 0,
        timers_hold_expired = 0,
        slots_deferred_cost = 0,
        slots_preempted_low_mem = 0,
        children_deprioritized = 0,
        input_memory_checks = 0,
        gc_skipped_for_child = 0,
        slots_rejected_suspended = 0,
        slots_preempted = 0,
        lease_expirations = 0,
        reclaims_soft = 0,
        reclaims_critical = 0,
        subprocesses_tracked = 0,
    }
end

local _stats = newStats()

-- Sends the current state to the crash report; defined once the queue state exists.
local reportState

--- Returns monotonic seconds (immune to wall-clock NTP jumps on Wi-Fi reconnect).
---@return number
local function nowSeconds()
    if _clock_fn then
        return _clock_fn()
    end
    local ok_t, ktime = pcall(require, "ui/time")
    if ok_t and ktime and ktime.now and ktime.to_ms then
        local ok_now, ms = pcall(function() return ktime.to_ms(ktime.now()) end)
        if ok_now and type(ms) == "number" then
            return ms / 1000
        end
    end
    local ok_s, socket = pcall(require, "socket")
    if ok_s and socket and type(socket.gettime) == "function" then
        local ok_gt, gt = pcall(socket.gettime)
        if ok_gt and type(gt) == "number" then
            return gt
        end
    end
    return os.time()
end

local function logInfo(msg)
    logger.info("StorefrontConductor: " .. tostring(msg))
    if StorefrontLogger and StorefrontLogger.info then
        StorefrontLogger.info("StorefrontConductor: " .. tostring(msg))
    end
end

local function logWarn(msg)
    logger.warn("StorefrontConductor: " .. tostring(msg))
    if StorefrontLogger and StorefrontLogger.warn then
        StorefrontLogger.warn("StorefrontConductor: " .. tostring(msg))
    end
end

local function logDbg(msg)
    if logger.dbg then
        logger.dbg("StorefrontConductor: " .. tostring(msg))
    end
end

local function getUIManager()
    local ok, ui = pcall(require, "ui/uimanager")
    if ok and type(ui) == "table" then
        return ui
    end
    return nil
end

local function getUtils()
    local ok, utils = pcall(require, "storefront_utils")
    if ok and type(utils) == "table" then
        return utils
    end
    return nil
end

--- Schedules an internal Conductor timer without triggering the scheduleIn wrapper.
---@param delay number
---@param fn function
local function scheduleInternal(delay, fn)
    local UIManager = getUIManager()
    if not UIManager then return end
    local sched = _orig_scheduleIn or UIManager.scheduleIn
    if type(sched) ~= "function" then return end
    _is_conductor_internal = true
    local ok, err = pcall(sched, UIManager, delay, fn)
    _is_conductor_internal = false
    if not ok then
        logWarn("internal scheduleIn error: " .. tostring(err))
    end
end

--- Enables or disables the Conductor at runtime.
---@param enabled boolean
function Conductor.setEnabled(enabled)
    _enabled = (enabled ~= false)
end

--- Returns whether the Conductor is currently enabled.
---@return boolean
function Conductor.isEnabled()
    return _enabled
end

--- Turns management of other plugins on or off: intercepting and holding their heavy
--- timers, and the full garbage collection before their child processes. The
--- requestSlot queue, child-process tracking, cache reclaim and the session report
--- keep working either way. Storefront's "Memory Conductor" setting drives this.
---@param enabled boolean
function Conductor.setManageOtherPlugins(enabled)
    _timer_interception = (enabled ~= false)
end

---@return boolean
function Conductor.isManagingOtherPlugins()
    return _timer_interception
end

local MANAGE_SETTING_KEY = "conductor_manage_other_plugins"
local OFFER_COUNT_KEY = "conductor_offer_count"
local MAX_OFFERS = 2

--- The user's "Memory Conductor" setting. Off unless turned on (experimental).
---@return boolean
function Conductor.getManageSetting()
    local ok, Settings = pcall(require, "storefront_settings")
    return ok and Settings and Settings:readSetting(MANAGE_SETTING_KEY) == true or false
end

--- Saves the setting and applies it right away.
---@param enabled boolean
function Conductor.saveManageSetting(enabled)
    local Settings = require("storefront_settings")
    Settings:saveSetting(MANAGE_SETTING_KEY, enabled == true)
    Settings:flush()
    Conductor.setManageOtherPlugins(enabled == true)
end

--- Whether to offer the Memory Conductor after an unexpected close. At most twice,
--- and never to someone who has already turned it on or off. Counts as an offer.
---@return boolean
function Conductor.takeOffer()
    local ok, Settings = pcall(require, "storefront_settings")
    if not ok or not Settings then return false end
    if Settings:readSetting(MANAGE_SETTING_KEY) ~= nil then return false end
    local count = tonumber(Settings:readSetting(OFFER_COUNT_KEY)) or 0
    if count >= MAX_OFFERS then return false end
    Settings:saveSetting(OFFER_COUNT_KEY, count + 1)
    Settings:flush()
    return true
end

-- Names from 26.12.8-beta, kept for compatibility
Conductor.setTimerInterception = Conductor.setManageOtherPlugins
Conductor.isTimerInterceptionEnabled = Conductor.isManagingOtherPlugins

--- Overrides the /proc/meminfo path (primarily for unit tests).
---@param path string|nil
function Conductor.setMeminfoPath(path)
    _meminfo_path_override = path
    _thresholds_cache = {}
    _tight_checked_at = nil
end

--- Overrides the monotonic clock function (primarily for unit tests).
---@param fn function|nil Returns seconds as a number
function Conductor.setClock(fn)
    _clock_fn = fn
end

--- Sets the cooldown delay in seconds between background tasks (useful for testing).
---@param seconds number
function Conductor.setCooldown(seconds)
    _cooldown_s = tonumber(seconds) or DEFAULT_COOLDOWN_S
end

--- Sets the maximum lease duration in seconds for an active background slot.
---@param seconds number
function Conductor.setSlotLease(seconds)
    _slot_lease_s = tonumber(seconds) or DEFAULT_SLOT_LEASE_S
end

--- Returns a snapshot of lightweight session intervention counters.
---@return table
function Conductor.getStats()
    local copy = {}
    for k, v in pairs(_stats) do
        copy[k] = v
    end
    copy.timers_learned, copy.timers_heavy = Profiles.count()
    return copy
end

--- Returns memory thresholds (in KB) appropriate for the current device.
---@param meminfo_path string|nil
---@return table { soft_min_free_kb: number, critical_min_free_kb: number, is_low_memory_device: boolean }
function Conductor.getThresholds(meminfo_path)
    local path = meminfo_path or _meminfo_path_override
    local cache_key = path or ""
    -- Total RAM never changes, so classify the device once per meminfo path
    local is_low_dev = _thresholds_cache[cache_key]
    if is_low_dev == nil then
        is_low_dev = false
        local utils = getUtils()
        if utils and utils.isLowMemoryDevice then
            local ok, res = pcall(utils.isLowMemoryDevice, path)
            if ok then
                is_low_dev = (res == true)
                _thresholds_cache[cache_key] = is_low_dev
            end
        end
    end
    if is_low_dev then
        return {
            soft_min_free_kb = DEFAULT_LOW_MEM_SOFT_KB,
            critical_min_free_kb = DEFAULT_LOW_MEM_CRITICAL_KB,
            is_low_memory_device = true,
        }
    end
    return {
        soft_min_free_kb = DEFAULT_STD_SOFT_KB,
        critical_min_free_kb = DEFAULT_STD_CRITICAL_KB,
        is_low_memory_device = false,
    }
end

--- Reads only the available RAM figure. Cheaper than getMemoryStatus() for
--- internal decisions (no subprocess probing or stats snapshot).
---@return number|nil available_kb
local function readAvailableKb()
    local utils = getUtils()
    if not utils or not utils.getMemoryInfo then return nil end
    local ok, res = pcall(utils.getMemoryInfo, _meminfo_path_override)
    if not (ok and res) then return nil end
    local available_kb = res.available_kb
    _last_avail_kb = available_kb
    -- Track the memory level for the crash report; it only writes when the level changes
    local thresholds = Conductor.getThresholds()
    local level = "ok"
    if available_kb and available_kb < thresholds.critical_min_free_kb then
        level = "critical"
    elseif available_kb and available_kb < thresholds.soft_min_free_kb then
        level = "soft"
    end
    if level ~= _mem_level then
        _mem_level = level
        if reportState then reportState() end
    end
    return available_kb
end

--- Returns whether available RAM is below the soft threshold. Cached for a second,
--- because every intercepted timer asks when it fires.
---@return boolean
local function isMemoryTight()
    local now = nowSeconds()
    if _tight_checked_at and now >= _tight_checked_at and (now - _tight_checked_at) < MEMORY_CHECK_TTL_S then
        return _tight_cached
    end
    local available_kb = readAvailableKb()
    _tight_cached = available_kb ~= nil and available_kb < Conductor.getThresholds().soft_min_free_kb
    _tight_checked_at = now
    return _tight_cached
end

--- Whether any tracked child process may still be sharing pages with KOReader.
---@return boolean
local function childProcessAlive()
    return next(_active_subprocesses) ~= nil
end

--- Probes and prunes finished or hard-expired subprocesses without prematurely
--- dropping active multi-minute transfers.
--- The probe may reap a child before its owner polls it. That is safe: KOReader's
--- isSubProcessDone also returns true when waitpid fails with ECHILD.
local function pruneStaleSubprocesses()
    if next(_active_subprocesses) == nil then return end
    local now = nowSeconds()
    if now >= _last_prune_ts and (now - _last_prune_ts) < PRUNE_INTERVAL_S then return end
    _last_prune_ts = now
    local pruned = false
    for pid, info in pairs(_active_subprocesses) do
        if info and info.started_at then
            local age = now - info.started_at
            if age > HARD_SUBPROCESS_CEILING_S then
                logWarn(string.format("subprocess pid=%s (%s) exceeded %ds hard ceiling, releasing lock",
                    tostring(pid), tostring(info.plugin), HARD_SUBPROCESS_CEILING_S))
                _active_subprocesses[pid] = nil
                pruned = true
            elseif age >= SUBPROCESS_PROBE_AFTER_S and type(_orig_isSubProcessDone) == "function" then
                local ok_p, done = pcall(_orig_isSubProcessDone, pid, false)
                if ok_p and done == true then
                    _active_subprocesses[pid] = nil
                    pruned = true
                end
            end
        end
    end
    if pruned and reportState then reportState() end
end

--- Counts currently active tracked subprocesses.
---@return number
function Conductor.getActiveSubprocessCount()
    pruneStaleSubprocesses()
    local count = 0
    for _ in pairs(_active_subprocesses) do
        count = count + 1
    end
    return count
end

--- Returns whether the given plugin currently owns an active child subprocess.
---@param plugin_id string|nil
---@return boolean
function Conductor.hasActiveSubprocessForPlugin(plugin_id)
    if not plugin_id then return false end
    pruneStaleSubprocesses()
    for _, info in pairs(_active_subprocesses) do
        if info and info.plugin == plugin_id then
            return true
        end
    end
    return false
end

--- Returns live system memory, LuaJIT heap usage, and Conductor queue telemetry.
---@param meminfo_path string|nil
---@return table
function Conductor.getMemoryStatus(meminfo_path)
    local path = meminfo_path or _meminfo_path_override
    local utils = getUtils()
    local mem = nil
    if utils and utils.getMemoryInfo then
        local ok, res = pcall(utils.getMemoryInfo, path)
        if ok then mem = res end
    end
    local thresholds = Conductor.getThresholds(path)
    local active_subs = Conductor.getActiveSubprocessCount()
    local luajit_heap_kb = math.floor(collectgarbage("count") or 0)

    return {
        total_kb = mem and mem.total_kb or 0,
        available_kb = mem and mem.available_kb or nil,
        free_kb = mem and mem.free_kb or 0,
        buffers_kb = mem and mem.buffers_kb or 0,
        cached_kb = mem and mem.cached_kb or 0,
        shmem_kb = mem and mem.shmem_kb or 0,
        luajit_heap_kb = luajit_heap_kb,
        is_low_memory_device = thresholds.is_low_memory_device,
        thresholds = thresholds,
        active_subprocesses = active_subs,
        active_foreground = _active_fg_count,
        queue_depth = #_queue,
        is_busy = (_active_task ~= nil) or (active_subs > 0) or (_active_fg_count > 0),
        stats = Conductor.getStats(),
    }
end

--- Extracts a plugin identifier from a Lua source path, or nil for core KOReader files.
---@param source string|nil
---@return string|nil
function Conductor.extractPluginFromSource(source)
    if type(source) ~= "string" or source == "" then
        return nil
    end
    local clean = source:gsub("^@", "")
    -- Never attribute internal Conductor frames to Storefront
    if clean:find("storefront_conductor%.lua") then
        return nil
    end
    -- Standard KOReader plugin directory: .../plugins/<name>.koplugin/...
    local ko_name = clean:match("([^/\\]+)%.koplugin[/\\]")
    if ko_name and ko_name ~= "" then
        return ko_name:lower()
    end
    -- Fallback for flat plugin directories / unit test paths (e.g. xray_fetch.lua)
    local basename = clean:match("([^/\\]+)$") or clean
    for _, prefix in ipairs(KNOWN_PREFIXES) do
        if basename:lower():find("^" .. prefix .. "_") then
            return prefix
        end
    end
    return nil
end

--- Identifies which plugin made the current call.
--- By default only the direct caller counts (ignoring Conductor and C frames), so a
--- timer that core KOReader creates while a plugin is on the stack stays unattributed.
--- With `deep`, returns the first plugin found anywhere up the stack (for explicit calls).
---@param opts table|nil { deep?: boolean, max_depth?: number }
---@return string|nil
function Conductor.identifyCallerPlugin(opts)
    if type(opts) == "number" then
        -- Older signature: identifyCallerPlugin(max_depth) walked the whole stack
        opts = { deep = true, max_depth = opts }
    elseif type(opts) ~= "table" then
        opts = nil
    end
    local deep = opts and opts.deep
    local max_depth = (opts and opts.max_depth) or 10
    for level = 2, max_depth do
        local info = debug.getinfo(level, "S")
        if not info then break end
        local is_own = info.source and info.source:find("storefront_conductor%.lua")
        if info.what ~= "C" and not is_own then
            local plugin_id = Conductor.extractPluginFromSource(info.source)
            if plugin_id or not deep then
                return plugin_id
            end
        end
    end
    return nil
end

--- Checks whether the given plugin currently owns a visible foreground window.
---@param plugin_id string|nil
---@return boolean
function Conductor.isPluginInForeground(plugin_id)
    if not plugin_id then return false end
    local id_lower = tostring(plugin_id):lower()

    local reg = _registered_plugins[id_lower]
    if reg and type(reg.is_foreground) == "function" then
        local ok, fg = pcall(reg.is_foreground)
        if ok and fg == true then
            return true
        end
    end

    local UIManager = getUIManager()
    if UIManager and type(UIManager._window_stack) == "table" then
        -- Whole-token match, so "sink" does not claim a "kitchensink_dialog" window
        local token_pattern = "%f[%w]" .. id_lower:gsub("%p", "%%%0") .. "%f[%W]"
        for _, entry in ipairs(UIManager._window_stack) do
            local widget = type(entry) == "table" and (entry.widget or entry) or nil
            if type(widget) == "table" then
                local wname = tostring(widget.name or widget.id or widget._plugin_id or ""):lower()
                if wname == id_lower or wname:find(token_pattern) then
                    return true
                end
            end
        end
    end

    return false
end

--- Registers a plugin profile with the Conductor for targeted memory reclaim and cancellation.
---@param opts table { plugin: string, on_reclaim?: function(level), on_cancel_bg?: function(), is_foreground?: function():boolean }
---@return boolean
function Conductor.registerPlugin(opts)
    if type(opts) ~= "table" or type(opts.plugin) ~= "string" or opts.plugin == "" then
        return false
    end
    local id = opts.plugin:lower()
    _registered_plugins[id] = {
        plugin = id,
        on_reclaim = opts.on_reclaim,
        on_cancel_bg = opts.on_cancel_bg,
        is_foreground = opts.is_foreground,
    }
    return true
end

--- Unregisters a plugin profile (mainly for tests).
---@param plugin_id string
function Conductor.unregisterPlugin(plugin_id)
    if type(plugin_id) == "string" then
        _registered_plugins[plugin_id:lower()] = nil
    end
end

--- Runs built-in safe cache eviction for known plugins if they didn't register explicitly.
---@param level string "soft"|"critical"
---@param exclude_plugin string|nil
local function reclaimBuiltInProfiles(level, exclude_plugin)
    -- A registered profile already handled its own caches via on_reclaim
    if exclude_plugin ~= "storefront" and not _registered_plugins["storefront"]
        and not Conductor.isPluginInForeground("storefront") then
        local cache_mod = package.loaded["storefront_cache"]
        if type(cache_mod) == "table" and type(cache_mod.purgeMem) == "function" then
            pcall(cache_mod.purgeMem)
        end
        local ss_mod = package.loaded["storefront_screensavers_ui"]
        if type(ss_mod) == "table" and type(ss_mod.invalidateMemCache) == "function" then
            pcall(ss_mod.invalidateMemCache)
        end
    end
    if level == "critical" and exclude_plugin ~= "nimbus" and not _registered_plugins["nimbus"]
        and not Conductor.isPluginInForeground("nimbus") then
        local scanner_mod = package.loaded["nimbus_scanner"]
        if type(scanner_mod) == "table" and scanner_mod._mem_cache ~= nil then
            scanner_mod._mem_cache = nil
        end
    end
end

--- Returns the plugin a widget belongs to, from the plugin folder KOReader records on it.
---@param node table
---@return string|nil
local function pluginIdOfNode(node)
    local path = rawget(node, "path") or node.path
    if type(path) ~= "string" then return nil end
    return Conductor.extractPluginFromSource(path .. "/")
end

--- Directly invokes onMemoryReclaim(level) on all child widgets inside _window_stack containers
--- so a single plugin returning `true` cannot short-circuit WidgetContainer:propagateEvent.
--- Each plugin is told once: plugins in `notified` (already called through registerPlugin's
--- on_reclaim) and the excluded plugin are skipped.
---@param UIManager table|nil
---@param level string
---@param notified table set of plugin ids already told; updated in place
---@param exclude_plugin string|nil
local function fanOutWindowStackReclaim(UIManager, level, notified, exclude_plugin)
    if not UIManager or type(UIManager._window_stack) ~= "table" then
        return
    end
    local visited = {}
    local function visit(node, depth)
        if type(node) ~= "table" or visited[node] or depth > 3 then
            return
        end
        visited[node] = true
        if type(node.onMemoryReclaim) == "function" then
            local plugin_id = pluginIdOfNode(node)
            if not plugin_id or (plugin_id ~= exclude_plugin and not notified[plugin_id]) then
                if plugin_id then notified[plugin_id] = true end
                pcall(node.onMemoryReclaim, node, level)
            end
        end
        for i = 1, #node do
            local child = node[i]
            if type(child) == "table" then
                visit(child, depth + 1)
            end
        end
    end
    for _, entry in ipairs(UIManager._window_stack) do
        local widget = type(entry) == "table" and (entry.widget or entry) or nil
        if type(widget) == "table" then
            visit(widget, 1)
        end
    end
end

--- Evicts non-essential caches across plugins and runs LuaJIT garbage collection.
--- Broadcasts KOReader Event("MemoryReclaim", level) and fans out directly to all container children.
---@param level string|nil "soft"|"critical" (defaults to "soft")
---@param exclude_plugin string|nil Plugin ID to skip during reclaim
---@param force boolean|nil Bypass cooldown checks
---@return table { level: string, skipped?: boolean, before_avail_kb: number|nil, after_avail_kb: number|nil }
function Conductor.reclaimMemory(level, exclude_plugin, force)
    level = (level == "critical") and "critical" or "soft"
    local now = nowSeconds()

    if not force then
        local last_ts, cooldown = _last_soft_reclaim_ts, RECLAIM_SOFT_COOLDOWN_S
        if level == "critical" then
            last_ts, cooldown = _last_critical_reclaim_ts, RECLAIM_CRITICAL_COOLDOWN_S
        end
        if (now - last_ts) < cooldown then
            local available_kb = readAvailableKb()
            return {
                level = level,
                skipped = true,
                before_avail_kb = available_kb,
                after_avail_kb = available_kb,
            }
        end
    end

    if level == "critical" then
        _last_critical_reclaim_ts = now
        _stats.reclaims_critical = _stats.reclaims_critical + 1
    else
        _last_soft_reclaim_ts = now
        _stats.reclaims_soft = _stats.reclaims_soft + 1
    end

    local exclude_lower = exclude_plugin and tostring(exclude_plugin):lower() or nil
    local before_avail_kb = readAvailableKb()
    local heap_before_kb = collectgarbage("count")
    logInfo(string.format("reclaimMemory(%s) triggered (avail=%s KB, heap=%d KB)",
        level, tostring(before_avail_kb), math.floor(heap_before_kb)))

    -- Every plugin is told once per reclaim, however many ways it listens
    local notified = {}

    -- 1. Invoke explicitly registered plugin reclaim callbacks
    for id, profile in pairs(_registered_plugins) do
        if id ~= exclude_lower and type(profile.on_reclaim) == "function" then
            notified[id] = true
            local ok, err = pcall(profile.on_reclaim, level)
            if not ok then
                logWarn("on_reclaim error in " .. id .. ": " .. tostring(err))
            end
        end
    end

    -- 2. Run built-in safe profiles for known plugins
    reclaimBuiltInProfiles(level, exclude_lower)

    -- 3. Call onMemoryReclaim directly on each plugin and window (immune to
    --    propagateEvent short-circuiting). This reaches every widget a broadcast
    --    would, so no separate Event broadcast is sent: that told plugins twice.
    local UIManager = getUIManager()
    fanOutWindowStackReclaim(UIManager, level, notified, exclude_lower)

    -- 4. Reclaim unreferenced LuaJIT objects, unless a child process is alive: a collection
    --    writes to every heap page, so the kernel would copy each page the child still
    --    shares, using more memory exactly when it is tightest. The dropped caches are
    --    collected once the child has finished.
    if childProcessAlive() then
        _stats.gc_skipped_for_child = _stats.gc_skipped_for_child + 1
    elseif level == "critical" then
        collectgarbage("collect")
    else
        collectgarbage("step", 200)
    end

    local notified_count = 0
    for _ in pairs(notified) do notified_count = notified_count + 1 end
    return {
        level = level,
        plugins_notified = notified_count,
        heap_freed_kb = math.max(0, math.floor(heap_before_kb - collectgarbage("count"))),
        before_avail_kb = before_avail_kb,
        after_avail_kb = readAvailableKb(),
    }
end

--- Stabilizes parent LuaJIT heap before fork() to reduce Copy-On-Write RAM duplication.
--- Debounced to avoid back-to-back full-heap GC sweeps when requestSlot({ subprocess = true })
--- is immediately followed by ffiutil.runInSubProcess.
---@param caller_plugin string|nil
---@param force boolean|nil
---@return boolean ran_stabilize
function Conductor.stabilizeBeforeFork(caller_plugin, force)
    local now = nowSeconds()
    if not force and (now - _last_stabilize_ts) < STABILIZE_COOLDOWN_S then
        return false
    end
    _last_stabilize_ts = now
    local available_kb = readAvailableKb()
    if available_kb and available_kb < Conductor.getThresholds().soft_min_free_kb then
        Conductor.reclaimMemory("soft", caller_plugin)
    end
    -- Shrink the parent heap at the moment of fork(); later parent GC can still dirty pages.
    -- Skipped while another child is alive: it would copy the pages that child shares.
    if childProcessAlive() then
        _stats.gc_skipped_for_child = _stats.gc_skipped_for_child + 1
    else
        collectgarbage("collect")
    end
    return true
end

local function sortQueue()
    table.sort(_queue, function(a, b)
        if a.weight ~= b.weight then
            return a.weight > b.weight
        end
        return a.seq < b.seq
    end)
end

local pumpQueue

local function schedulePump(delay)
    if _pump_scheduled then return end
    local UIManager = getUIManager()
    if not UIManager then return end
    _pump_scheduled = true
    scheduleInternal(delay or 0.05, function()
        _pump_scheduled = false
        pumpQueue()
    end)
end

--- Stops the active background task and frees its slot.
---@param task table
---@param notify_plugin boolean Also run the owner's registered on_cancel_bg
---@param reason string "preempted" | "low_memory" | "lease_expired" | "suspend" | "cancelled", passed to cancel and on_cancel_bg
local function cancelActiveTask(task, notify_plugin, reason)
    if task.finished then return end
    -- Mark first so a done() or cancel() made from inside the callbacks is a no-op.
    -- _active_task stays set meanwhile so nothing new starts mid-cancellation.
    task.finished = true
    if type(task.cancel) == "function" then
        pcall(task.cancel, reason)
    end
    local reg = notify_plugin and task.plugin and _registered_plugins[task.plugin]
    if reg and type(reg.on_cancel_bg) == "function" then
        pcall(reg.on_cancel_bg, reason)
    end
    if _active_task == task then
        _active_task = nil
    end
    _last_bg_finish_ts = nowSeconds()
end

--- Cancels preemptible idle_bg tasks when a foreground task arrives under low memory.
local function preemptIdleWork()
    if _active_task and _active_task.priority == "idle_bg" then
        _stats.slots_preempted = _stats.slots_preempted + 1
        cancelActiveTask(_active_task, true, "preempted")
    end
end

--- Puts a transparent timer back at the end of its priority band with a backoff.
---@param task table
local function deferTask(task)
    task.deferrals = (task.deferrals or 0) + 1
    task.not_before = nowSeconds() + DEFERRAL_BACKOFF_S * task.deferrals
    _seq = _seq + 1
    task.seq = _seq
    _stats.slots_deferred_low_mem = _stats.slots_deferred_low_mem + 1
    table.insert(_queue, task)
    sortQueue()
end

--- Puts a requestSlot job back in the queue because there is not yet room for its
--- learned memory cost. Waits 2, 4, 8, then 16 s.
---@param task table
local function deferForCost(task)
    task.cost_deferrals = (task.cost_deferrals or 0) + 1
    task.not_before = nowSeconds() + 2 ^ task.cost_deferrals
    _seq = _seq + 1
    task.seq = _seq
    _stats.slots_deferred_cost = _stats.slots_deferred_cost + 1
    table.insert(_queue, task)
    sortQueue()
end

local function jobKey(task)
    return tostring(task.plugin) .. ":" .. tostring(task.task)
end

local ensureWatcher -- defined with the memory watcher below

--- Private (not shared with KOReader) resident memory of a child process, in KB, from
--- /proc/<pid>/statm. Nil if the file can't be read.
---@param pid number
---@return number|nil
local function childPrivateKb(pid)
    local f = io.open(_proc_root .. "/" .. tostring(pid) .. "/statm", "r")
    if not f then return nil end
    local _, resident, shared = f:read("*number", "*number", "*number")
    f:close()
    if not resident then return nil end
    return math.max(0, resident - (shared or 0)) * 4 -- 4 KB pages
end

--- Samples what a running job costs: the private memory of its plugin's child processes
--- plus how much KOReader's own Lua heap has grown since the job started. Unlike the
--- drop in system free memory, this does not count whatever else the user is doing.
---@param task table
local function sampleJobCost(task)
    if not task.cost_heap_start_kb then return end
    local cost_kb = math.max(0, collectgarbage("count") - task.cost_heap_start_kb)
    for pid, info in pairs(_active_subprocesses) do
        if info.plugin == task.plugin then
            -- A fresh child already "holds" KOReader's pages through copy-on-write, so only
            -- what it has added since it was forked counts
            cost_kb = cost_kb + math.max(0, (childPrivateKb(pid) or 0) - (info.base_kb or 0))
        end
    end
    task.cost_peak_kb = math.max(task.cost_peak_kb or 0, cost_kb)
end

local function startCostSampler(task)
    task.cost_heap_start_kb = collectgarbage("count")
    task.cost_start_kb = task.cost_heap_start_kb
    task.cost_peak_kb = 0
    -- A sync job finishes before any timer could fire; done() takes its one sample
    if task.sync then return end
    local function tick()
        if task.finished or _active_task ~= task then return end
        sampleJobCost(task)
        scheduleInternal(COST_SAMPLE_INTERVAL_S, tick)
    end
    scheduleInternal(COST_SAMPLE_INTERVAL_S, tick)
end

reportState = function()
    -- Held timers finish within the same tick, so only real background jobs are listed
    local jobs = {}
    if _active_task and not _active_task.transparent then
        jobs[1] = tostring(_active_task.plugin) .. ":" .. tostring(_active_task.task)
    end
    local children = {}
    for _, info in pairs(_active_subprocesses) do
        children[#children + 1] = tostring(info.plugin)
    end
    table.sort(children)
    CrashReport.update({ jobs = jobs, children = children, level = _mem_level, avail_kb = _last_avail_kb })
end

--- Runs a job's body. Children it starts belong to the job, so while it runs they are not
--- credited to a timer that happened to submit the job (timers are not jobs).
local function runSlotBody(task, done)
    if task.transparent then
        return xpcall(function() task.run(done) end, debug.traceback)
    end
    _slot_run_depth = _slot_run_depth + 1
    local ok, err = xpcall(function() task.run(done) end, debug.traceback)
    _slot_run_depth = _slot_run_depth - 1
    return ok, err
end

local function executeTask(task)
    if task.cancelled then
        schedulePump(0)
        return
    end

    -- Check memory clearance for background tasks
    if task.priority ~= "foreground" then
        local thresholds = Conductor.getThresholds()
        local critical_kb = thresholds.critical_min_free_kb
        local min_kb = task.min_free_kb
        if min_kb == nil then
            min_kb = task.priority == "idle_bg" and thresholds.soft_min_free_kb or critical_kb
        end
        -- A job that has run before needs room for its learned peak on top of the critical floor
        local cost_kb = (not task.transparent) and Profiles.jobCost(jobKey(task)) or nil
        if cost_kb and cost_kb <= 0 then cost_kb = nil end
        local need_kb = cost_kb and math.max(min_kb, critical_kb + cost_kb) or min_kb
        local available_kb = need_kb > 0 and readAvailableKb() or nil

        if available_kb and available_kb < need_kb then
            Conductor.reclaimMemory("soft", task.plugin)
            available_kb = readAvailableKb()
            if available_kb and (available_kb < critical_kb or (cost_kb and available_kb < critical_kb + cost_kb)) then
                Conductor.reclaimMemory("critical", task.plugin)
                available_kb = readAvailableKb()
            end
            if available_kb and cost_kb and available_kb >= critical_kb and available_kb < critical_kb + cost_kb then
                local label = string.format("%s:%s (needs ~%d KB, %d KB free)",
                    tostring(task.plugin), tostring(task.task), cost_kb, available_kb)
                -- Someone is waiting on an interactive job, so it gives up waiting sooner
                local max_waits = task.priority == "idle_bg" and MAX_COST_DEFERRALS or MAX_COST_DEFERRALS_INTERACTIVE
                if (task.cost_deferrals or 0) < max_waits then
                    deferForCost(task)
                    logInfo("waiting for room to run " .. label)
                    schedulePump(0.1)
                    return
                elseif task.priority == "idle_bg" then
                    _stats.slots_rejected_low_mem = _stats.slots_rejected_low_mem + 1
                    -- A job that is skipped never runs, so its learned cost could never come down
                    -- and it would be skipped forever. Let it shrink on every skip.
                    Profiles.decayJobCost(jobKey(task), SKIPPED_COST_DECAY)
                    logWarn("skipping " .. label .. ": no room after repeated waits")
                    if type(task.on_rejected) == "function" then
                        pcall(task.on_rejected, "low_memory")
                    end
                    schedulePump(0.1)
                    return
                end
                logWarn("running " .. label .. " anyway: interactive work after repeated waits")
            end
            if available_kb and available_kb < critical_kb and task.priority == "idle_bg" then
                local label = string.format("%s:%s (%d KB avail < %d KB)",
                    tostring(task.plugin), tostring(task.task), available_kb, critical_kb)
                if not task.transparent then
                    _stats.slots_rejected_low_mem = _stats.slots_rejected_low_mem + 1
                    logWarn("skipping " .. label .. " due to critical low memory")
                    if type(task.on_rejected) == "function" then
                        pcall(task.on_rejected, "low_memory")
                    end
                    schedulePump(0.1)
                    return
                end
                -- Intercepted timers are never dropped: a self-rearming loop would die
                if (task.deferrals or 0) < MAX_TRANSPARENT_DEFERRALS then
                    deferTask(task)
                    logDbg("deferring " .. label)
                    schedulePump(0.1)
                    return
                end
                logWarn("running " .. label .. " despite critical low memory after repeated deferrals")
            end
        end
    end

    if task.subprocess then
        Conductor.stabilizeBeforeFork(task.plugin)
    end

    if task.priority == "foreground" then
        _active_fg_count = _active_fg_count + 1
        local fg_done_called = false
        local function fgDone()
            if fg_done_called then return end
            fg_done_called = true
            _active_fg_count = math.max(0, _active_fg_count - 1)
            _stats.slots_completed = _stats.slots_completed + 1
            if _active_fg_count == 0 and #_queue > 0 then
                schedulePump(math.max(0.05, _cooldown_s))
            end
        end
        local fg_lease = tonumber(task.lease_s) or _slot_lease_s
        if fg_lease > 0 and not task.sync then
            scheduleInternal(fg_lease, function()
                if not fg_done_called then
                    fgDone()
                end
            end)
        end
        local ok, err = runSlotBody(task, fgDone)
        if not ok then
            logWarn("foreground task error: " .. tostring(err))
            fgDone()
        elseif task.sync then
            fgDone()
        end
        return
    end

    _active_task = task
    task.started_at = nowSeconds()
    if not task.transparent then
        reportState()
        startCostSampler(task)
        if not task.sync then ensureWatcher() end
    end

    local function done()
        if task.finished then return end
        if not task.transparent and task.cost_start_kb then
            sampleJobCost(task)
            Profiles.recordJobCost(jobKey(task), task.cost_peak_kb)
        end
        task.finished = true
        if _active_task == task then
            _active_task = nil
        end
        _stats.slots_completed = _stats.slots_completed + 1
        if not task.transparent then reportState() end
        if task.transparent then
            -- A held timer neither starts a cooldown nor pays for a GC step
            schedulePump(0.05)
            return
        end
        _last_bg_finish_ts = nowSeconds()
        if not childProcessAlive() then collectgarbage("step", 100) end
        schedulePump(math.max(0.05, _cooldown_s))
    end

    local lease_s = tonumber(task.lease_s) or _slot_lease_s
    if lease_s > 0 and not task.sync then
        local function checkLease()
            if task.finished or _active_task ~= task then
                return
            end
            local elapsed = nowSeconds() - (task.started_at or 0)
            if Conductor.hasActiveSubprocessForPlugin(task.plugin) and elapsed < HARD_SUBPROCESS_CEILING_S then
                scheduleInternal(lease_s, checkLease)
                return
            end
            _stats.lease_expirations = _stats.lease_expirations + 1
            logWarn(string.format("slot lease expired for %s:%s after %.1fs, cancelling",
                tostring(task.plugin), tostring(task.task), elapsed))
            cancelActiveTask(task, true, "lease_expired")
            schedulePump(0.1)
        end
        scheduleInternal(lease_s, checkLease)
    end

    local ok, err = runSlotBody(task, done)
    if not ok then
        logWarn(string.format("task %s:%s failed: %s", tostring(task.plugin), tostring(task.task), tostring(err)))
        done()
    elseif task.sync then
        done()
    end
end

pumpQueue = function()
    if _is_suspended then return end
    if _active_task ~= nil then return end
    if _active_fg_count > 0 then
        schedulePump(0.25)
        return
    end
    if Conductor.getActiveSubprocessCount() > 0 then
        schedulePump(0.5)
        return
    end
    if #_queue == 0 then return end

    -- Take the first task that is not waiting out a deferral backoff
    local now = nowSeconds()
    local index, wait
    for i, queued in ipairs(_queue) do
        if queued.cancelled or not queued.not_before or queued.not_before <= now then
            index = i
            break
        end
        wait = math.min(wait or math.huge, queued.not_before - now)
    end
    if not index then
        schedulePump(wait)
        return
    end

    local next_task = _queue[index]
    -- A held heavy timer also waits for the user to pause, so page turns stay smooth
    if next_task.heavy and not next_task.cancelled then
        local since_input = now - _last_input_ts
        if since_input >= 0 and since_input < USER_ACTIVE_WINDOW_S then
            schedulePump(USER_ACTIVE_WINDOW_S - since_input)
            return
        end
    end
    -- Held timers are usually trivial, so they skip the cooldown between background jobs
    if next_task.priority == "idle_bg" and not next_task.transparent
        and _cooldown_s > 0 and _last_bg_finish_ts > 0 then
        local elapsed = now - _last_bg_finish_ts
        if elapsed < _cooldown_s then
            schedulePump(_cooldown_s - elapsed)
            return
        end
    end

    table.remove(_queue, index)

    if next_task.cancelled then
        schedulePump(0)
        return
    end

    executeTask(next_task)
end

local function makeHandle(task)
    return {
        id = task.id,
        cancel = function()
            task.cancelled = true
            if _active_task == task then
                -- The caller targeted this one task, so leave the plugin's other work alone
                cancelActiveTask(task, false, "cancelled")
                schedulePump(0.05)
            end
        end,
    }
end

local function backgroundActive()
    return (_active_task ~= nil and not _active_task.transparent) or next(_active_subprocesses) ~= nil
end

--- While background work runs, checks memory every second. Below the soft floor it
--- reclaims caches; below the critical floor it reclaims harder and, if that is not
--- enough, stops the running idle_bg job so the user's foreground work wins. It stops
--- by itself as soon as no job or child process is running, so it adds no timers otherwise.
local function watchMemory()
    _watcher_running = false
    if not _enabled or _is_suspended or not backgroundActive() then return end
    local available_kb = readAvailableKb()
    if available_kb then
        local thresholds = Conductor.getThresholds()
        if available_kb < thresholds.critical_min_free_kb then
            Conductor.reclaimMemory("critical")
            available_kb = readAvailableKb()
            local task = _active_task
            if available_kb and available_kb < thresholds.critical_min_free_kb
                and task and not task.transparent and task.priority == "idle_bg" then
                _stats.slots_preempted_low_mem = _stats.slots_preempted_low_mem + 1
                logWarn(string.format("stopping %s:%s: only %d KB free while it ran",
                    tostring(task.plugin), tostring(task.task), available_kb))
                cancelActiveTask(task, true, "low_memory")
                if type(task.on_rejected) == "function" then
                    pcall(task.on_rejected, "low_memory")
                end
                schedulePump(math.max(1, _cooldown_s))
            end
        elseif available_kb < thresholds.soft_min_free_kb then
            -- Leave the running job's own caches alone
            Conductor.reclaimMemory("soft", _active_task and _active_task.plugin)
        end
    end
    ensureWatcher()
end

ensureWatcher = function()
    if _watcher_running or not _enabled or not backgroundActive() then return end
    _watcher_running = true
    scheduleInternal(WATCH_INTERVAL_S, watchMemory)
end

--- Requests a managed execution slot from the Conductor.
---@param opts table { plugin?: string, task?: string, priority?: string, min_free_kb?: number, lease_s?: number, dedupe_key?: string, subprocess?: boolean, sync?: boolean, run: function(done), cancel?: function(), on_rejected?: function(reason) }
--- `transparent` is set internally for intercepted timers, which are deferred but never dropped.
---@return table slot_handle { id: number, cancel: function() }
function Conductor.requestSlot(opts)
    assert(type(opts) == "table" and type(opts.run) == "function", "Conductor.requestSlot requires opts.run function")

    local plugin_id = (opts.plugin and tostring(opts.plugin):lower())
        or Conductor.identifyCallerPlugin({ deep = true }) or "unknown"
    local priority = opts.priority or "idle_bg"
    if not PRIORITY_WEIGHT[priority] then
        priority = "idle_bg"
    end
    local weight = PRIORITY_WEIGHT[priority]

    _stats.slots_requested = _stats.slots_requested + 1

    if not _enabled then
        -- Same error handling as the managed path, so a disabled Conductor never
        -- turns a task error into a crash in the caller
        local ok, err = xpcall(function() opts.run(function() end) end, debug.traceback)
        if not ok then
            logWarn(string.format("task %s:%s failed: %s", tostring(plugin_id), tostring(opts.task or "task"), tostring(err)))
        end
        return { id = 0, cancel = function() end }
    end

    if _is_suspended and priority == "idle_bg" and not opts.transparent then
        _stats.slots_rejected_suspended = _stats.slots_rejected_suspended + 1
        if type(opts.on_rejected) == "function" then
            pcall(opts.on_rejected, "suspended")
        end
        return { id = 0, cancel = function() end }
    end

    -- Deduplicate identical pending tasks in the queue before allocating a new slot
    local dedupe_key = opts.dedupe_key
    if dedupe_key and priority ~= "foreground" then
        for _, existing in ipairs(_queue) do
            if not existing.cancelled and existing.dedupe_key == dedupe_key then
                _stats.slots_deduplicated = _stats.slots_deduplicated + 1
                if opts.transparent and existing.transparent then
                    existing.run = opts.run -- latest timer arguments win
                end
                if weight > existing.weight then
                    existing.priority = priority
                    existing.weight = weight
                    sortQueue()
                end
                return makeHandle(existing)
            end
        end
    end

    _seq = _seq + 1
    local task = {
        id = _seq,
        seq = _seq,
        plugin = plugin_id,
        task = opts.task or "task",
        priority = priority,
        weight = weight,
        min_free_kb = opts.min_free_kb,
        lease_s = opts.lease_s,
        dedupe_key = dedupe_key,
        subprocess = (opts.subprocess == true),
        sync = (opts.sync == true),
        run = opts.run,
        cancel = opts.cancel,
        on_rejected = opts.on_rejected,
        orig_action = opts._orig_action,
        transparent = (opts.transparent == true),
        heavy = (opts._heavy == true),
        cancelled = false,
        finished = false,
    }

    local handle = makeHandle(task)

    -- A held timer never waits longer than its deadline: past it, run it where it is
    local deadline_s = tonumber(opts._deadline_s)
    if deadline_s and deadline_s > 0 then
        scheduleInternal(deadline_s, function()
            if task.cancelled or task.finished then return end
            for i = #_queue, 1, -1 do
                if _queue[i] == task then
                    table.remove(_queue, i)
                    task.finished = true
                    _stats.timers_hold_expired = _stats.timers_hold_expired + 1
                    local ok, err = xpcall(function() task.run(function() end) end, debug.traceback)
                    if not ok then
                        logWarn(string.format("held timer %s failed: %s", tostring(task.plugin), tostring(err)))
                    end
                    return
                end
            end
        end)
    end

    if priority == "foreground" then
        local available_kb = readAvailableKb()
        if available_kb and available_kb < Conductor.getThresholds().soft_min_free_kb then
            preemptIdleWork()
            Conductor.reclaimMemory("soft", plugin_id)
        end
        executeTask(task)
        return handle
    end

    table.insert(_queue, task)
    sortQueue()

    if _active_task == nil and _active_fg_count == 0 and Conductor.getActiveSubprocessCount() == 0 then
        pumpQueue()
    else
        schedulePump(0.25)
    end

    return handle
end

--- Notifies the Conductor that the device is suspending.
function Conductor.onSuspend()
    _is_suspended = true
    if _active_task and _active_task.priority == "idle_bg" then
        cancelActiveTask(_active_task, true, "suspend")
    end
    -- Drop queued idle_bg API tasks on suspend; intercepted timers wait for resume
    for i = #_queue, 1, -1 do
        local t = _queue[i]
        if t.priority == "idle_bg" and not t.transparent then
            t.cancelled = true
            _stats.slots_rejected_suspended = _stats.slots_rejected_suspended + 1
            if type(t.on_rejected) == "function" then
                pcall(t.on_rejected, "suspended")
            end
            table.remove(_queue, i)
        end
    end
    Conductor.reclaimMemory("soft")
    Conductor.saveSessionState(true)

    local total_interventions = _stats.slots_requested + _stats.reclaims_soft + _stats.reclaims_critical + _stats.subprocesses_tracked
    if total_interventions > 0 then
        logInfo(string.format(
            "session summary: slots=%d (done=%d, dedup=%d, low_mem=%d, preempt=%d), reclaims=%d/%d, forks=%d",
            _stats.slots_requested, _stats.slots_completed, _stats.slots_deduplicated,
            _stats.slots_rejected_low_mem, _stats.slots_preempted,
            _stats.reclaims_soft, _stats.reclaims_critical, _stats.subprocesses_tracked))
    end
end

--- Notifies the Conductor that the device has resumed from suspend.
function Conductor.onResume()
    _is_suspended = false
    CrashReport.markRunning()
    if #_queue > 0 then
        schedulePump(1.0)
    end
end

local function settingsPath(name)
    local ok, DataStorage = pcall(require, "datastorage")
    if not (ok and DataStorage and DataStorage.getSettingsDir) then return nil end
    local ok_dir, dir = pcall(DataStorage.getSettingsDir, DataStorage)
    if not (ok_dir and type(dir) == "string") then return nil end
    return dir .. "/" .. name
end

--- Starts this KOReader session once: loads learned heavy timers and reads what the
--- previous session left behind. Later calls return the same report.
---@return table|nil previous session report when it ended abnormally with work running or low memory
function Conductor.startSession()
    if _session_started then return _previous_session end
    _session_started = true
    Profiles.load(settingsPath(PROFILES_FILE))
    local previous = CrashReport.start(settingsPath(SESSION_STATE_FILE), {
        clock = nowSeconds,
        schedule = scheduleInternal,
    })
    if CrashReport.isNoteworthy(previous) then
        _previous_session = previous
        logWarn(string.format("previous session ended unexpectedly (memory %s, %s KB free, jobs: %s, child processes: %s)",
            tostring(previous.level), tostring(previous.avail_kb),
            table.concat(previous.jobs, ", "), table.concat(previous.children, ", ")))
    end
    return _previous_session
end

--- Returns the previous session's report once, for showing a notice; nil afterwards.
---@return table|nil
function Conductor.takePreviousSessionReport()
    local report = _previous_session
    _previous_session = nil
    return report
end

--- Saves learned heavy timers and marks the session clean (on suspend and exit).
---@param clean boolean
function Conductor.saveSessionState(clean)
    pcall(Profiles.save, settingsPath(PROFILES_FILE))
    if clean then CrashReport.markClean() end
end

--- Records user input; held heavy timers wait until the user pauses. At most every
--- 5 s it also checks memory, so heavy screens other plugins open get caches freed
--- for them without the Conductor running any timer of its own.
function Conductor.noteUserInput()
    local now = nowSeconds()
    _last_input_ts = now
    if not _enabled or (now >= _last_input_mem_check and now - _last_input_mem_check < INPUT_MEM_CHECK_INTERVAL_S) then
        return
    end
    _last_input_mem_check = now
    _stats.input_memory_checks = _stats.input_memory_checks + 1
    local available_kb = readAvailableKb()
    if available_kb and available_kb < Conductor.getThresholds().soft_min_free_kb then
        Conductor.reclaimMemory("soft")
    end
end

--- For tests: where per-process files live (default "/proc").
function Conductor._setProcRoot(path)
    _proc_root = path or "/proc"
end

--- Makes a child process the out-of-memory killer's first choice, so if memory runs
--- out the kernel stops background work instead of KOReader. Raising a process's own
--- children needs no privileges and works on Kindle's 3.0 kernels.
---@param pid number
---@return boolean
local function deprioritizeChild(pid)
    local f = io.open(_proc_root .. "/" .. tostring(pid) .. "/oom_score_adj", "w")
    if not f then return false end
    local ok = f:write(tostring(CHILD_OOM_SCORE_ADJ)) ~= nil
    ok = (f:close() ~= nil) and ok
    if ok then _stats.children_deprioritized = _stats.children_deprioritized + 1 end
    return ok
end

--- Names a timer callback by where it is defined, e.g. "bookshelf.koplugin/main.lua:812".
---@param action function
---@return string|nil
function Conductor.timerKey(action)
    if type(action) ~= "function" then return nil end
    local cached = _timer_keys[action]
    if cached ~= nil then return cached or nil end
    local info = debug.getinfo(action, "S")
    local key = false
    if info and info.what ~= "C" and type(info.source) == "string" then
        local src = info.source:gsub("^@", "")
        src = src:match("([^/\\]+%.koplugin[/\\].+)$") or src:match("([^/\\]+)$") or src
        key = src .. ":" .. tostring(info.linedefined)
    end
    _timer_keys[action] = key
    return key or nil
end

--- Runs a timer callback and records how heavy it was. Errors still reach the caller.
local function runMeasured(key, action, args, n)
    if not key then
        return action(unpack(args, 1, n))
    end
    local forks_before = _fork_counter
    local t0 = nowSeconds()
    local heap0 = collectgarbage("count")
    local ok, err = xpcall(function() action(unpack(args, 1, n)) end, debug.traceback)
    Profiles.record(key, nowSeconds() - t0, collectgarbage("count") - heap0, _fork_counter > forks_before)
    _stats.timers_measured = _stats.timers_measured + 1
    if not ok then error(err, 0) end
end

--- Whether a heavy timer should wait: another child process is running, memory is low,
--- or the user is in the middle of interacting.
local function shouldHoldHeavy()
    if Conductor.getActiveSubprocessCount() > 0 or _active_task ~= nil then return true end
    if isMemoryTight() then return true end
    local since_input = nowSeconds() - _last_input_ts
    return since_input >= 0 and since_input < USER_ACTIVE_WINDOW_S
end

--- Installs transparent runtime wrappers on UIManager and ffi/util.
--- Table-aware and idempotent: safe across module load, init(), and test mocks.
---@return boolean
function Conductor.installHooks()
    local UIManager = getUIManager()
    if UIManager and type(UIManager.scheduleIn) == "function" and not UIManager._sf_conductor_hooked then
        UIManager._sf_conductor_hooked = true
        Conductor.startSession()

        -- Know when the user is interacting, the same way KOReader's AutoSuspend does
        if type(UIManager.event_hook) == "table" and type(UIManager.event_hook.registerWidget) == "function" then
            pcall(UIManager.event_hook.registerWidget, UIManager.event_hook, "InputEvent", {
                onInputEvent = function() Conductor.noteUserInput() end,
            })
        end

        -- A normal exit or restart marks the session clean and saves learned timers
        if type(UIManager.quit) == "function" then
            local orig_quit = UIManager.quit
            UIManager.quit = function(self_ui, ...)
                pcall(Conductor.saveSessionState, true)
                return orig_quit(self_ui, ...)
            end
        end
        local orig_scheduleIn = UIManager.scheduleIn
        local orig_unschedule = UIManager.unschedule
        _orig_scheduleIn = orig_scheduleIn

        UIManager.scheduleIn = function(self_ui, delay, action, ...)
            if not _enabled or not _timer_interception or _is_conductor_internal or type(action) ~= "function" then
                return orig_scheduleIn(self_ui, delay, action, ...)
            end

            -- Pass through micro-timers, timers from KOReader itself or its bundled
            -- plugins (sleep, page turns, sync) and timers from foreground plugins.
            if (tonumber(delay) or 0) <= MICRO_TIMER_THRESHOLD_S then
                return orig_scheduleIn(self_ui, delay, action, ...)
            end
            local caller_plugin = Conductor.identifyCallerPlugin()
            if not caller_plugin
                or CORE_KOREADER_PLUGINS[caller_plugin .. ".koplugin"]
                or Conductor.isPluginInForeground(caller_plugin) then
                return orig_scheduleIn(self_ui, delay, action, ...)
            end

            local key = Conductor.timerKey(action)
            local extra_args = { ... }
            local extra_n = select("#", ...)
            local wrapped_fn
            wrapped_fn = function()
                local list = _action_map[action]
                if type(list) == "table" then
                    for i = #list, 1, -1 do
                        if list[i] == wrapped_fn then
                            table.remove(list, i)
                        end
                    end
                    if #list == 0 then
                        _action_map[action] = nil
                    end
                end
                if not _enabled or not _timer_interception then
                    action(unpack(extra_args, 1, extra_n))
                    return
                end
                -- Cheap timers always run now. A heavy one waits only while another
                -- child process or background job runs, memory is low, or the user is
                -- interacting. A plugin polling its own child process is never held,
                -- but a timer that starts children still waits for that plugin's own.
                if not Profiles.isHeavy(key)
                    or Conductor.isPluginInForeground(caller_plugin)
                    or (Conductor.hasActiveSubprocessForPlugin(caller_plugin) and not Profiles.startsChildren(key))
                    or not shouldHoldHeavy() then
                    _stats.timers_passed_through = _stats.timers_passed_through + 1
                    runMeasured(key, action, extra_args, extra_n)
                    return
                end
                _stats.timers_held_heavy = _stats.timers_held_heavy + 1
                Conductor.requestSlot({
                    plugin = caller_plugin,
                    task = "heavy_timer",
                    priority = "idle_bg",
                    sync = true,
                    transparent = true,
                    dedupe_key = action,
                    _orig_action = action,
                    _heavy = true,
                    _deadline_s = MAX_HEAVY_HOLD_S,
                    run = function()
                        runMeasured(key, action, extra_args, extra_n)
                    end,
                })
            end

            if not _action_map[action] then
                _action_map[action] = {}
            end
            table.insert(_action_map[action], wrapped_fn)
            return orig_scheduleIn(self_ui, delay, wrapped_fn)
        end

        if type(orig_unschedule) == "function" then
            UIManager.unschedule = function(self_ui, action, ...)
                local removed_queued = false
                local removed_wrapped = false
                if type(action) == "function" then
                    for i = #_queue, 1, -1 do
                        if _queue[i].orig_action == action and not _queue[i].cancelled then
                            _queue[i].cancelled = true
                            removed_queued = true
                        end
                    end
                    local wrappers = _action_map[action]
                    if type(wrappers) == "table" then
                        _action_map[action] = nil
                        for _, wrapped in ipairs(wrappers) do
                            local ok_u, res = pcall(orig_unschedule, self_ui, wrapped, ...)
                            if ok_u and res then
                                removed_wrapped = true
                            end
                        end
                    end
                end
                local removed_orig = orig_unschedule(self_ui, action, ...)
                return (removed_wrapped or removed_orig or removed_queued) == true
            end
        end
    end

    local ok_ffi, ffiutil = pcall(require, "ffi/util")
    if ok_ffi and type(ffiutil) == "table" and type(ffiutil.runInSubProcess) == "function" and not ffiutil._sf_conductor_hooked then
        ffiutil._sf_conductor_hooked = true
        local orig_runInSubProcess = ffiutil.runInSubProcess
        local orig_isSubProcessDone = ffiutil.isSubProcessDone
        local orig_terminateSubProcess = ffiutil.terminateSubProcess
        _orig_isSubProcessDone = orig_isSubProcessDone

        ffiutil.runInSubProcess = function(func, with_pipe, double_fork, ...)
            local caller_plugin = nil
            if _enabled then
                caller_plugin = Conductor.identifyCallerPlugin({ deep = true })
                -- A fork from a callback chain whose stack no longer shows the plugin
                -- (network reply, nested timer) belongs to the job holding the lane
                if not caller_plugin and _active_task and not _active_task.transparent then
                    caller_plugin = _active_task.plugin
                end
                -- requestSlot jobs with subprocess = true were already stabilized; for
                -- other plugins the full GC only runs while they are being managed
                if _timer_interception then
                    Conductor.stabilizeBeforeFork(caller_plugin)
                end
            end
            -- Keep every return value: newer KOReader returns extra fds (the
            -- OTA updater's bidirectional pipe needs the write end) (#5099)
            local rets = { n = 0 }
            do
                local function pack(...) return { n = select("#", ...), ... } end
                rets = pack(orig_runInSubProcess(func, with_pipe, double_fork, ...))
            end
            local pid = rets[1]
            -- Lets a timer that is running right now be learned as one that forks
            if _slot_run_depth == 0 then _fork_counter = _fork_counter + 1 end
            if _enabled and pid and not double_fork then
                _stats.subprocesses_tracked = _stats.subprocesses_tracked + 1
                _active_subprocesses[pid] = {
                    plugin = caller_plugin or "unknown",
                    started_at = nowSeconds(),
                }
                _active_subprocesses[pid].base_kb = childPrivateKb(pid)
                -- API plugins' children always; other plugins' only while they are managed
                if _timer_interception or (caller_plugin and _registered_plugins[caller_plugin]) then
                    pcall(deprioritizeChild, pid)
                end
                reportState()
                ensureWatcher()
            end
            return (table.unpack or unpack)(rets, 1, rets.n)
        end

        local function onSubprocessFinished(pid)
            if pid and _active_subprocesses[pid] then
                _active_subprocesses[pid] = nil
                reportState()
                if Conductor.getActiveSubprocessCount() == 0 then
                    _last_bg_finish_ts = nowSeconds()
                    collectgarbage("step", 100)
                    if #_queue > 0 then
                        schedulePump(math.max(0.05, _cooldown_s))
                    end
                end
            end
        end

        if type(orig_isSubProcessDone) == "function" then
            ffiutil.isSubProcessDone = function(pid, ...)
                local done = orig_isSubProcessDone(pid, ...)
                if done then
                    onSubprocessFinished(pid)
                end
                return done
            end
        end

        if type(orig_terminateSubProcess) == "function" then
            ffiutil.terminateSubProcess = function(pid, ...)
                local result = orig_terminateSubProcess(pid, ...)
                onSubprocessFinished(pid)
                return result
            end
        end
    end

    logDbg("runtime hooks installed")
    return true
end

--- Resets internal Conductor state (intended strictly for unit tests).
function Conductor._resetForTests()
    _enabled = true
    _timer_interception = true
    _is_suspended = false
    _is_conductor_internal = false
    _meminfo_path_override = nil
    _clock_fn = nil
    _cooldown_s = 0
    _slot_lease_s = DEFAULT_SLOT_LEASE_S
    _last_bg_finish_ts = 0
    _last_stabilize_ts = -999
    _last_soft_reclaim_ts = -999
    _last_critical_reclaim_ts = -999
    _last_prune_ts = -999
    _thresholds_cache = {}
    _tight_checked_at = nil
    _tight_cached = false
    _last_input_ts = -999
    _fork_counter = 0
    _slot_run_depth = 0
    _mem_level = "ok"
    _last_avail_kb = nil
    _session_started = false
    _previous_session = nil
    _timer_keys = setmetatable({}, { __mode = "k" })
    _watcher_running = false
    _last_input_mem_check = -999
    -- _proc_root is left as set: tests point it away from the real /proc once, up front
    Profiles.reset()
    CrashReport.reset()
    _seq = 0
    _queue = {}
    _active_task = nil
    _active_fg_count = 0
    _pump_scheduled = false
    _registered_plugins = {}
    _active_subprocesses = {}
    _action_map = setmetatable({}, { __mode = "k" })
    _stats = newStats()
end

return Conductor
