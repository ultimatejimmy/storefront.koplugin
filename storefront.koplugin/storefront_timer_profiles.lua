--- storefront_timer_profiles.lua
--- Learns which plugin timers are heavy, so the Memory Conductor can hold only those.
--- A timer is named by where its callback is defined (file:line), because plugins often
--- create a fresh callback each time they schedule one.
---
--- A timer counts as heavy when it started a child process recently, or when its
--- running averages exceed HEAVY_DURATION_S or HEAVY_HEAP_KB. A heavy timer goes back to
--- cheap after DEMOTE_AFTER cheap runs in a row. At most MAX_ENTRIES timers are kept.

local Profiles = {}

local HEAVY_DURATION_S = 0.2
local HEAVY_HEAP_KB = 2048
local EWMA_ALPHA = 0.3
local DEMOTE_AFTER = 5
local MAX_ENTRIES = 200

Profiles.HEAVY_DURATION_S = HEAVY_DURATION_S
Profiles.HEAVY_HEAP_KB = HEAVY_HEAP_KB
Profiles.DEMOTE_AFTER = DEMOTE_AFTER
Profiles.MAX_ENTRIES = MAX_ENTRIES

local _entries = {}
local _count = 0
local _tick = 0
local _dirty = false

-- Learned memory cost of requestSlot jobs, keyed "plugin:task": the biggest drop in
-- available memory seen while the job ran. Decays slowly, so one unusually big run
-- fades instead of blocking the job forever.
local JOB_COST_DECAY = 0.85
local MAX_JOBS = 100
local _jobs = {}
local _job_count = 0
Profiles.MAX_JOBS = MAX_JOBS

local function classify(e)
    e.heavy = e.forked or e.dur >= HEAVY_DURATION_S or e.heap >= HEAVY_HEAP_KB
end

local function evictOldest()
    local oldest_key, oldest_seen
    for key, e in pairs(_entries) do
        if not oldest_seen or e.seen < oldest_seen then
            oldest_key, oldest_seen = key, e.seen
        end
    end
    if oldest_key then
        _entries[oldest_key] = nil
        _count = _count - 1
    end
end

--- Records one run of a timer.
---@param key string
---@param duration_s number
---@param heap_growth_kb number
---@param forked boolean Whether the run started a child process
function Profiles.record(key, duration_s, heap_growth_kb, forked)
    if type(key) ~= "string" then return end
    duration_s = math.max(0, tonumber(duration_s) or 0)
    heap_growth_kb = math.max(0, tonumber(heap_growth_kb) or 0)
    _tick = _tick + 1
    local e = _entries[key]
    if not e then
        if _count >= MAX_ENTRIES then evictOldest() end
        e = { n = 0, dur = duration_s, heap = heap_growth_kb, forked = false, cheap_streak = 0 }
        _entries[key] = e
        _count = _count + 1
    else
        e.dur = e.dur + EWMA_ALPHA * (duration_s - e.dur)
        e.heap = e.heap + EWMA_ALPHA * (heap_growth_kb - e.heap)
    end
    e.n = e.n + 1
    e.seen = _tick
    local sample_heavy = forked or duration_s >= HEAVY_DURATION_S or heap_growth_kb >= HEAVY_HEAP_KB
    if forked then
        e.forked = true
    end
    if sample_heavy then
        e.cheap_streak = 0
    else
        e.cheap_streak = e.cheap_streak + 1
        if e.cheap_streak >= DEMOTE_AFTER then
            e.forked = false
        end
    end
    local was_heavy = e.heavy
    classify(e)
    if was_heavy ~= e.heavy then
        _dirty = true
    end
end

---@param key string|nil
---@return boolean
function Profiles.isHeavy(key)
    local e = key and _entries[key]
    return e ~= nil and e.heavy == true
end

--- Whether a timer has recently started a child process (cheap, no copy).
---@param key string|nil
---@return boolean
function Profiles.startsChildren(key)
    local e = key and _entries[key]
    return e ~= nil and e.forked == true
end

---@param key string
---@return table|nil a copy of the profile
function Profiles.get(key)
    local e = _entries[key]
    if not e then return nil end
    return { n = e.n, dur = e.dur, heap = e.heap, forked = e.forked, heavy = e.heavy, cheap_streak = e.cheap_streak }
