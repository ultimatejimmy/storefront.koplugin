--- storefront_crash_report.lua
--- Keeps a small session-state file (under 1 KB) so that after KOReader is killed
--- (for example by the out-of-memory killer) the next start can say what was running.
---
--- Writes happen only when the state changes, at most once every MIN_WRITE_INTERVAL_S
--- (a trailing write catches the last change), and never on a timer. The file lives in
--- the settings folder, not /tmp, because /tmp on Kindle is held in RAM.

local CrashReport = {}

local MIN_WRITE_INTERVAL_S = 5
CrashReport.MIN_WRITE_INTERVAL_S = MIN_WRITE_INTERVAL_S

local _path = nil
local _state = nil
local _clock = os.time
local _schedule = nil -- function(delay_s, fn)
local _last_write_at = nil
local _write_pending = false
local _writes = 0

local function encode(state)
    local ok, encoded = pcall(require("json").encode, state)
    return ok and encoded or nil
end

local function writeNow()
    _write_pending = false
    if not (_path and _state) then return false end
    _state.updated = os.time()
    local encoded = encode(_state)
    if not encoded then return false end
    local ok = require("storefront_utils").writeFileAtomic(_path, encoded)
    _last_write_at = _clock()
    _writes = _writes + 1
    return ok == true
end

local function requestWrite()
    if _write_pending then return end
    local now = _clock()
    local since = _last_write_at and (now - _last_write_at) or math.huge
    if since >= MIN_WRITE_INTERVAL_S or not _schedule then
        writeNow()
        return
    end
    _write_pending = true
    _schedule(MIN_WRITE_INTERVAL_S - since, writeNow)
end

local function sameList(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

--- Starts a session: returns what the previous session left behind if it did not end
--- cleanly, then records that this session is running.
---@param path string
---@param opts table|nil { clock?: function, schedule?: function(delay_s, fn) }
---@return table|nil previous { avail_kb, level, jobs, children, updated }
function CrashReport.start(path, opts)
    _path = path
    _clock = (opts and opts.clock) or os.time
    _schedule = opts and opts.schedule or nil
    _last_write_at = nil
    _write_pending = false

    local previous = nil
    local f = path and io.open(path, "r")
    if f then
        local content = f:read("*a")
        f:close()
        local ok, data = pcall(require("json").decode, content or "")
        if ok and type(data) == "table" and data.clean == false then
            previous = {
                avail_kb = tonumber(data.avail_kb),
                level = data.level or "ok",
                jobs = type(data.jobs) == "table" and data.jobs or {},
                children = type(data.children) == "table" and data.children or {},
                updated = tonumber(data.updated),
            }
        end
    end

    _state = { clean = false, level = "ok", jobs = {}, children = {}, started = os.time() }
    writeNow()
    return previous
end

--- Records the current state; writes only if something the report shows has changed.
---@param snapshot table { avail_kb?: number, level?: string, jobs?: string[], children?: string[] }
function CrashReport.update(snapshot)
    if not _state or type(snapshot) ~= "table" then return end
    local changed = false
    if snapshot.level and snapshot.level ~= _state.level then
        _state.level = snapshot.level
        changed = true
    end
    if snapshot.avail_kb then
        _state.avail_kb = snapshot.avail_kb -- recorded with the next write, never a reason to write
    end
    for _, field in ipairs({ "jobs", "children" }) do
        local list = snapshot[field]
        if type(list) == "table" and not sameList(list, _state[field]) then
            _state[field] = list
            changed = true
        end
    end
    if changed and not _state.clean then
        requestWrite()
    end
end

--- Marks a clean exit or suspend, written immediately.
function CrashReport.markClean()
    if not _state then return end
    _state.clean = true
    writeNow()
end

--- Marks the session as running again (after resume), written immediately.
function CrashReport.markRunning()
    if not _state or not _state.clean then return end
    _state.clean = false
    writeNow()
end

--- Whether a previous session's report is worth telling the user about: memory was
--- low, or background work or a child process was running when it ended.
---@param previous table|nil
---@return boolean
function CrashReport.isNoteworthy(previous)
    if type(previous) ~= "table" then return false end
    return previous.level ~= "ok" or #previous.jobs > 0 or #previous.children > 0
end

--- For tests and diagnostics.
function CrashReport.getWriteCount() return _writes end
function CrashReport.getState() return _state end
function CrashReport.reset()
    _path, _state, _schedule = nil, nil, nil
    _clock = os.time
    _last_write_at = nil
    _write_pending = false
    _writes = 0
end

return CrashReport