end

---@return number total, number heavy
function Profiles.count()
    local heavy = 0
    for _, e in pairs(_entries) do
        if e.heavy then heavy = heavy + 1 end
    end
    return _count, heavy
end

--- Records the peak memory a requestSlot job used in one run.
---@param key string "plugin:task"
---@param peak_kb number
function Profiles.recordJobCost(key, peak_kb)
    if type(key) ~= "string" then return end
    peak_kb = math.max(0, math.floor(tonumber(peak_kb) or 0))
    _tick = _tick + 1
    local e = _jobs[key]
    if not e then
        if _job_count >= MAX_JOBS then
            local oldest_key, oldest_seen
            for k, j in pairs(_jobs) do
                if not oldest_seen or j.seen < oldest_seen then oldest_key, oldest_seen = k, j.seen end
            end
            if oldest_key then _jobs[oldest_key] = nil; _job_count = _job_count - 1 end
        end
        e = { cost = peak_kb, n = 0 }
        _jobs[key] = e
        _job_count = _job_count + 1
        _dirty = true
    else
        local previous = e.cost
        e.cost = math.max(peak_kb, math.floor(e.cost * JOB_COST_DECAY))
        if math.abs(e.cost - previous) > previous * 0.1 then _dirty = true end
    end
    e.n = e.n + 1
    e.seen = _tick
end

--- Shrinks a job's learned cost, used when the job is skipped for lack of room: it did
--- not run, so no new measurement will ever lower the figure.
---@param key string "plugin:task"
---@param factor number multiplier below 1
function Profiles.decayJobCost(key, factor)
    local e = key and _jobs[key]
    if not e then return end
    local before = e.cost
    e.cost = math.floor(e.cost * (tonumber(factor) or 0.7))
    if e.cost ~= before then _dirty = true end
end

---@param key string "plugin:task"
---@return number|nil learned peak memory in KB
function Profiles.jobCost(key)
    local e = key and _jobs[key]
    return e and e.cost or nil
end

--- Saves heavy timers and job costs, so the next session knows them before their first run.
--- Writes only when something worth keeping changed.
---@param path string
---@return boolean saved
function Profiles.save(path)
    if not _dirty or not path then return false end
    local json = require("json")
    local out = {}
    for key, e in pairs(_entries) do
        if e.heavy then
            out[key] = { dur = e.dur, heap = e.heap, forked = e.forked }
        end
    end
    local jobs = {}
    for key, e in pairs(_jobs) do
        jobs[key] = e.cost
    end
    local ok_enc, encoded = pcall(json.encode, { version = 1, timers = out, jobs = jobs })
    if not ok_enc then return false end
    local ok = require("storefront_utils").writeFileAtomic(path, encoded)
    if ok then _dirty = false end
    return ok == true
end

--- Loads heavy timers saved by an earlier session.
---@param path string
---@return number loaded
function Profiles.load(path)
    local f = path and io.open(path, "r")
    if not f then return 0 end
    local content = f:read("*a")
    f:close()
    local ok, data = pcall(require("json").decode, content or "")
    if not ok or type(data) ~= "table" or type(data.timers) ~= "table" then return 0 end
    if type(data.jobs) == "table" then
        for key, cost in pairs(data.jobs) do
            if type(key) == "string" and tonumber(cost) and not _jobs[key] and _job_count < MAX_JOBS then
                _tick = _tick + 1
                _jobs[key] = { cost = math.floor(tonumber(cost)), n = 0, seen = _tick }
                _job_count = _job_count + 1
            end
        end
    end
    local loaded = 0
    for key, saved in pairs(data.timers) do
        if type(key) == "string" and type(saved) == "table" and not _entries[key] and _count < MAX_ENTRIES then
            _tick = _tick + 1
            local e = {
                n = 0, cheap_streak = 0, seen = _tick,
                dur = tonumber(saved.dur) or 0, heap = tonumber(saved.heap) or 0, forked = saved.forked == true,
            }
            classify(e)
            _entries[key] = e
            _count = _count + 1
            loaded = loaded + 1
        end
    end
    return loaded
end

function Profiles.reset()
    _entries = {}
    _count = 0
    _tick = 0
    _dirty = false
    _jobs = {}
    _job_count = 0
end

return Profiles
