-- storefront_conductor_test.lua
-- Unit tests for Storefront Memory Conductor (storefront_conductor.lua)

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local failures = 0
local function check(label, condition)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label)
    end
    io.stdout:flush()
end

-- Build a controllable UIManager mock with manual timer queue + broadcastEvent
local scheduled_timers = {}
local broadcast_events = {}
local mock_uimanager = {
    _window_stack = {},
    scheduleIn = function(self, delay, action)
        local entry = { delay = delay, action = action, cancelled = false }
        table.insert(scheduled_timers, entry)
        return entry
    end,
    unschedule = function(self, action)
        local removed = false
        for _, entry in ipairs(scheduled_timers) do
            if entry.action == action and not entry.cancelled then
                entry.cancelled = true
                removed = true
            end
        end
        return removed
    end,
    nextTick = function(self, action)
        if type(action) == "function" then action() end
    end,
    broadcastEvent = function(self, ev)
        table.insert(broadcast_events, ev)
    end,
    show = function() end,
    close = function() end,
    setDirty = function() end,
    forceRePaint = function() end,
}
package.loaded["ui/uimanager"] = mock_uimanager

local function flushTimers(limit, max_delay)
    limit = limit or 50
    max_delay = max_delay or 5
    local ran = 0
    local idx = 1
    while idx <= #scheduled_timers and ran < limit do
        local entry = scheduled_timers[idx]
        if entry.cancelled then
            table.remove(scheduled_timers, idx)
        elseif (tonumber(entry.delay) or 0) <= max_delay then
            table.remove(scheduled_timers, idx)
            if type(entry.action) == "function" then
                ran = ran + 1
                entry.action()
            end
            idx = 1
        else
            idx = idx + 1
        end
    end
end

-- Build a controllable ffi/util mock
local next_pid = 100
local running_pids = {}
local fork_count = 0
local terminated_pids = {}
local mock_ffiutil = {
    runInSubProcess = function(fn, with_pipe, double_fork)
        fork_count = fork_count + 1
        next_pid = next_pid + 1
        if not double_fork then
            running_pids[next_pid] = true
        end
        return next_pid, next_pid + 1000, next_pid + 2000
    end,
    isSubProcessDone = function(pid, wait)
        return not running_pids[pid]
    end,
    terminateSubProcess = function(pid)
        running_pids[pid] = nil
        terminated_pids[pid] = true
    end,
    joinPath = function(...) return table.concat({ ... }, "/") end,
}
package.loaded["ffi/util"] = mock_ffiutil

print("=== Running Storefront Memory Conductor Unit Tests ===")

local Conductor = require("storefront_conductor")
-- Mock child PIDs (101, 102, ...) could match real processes: never touch the real /proc
local FAKE_PROC = "/tmp/storefront_conductor_test_proc"
os.execute("rm -rf " .. FAKE_PROC .. " && mkdir -p " .. FAKE_PROC)
Conductor._setProcRoot(FAKE_PROC)
Conductor.installHooks()

-- ----------------------------------------------------
-- Test 1: Memory Status & Kindle Shmem Thresholds
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    local tmp_mem = "/tmp/test_conductor_kindle_meminfo.txt"
    local f = io.open(tmp_mem, "w")
    if f then
        f:write([[
MemTotal:         247852 kB
MemFree:            4096 kB
Buffers:            1024 kB
Cached:            40960 kB
Shmem:             10240 kB
]])
        f:close()
        Conductor.setMeminfoPath(tmp_mem)
        local status = Conductor.getMemoryStatus()
        -- Available = 4096 + 1024 + (40960 - 10240) = 35840 kB (~35 MB)
        check("getMemoryStatus computes Kindle Shmem-adjusted available_kb", status.available_kb == 35840)
        check("getMemoryStatus detects low-memory device (256MB)", status.is_low_memory_device == true)
        check("getMemoryStatus sets Kindle soft threshold to 45MB", status.thresholds.soft_min_free_kb == 45 * 1024)
        check("getMemoryStatus sets Kindle critical threshold to 28MB", status.thresholds.critical_min_free_kb == 28 * 1024)
        check("getMemoryStatus reports luajit_heap_kb > 0", status.luajit_heap_kb > 0)
        os.remove(tmp_mem)
    else
        print("SKIP\tCould not write temp meminfo")
    end
end

-- ----------------------------------------------------
-- Test 2: Caller Plugin Identification
-- ----------------------------------------------------
do
    check("extractPluginFromSource detects .koplugin path", Conductor.extractPluginFromSource("@/mnt/us/koreader/plugins/xray.koplugin/xray_fetch.lua") == "xray")
    check("extractPluginFromSource detects sink.koplugin", Conductor.extractPluginFromSource("@plugins/sink.koplugin/main.lua") == "sink")
    check("extractPluginFromSource detects known prefix in flat path", Conductor.extractPluginFromSource("@/tmp/nimbus_sync.lua") == "nimbus")
    check("extractPluginFromSource returns nil for core KOReader path", Conductor.extractPluginFromSource("@frontend/ui/uimanager.lua") == nil)
    check("extractPluginFromSource returns nil for storefront_conductor.lua itself", Conductor.extractPluginFromSource("@plugins/storefront.koplugin/storefront_conductor.lua") == nil)
end

-- ----------------------------------------------------
-- Test 3: Priority Queue, Single-Lane Serialization & Tracked Foreground
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    scheduled_timers = {}
    local tmp_mem = "/tmp/test_conductor_healthy.txt"
    local f = io.open(tmp_mem, "w")
    if f then
        f:write("MemTotal: 524288 kB\nMemAvailable: 120000 kB\n")
        f:close()
        Conductor.setMeminfoPath(tmp_mem)
    end

    local order = {}
    local done1, done2, done3, done_fg

    Conductor.requestSlot({
        plugin = "backup",
        task = "idle_1",
        priority = "idle_bg",
        run = function(done)
            table.insert(order, "backup:idle_1")
            done1 = done
        end,
    })

    Conductor.requestSlot({
        plugin = "xray",
        task = "idle_2",
        priority = "idle_bg",
        run = function(done)
            table.insert(order, "xray:idle_2")
            done2 = done
        end,
    })

    Conductor.requestSlot({
        plugin = "sink",
        task = "dirty_push",
        priority = "interactive_bg",
        run = function(done)
            table.insert(order, "sink:dirty_push")
            done3 = done
        end,
    })

    -- Foreground task executes immediately and holds new idle_bg work until done_fg()
    Conductor.requestSlot({
        plugin = "beeline",
        task = "user_open",
        priority = "foreground",
        run = function(done)
            table.insert(order, "beeline:fg")
            done_fg = done
        end,
    })

    check("First idle_bg starts immediately and foreground preempts queue", #order == 2 and order[1] == "backup:idle_1" and order[2] == "beeline:fg")

    done1()
    flushTimers()
    check("Queued background tasks wait while foreground slot is still active", #order == 2)

    done_fg()
    flushTimers()
    check("interactive_bg runs ahead of queued idle_bg after foreground completes", #order == 3 and order[3] == "sink:dirty_push")

    done3()
    flushTimers()
    check("queued idle_bg runs after interactive_bg completes", #order == 4 and order[4] == "xray:idle_2")
    if done2 then done2() end
    os.remove(tmp_mem)
end

-- ----------------------------------------------------
-- Test 4: Low-Memory Reclaim Recovery, Cooldown & Critical Rejection
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    scheduled_timers = {}
    broadcast_events = {}
    local fake_t = 100
    Conductor.setClock(function() return fake_t end)

    local tmp_mem = "/tmp/test_conductor_lowmem.txt"
    local function writeMem(avail_kb)
        local f = io.open(tmp_mem, "w")
        if f then
            f:write(string.format("MemTotal: 247852 kB\nMemFree: %d kB\nBuffers: 0 kB\nCached: 0 kB\n", avail_kb))
            f:close()
        end
    end

    -- Case A: Memory starts at 32MB (<45MB soft), reclaim frees memory to 55MB -> task proceeds!
    writeMem(32 * 1024)
    Conductor.setMeminfoPath(tmp_mem)

    local reclaim_called = 0
    Conductor.registerPlugin({
        plugin = "nimbus",
        on_reclaim = function(level)
            reclaim_called = reclaim_called + 1
            writeMem(55 * 1024)
        end,
    })

    local ran_after_reclaim = false
    Conductor.requestSlot({
        plugin = "storefront",
        task = "catalog_sync",
        priority = "idle_bg",
        sync = true,
        run = function()
            ran_after_reclaim = true
        end,
    })

    check("Low memory triggers registered on_reclaim callback", reclaim_called == 1)
    -- onMemoryReclaim is called directly on each plugin; a broadcast on top told plugins twice
    check("Low memory reclaim sends no duplicate MemoryReclaim broadcast", #broadcast_events == 0)
    check("Task proceeds once reclaim raises available RAM above threshold", ran_after_reclaim == true)

    -- Reclaim cooldown prevents thrashing within 5s
    local skipped_res = Conductor.reclaimMemory("soft")
    check("reclaimMemory respects 5s soft cooldown", skipped_res.skipped == true and reclaim_called == 1)

    -- Case B: Memory stays critically low (15MB < 28MB) even after reclaim -> idle_bg rejected
    Conductor._resetForTests()
    scheduled_timers = {}
    Conductor.setClock(function() return fake_t end)
    writeMem(15 * 1024)
    Conductor.setMeminfoPath(tmp_mem)

    local rejected_reason = nil
    local ran_when_critical = false
    Conductor.requestSlot({
        plugin = "xray",
        task = "bg_scan",
        priority = "idle_bg",
        run = function()
            ran_when_critical = true
        end,
        on_rejected = function(reason)
            rejected_reason = reason
        end,
    })

    check("Critical low memory rejects idle_bg task without crashing", ran_when_critical == false and rejected_reason == "low_memory")
    check("Stats track low_memory rejection", Conductor.getStats().slots_rejected_low_mem == 1)
    os.remove(tmp_mem)
end

-- ----------------------------------------------------
-- Test 5: Direct onMemoryReclaim Fan-Out (Immune to return true)
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    broadcast_events = {}
    local fake_t = 200
    Conductor.setClock(function() return fake_t end)

    local child_a_called = false
    local child_b_called = false
    mock_uimanager._window_stack = {
        {
            widget = {
                {
                    onMemoryReclaim = function(self, level)
                        child_a_called = true
                        return true -- Would short-circuit WidgetContainer:propagateEvent!
                    end,
                },
                {
                    onMemoryReclaim = function(self, level)
                        child_b_called = true
                        return false
                    end,
                },
            }
        }
    }

    Conductor.reclaimMemory("soft", nil, true)
    check("Direct fan-out calls child B even if child A returns true", child_a_called and child_b_called)
    mock_uimanager._window_stack = {}
end

-- ----------------------------------------------------
-- Test 6: Subprocess CoW Lockout, Lease Extension, Kernel Probe & double_fork
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    scheduled_timers = {}
    local fake_t = 1000
    Conductor.setClock(function() return fake_t end)
    Conductor.setCooldown(1.5)

    local tmp_mem = "/tmp/test_conductor_fork.txt"
    local f = io.open(tmp_mem, "w")
    if f then
        f:write("MemTotal: 524288 kB\nMemAvailable: 120000 kB\n")
        f:close()
        Conductor.setMeminfoPath(tmp_mem)
    end

    -- double_fork=true should NOT lock _active_subprocesses
    local df_pid = mock_ffiutil.runInSubProcess(function() end, false, true)
    check("double_fork=true does not lock active subprocesses", df_pid ~= nil and Conductor.getActiveSubprocessCount() == 0)

    -- Regular subprocess locks lane and extends past 120s while still alive
    local pid, rfd, wfd = mock_ffiutil.runInSubProcess(function() end, true)
    check("runInSubProcess hook passes through every return value (#5099)", rfd == pid + 1000 and wfd == pid + 2000)
    check("runInSubProcess registers active subprocess", Conductor.getActiveSubprocessCount() == 1)

    local bg_ran_during_fork = false
    Conductor.requestSlot({
        plugin = "sink",
        task = "bg_pull",
        priority = "idle_bg",
        sync = true,
        run = function()
            bg_ran_during_fork = true
        end,
    })

    flushTimers(5)
    check("Background task is held while another plugin's subprocess is running", bg_ran_during_fork == false)

    -- Advance monotonic clock by 180s while PID is still running -> must stay locked
    fake_t = 1180
    check("Subprocess stays locked at 180s while kernel reports still running", Conductor.getActiveSubprocessCount() == 1)

    -- Simulate a leaked PID that actually exited without caller polling -> probe reaps it automatically
    running_pids[pid] = nil
    check("Kernel probe is throttled within 0.25s of the last one", Conductor.getActiveSubprocessCount() == 1)
    fake_t = 1180.3
    check("pruneStaleSubprocesses reaps finished PID via live kernel probe", Conductor.getActiveSubprocessCount() == 0)

    -- Now start another PID and finish it via isSubProcessDone -> test post-subprocess cooldown
    local pid2 = mock_ffiutil.runInSubProcess(function() end, true)
    running_pids[pid2] = nil
    local is_done = mock_ffiutil.isSubProcessDone(pid2)
    check("isSubProcessDone clears active subprocess count", is_done == true and Conductor.getActiveSubprocessCount() == 0)

    -- Advance clock by 0.5s (< 1.5s cooldown) -> should still wait
    fake_t = 1180.5
    flushTimers(5)
    check("Post-subprocess 1.5s float cooldown holds next idle_bg at 0.5s", bg_ran_during_fork == false)

    -- Advance clock past 1.5s cooldown -> executes!
    fake_t = 1182.1
    flushTimers(10)
    check("Held background task executes after post-subprocess cooldown", bg_ran_during_fork == true)
    os.remove(tmp_mem)
end

-- ----------------------------------------------------
-- Test 7: Double stabilizeBeforeFork Debounce
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    local fake_t = 2000
    Conductor.setClock(function() return fake_t end)
    local tmp_mem = "/tmp/test_conductor_stab.txt"
    local f = io.open(tmp_mem, "w")
    if f then
        f:write("MemTotal: 524288 kB\nMemAvailable: 120000 kB\n")
        f:close()
        Conductor.setMeminfoPath(tmp_mem)
    end

    local first = Conductor.stabilizeBeforeFork("nimbus")
    local second = Conductor.stabilizeBeforeFork("nimbus")
    fake_t = 2003
    local third = Conductor.stabilizeBeforeFork("nimbus")
    check("stabilizeBeforeFork debounces back-to-back calls within 2s", first == true and second == false and third == true)
    os.remove(tmp_mem)
end

-- ----------------------------------------------------
-- Test 8: UIManager:unschedule Return Value & Multi-Schedule Cancellation
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    scheduled_timers = {}

    local fire_count = 0
    local function my_bg_timer()
        fire_count = fire_count + 1
    end

    check("UIManager:unschedule returns false when timer not scheduled", mock_uimanager:unschedule(my_bg_timer) == false)

    mock_uimanager:scheduleIn(10, my_bg_timer)
    mock_uimanager:scheduleIn(20, my_bg_timer)
    local removed = mock_uimanager:unschedule(my_bg_timer)
    flushTimers(20, 30)
    check("UIManager:unschedule returns true and cancels all wrapped instances", removed == true and fire_count == 0)
end

-- ----------------------------------------------------
-- Test 9: Queue Deduplication (dedupe_key) & Stats
-- ----------------------------------------------------
do
    Conductor._resetForTests()
    scheduled_timers = {}
    local tmp_mem = "/tmp/test_conductor_dedupe.txt"
    local f = io.open(tmp_mem, "w")
    if f then
        f:write("MemTotal: 524288 kB\nMemAvailable: 120000 kB\n")
        f:close()
        Conductor.setMeminfoPath(tmp_mem)
    end

    local blocker_done
    Conductor.requestSlot({
        plugin = "storefront",
        task = "blocker",
        priority = "idle_bg",
        run = function(done) blocker_done = done end,
    })

    local inbox_runs = 0
    Conductor.requestSlot({
        plugin = "beeline",
        task = "inbox_poll",
        priority = "idle_bg",
        dedupe_key = "beeline:inbox",
        sync = true,
        run = function() inbox_runs = inbox_runs + 1 end,
    })
    Conductor.requestSlot({
        plugin = "beeline",
        task = "inbox_poll",
        priority = "idle_bg",
        dedupe_key = "beeline:inbox",
        sync = true,
        run = function() inbox_runs = inbox_runs + 1 end,
    })

    blocker_done()
    flushTimers()
    local stats = Conductor.getStats()
    check("dedupe_key coalesces duplicate pending tasks", inbox_runs == 1 and stats.slots_deduplicated == 1)
    check("getStats tracks completed slots", stats.slots_completed == 2)
    os.remove(tmp_mem)
end

-- ----------------------------------------------------
-- Shared helpers: call scheduleIn from fake source files
-- ----------------------------------------------------
local compile = loadstring or load

-- Calls ui:scheduleIn directly from a plugin file
local plugin_schedule = assert(compile([[
    local ui, delay, action, arg = ...
    ui:scheduleIn(delay, action, arg)
    return true
]], "@/x/plugins/xray.koplugin/main.lua"))

local function writeMeminfo(path, content)
    local f = assert(io.open(path, "w"))
    f:write(content)
    f:close()
    Conductor.setMeminfoPath(path)
end

local HEALTHY_MEM = "MemTotal: 524288 kB\nMemAvailable: 120000 kB\n"
local CRITICAL_MEM = "MemTotal: 247852 kB\nMemFree: 15360 kB\nBuffers: 0 kB\nCached: 0 kB\n"
-- Below the 45MB soft floor, above the 28MB critical one
local TIGHT_MEM = "MemTotal: 247852 kB\nMemFree: 35840 kB\nBuffers: 0 kB\nCached: 0 kB\n"

-- Fires the most recently scheduled UIManager timer
local function fireLastTimer()
    local entry = table.remove(scheduled_timers)
    entry.action()
end

local function resetScenario(meminfo)
    Conductor._resetForTests()
    scheduled_timers = {}
    mock_uimanager._window_stack = {}
    local path = "/tmp/test_conductor_scenario.txt"
    writeMeminfo(path, meminfo or HEALTHY_MEM)
    return path
end

-- Only heavy timers are ever held; this teaches the conductor that fn's timer starts a child process
local Profiles = require("storefront_timer_profiles")
local function markHeavy(fn)
    Profiles.record(Conductor.timerKey(fn), 0, 0, true)
    return fn
end

-- ----------------------------------------------------
-- Test 10: Only the direct caller owns a timer
-- ----------------------------------------------------
do
    local path = resetScenario()
    local core_schedule = assert(compile([[
        local ui, action = ...
        ui:scheduleIn(3, action)
        return true
    ]], "@/x/frontend/ui/widget/notification.lua"))
    local plugin_shows_widget = assert(compile([[
        local core, ui, action = ...
        core(ui, action)
        return true
    ]], "@/x/plugins/xray.koplugin/main.lua"))
    local plugin_pcall = assert(compile([[
        local ui, action = ...
        pcall(ui.scheduleIn, ui, 3, action)
        return true
    ]], "@/x/plugins/xray.koplugin/main.lua"))

    local function close_notification() end
    plugin_shows_widget(core_schedule, mock_uimanager, close_notification)
    check("Core timer created inside a plugin stack passes through", scheduled_timers[#scheduled_timers].action == close_notification)

    local function plugin_timer() end
    plugin_schedule(mock_uimanager, 3, plugin_timer)
    check("Direct plugin timer is intercepted", scheduled_timers[#scheduled_timers].action ~= plugin_timer)

    plugin_pcall(mock_uimanager, plugin_timer)
    check("Plugin timer scheduled through pcall is still attributed", scheduled_timers[#scheduled_timers].action ~= plugin_timer)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 11: Timers held under memory pressure survive suspend
-- ----------------------------------------------------
do
    local path = resetScenario(TIGHT_MEM)
    local blocker_cancelled = false
    Conductor.requestSlot({
        plugin = "backup",
        priority = "idle_bg",
        run = function() end,
        cancel = function() blocker_cancelled = true end,
    })

    local ran_before, ran_during = 0, 0
    plugin_schedule(mock_uimanager, 3, markHeavy(function() ran_before = ran_before + 1 end))
    fireLastTimer()
    check("Plugin timer is serialized behind the active slot", ran_before == 0 and Conductor.getMemoryStatus().queue_depth == 1)

    plugin_schedule(mock_uimanager, 3, markHeavy(function() ran_during = ran_during + 1 end))
    local late_timer = table.remove(scheduled_timers)
    Conductor.onSuspend()
    late_timer.action()
    flushTimers()
    check("Suspend cancels the active idle task", blocker_cancelled == true)
    check("Suspend keeps intercepted timers queued", Conductor.getMemoryStatus().queue_depth == 2 and ran_before == 0 and ran_during == 0)
    check("Suspend does not reject intercepted timers", Conductor.getStats().slots_rejected_suspended == 0)

    Conductor.onResume()
    flushTimers()
    check("Intercepted timers run after resume", ran_before == 1 and ran_during == 1)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 12: Low memory defers intercepted timers instead of dropping them
-- ----------------------------------------------------
do
    local path = resetScenario(CRITICAL_MEM)
    local fake_t = 3000
    Conductor.setClock(function() return fake_t end)

    local runs = 0
    plugin_schedule(mock_uimanager, 3, markHeavy(function() runs = runs + 1 end))
    fireLastTimer()
    check("Critical memory defers an intercepted timer", runs == 0 and Conductor.getStats().slots_deferred_low_mem == 1)

    local other_ran = false
    Conductor.requestSlot({
        plugin = "sink",
        priority = "interactive_bg",
        min_free_kb = 0,
        sync = true,
        run = function() other_ran = true end,
    })
    check("A deferred timer does not block other work", other_ran == true)
    check("Backoff holds the deferred timer until time passes", runs == 0 and Conductor.getStats().slots_deferred_low_mem == 1)

    for _ = 1, 10 do
        if runs > 0 then break end
        fake_t = fake_t + 10
        flushTimers(1)
    end
    local stats = Conductor.getStats()
    check("Deferred timer runs after 3 deferrals", runs == 1 and stats.slots_deferred_low_mem == 3)
    check("Deferred timer is never counted as rejected", stats.slots_rejected_low_mem == 0)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 13: Lease expiry cancels the task; manual cancel stays targeted
-- ----------------------------------------------------
do
    local path = resetScenario()
    local fake_t = 4000
    Conductor.setClock(function() return fake_t end)

    local task_cancels, plugin_cancels, late_done = 0, 0, nil
    Conductor.registerPlugin({
        plugin = "sink",
        on_cancel_bg = function() plugin_cancels = plugin_cancels + 1 end,
    })
    Conductor.requestSlot({
        plugin = "sink",
        priority = "idle_bg",
        lease_s = 10,
        run = function(done) late_done = done end,
        cancel = function()
            task_cancels = task_cancels + 1
            late_done() -- re-entrant done() must be harmless
        end,
    })
    fake_t = 4011
    -- The job's cost sampler and the memory watcher are scheduled ahead of the lease timer
    flushTimers(5, 10)
    local stats = Conductor.getStats()
    check("Lease expiry cancels the task and the plugin's background work", task_cancels == 1 and plugin_cancels == 1)
    check("Lease expiry is counted once and not as a completion", stats.lease_expirations == 1 and stats.slots_completed == 0)

    local handle = Conductor.requestSlot({
        plugin = "sink",
        priority = "idle_bg",
        run = function() end,
        cancel = function() task_cancels = task_cancels + 1 end,
    })
    flushTimers(5)
    handle.cancel()
    handle.cancel()
    check("handle.cancel cancels only its own task, once", task_cancels == 2 and plugin_cancels == 1)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 14: Sync tasks create no lease timers
-- ----------------------------------------------------
do
    local path = resetScenario()
    for _, priority in ipairs({ "idle_bg", "foreground" }) do
        Conductor.requestSlot({
            plugin = "sink",
            priority = priority,
            sync = true,
            lease_s = 99,
            run = function() end,
        })
    end
    local lease_timers = 0
    for _, entry in ipairs(scheduled_timers) do
        if entry.delay == 99 then lease_timers = lease_timers + 1 end
    end
    check("Sync tasks schedule no lease timer", lease_timers == 0)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 15: Repeated timer keeps the latest arguments
-- ----------------------------------------------------
do
    local path = resetScenario(TIGHT_MEM)
    local blocker_done
    Conductor.requestSlot({
        plugin = "backup",
        priority = "idle_bg",
        run = function(done) blocker_done = done end,
    })
    local seen = {}
    local function record(value) table.insert(seen, value) end
    markHeavy(record)
    plugin_schedule(mock_uimanager, 3, record, "old")
    fireLastTimer()
    plugin_schedule(mock_uimanager, 3, record, "new")
    fireLastTimer()
    blocker_done()
    flushTimers()
    check("Deduplicated timer runs once with the latest arguments", #seen == 1 and seen[1] == "new")
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 16: Threshold caching, single reclaim, window token matching
-- ----------------------------------------------------
do
    local path = resetScenario()
    local utils = require("storefront_utils")
    local orig_isLow = utils.isLowMemoryDevice
    local probes = 0
    utils.isLowMemoryDevice = function(...)
        probes = probes + 1
        return orig_isLow(...)
    end
    Conductor.getThresholds()
    Conductor.getThresholds()
    Conductor.getThresholds()
    check("getThresholds classifies the device once", probes == 1)
    Conductor.setMeminfoPath(path)
    Conductor.getThresholds()
    check("setMeminfoPath invalidates the threshold cache", probes == 2)
    utils.isLowMemoryDevice = orig_isLow

    local orig_cache = package.loaded["storefront_cache"]
    local purges = 0
    local function purge() purges = purges + 1 end
    package.loaded["storefront_cache"] = { purgeMem = purge }
    Conductor.reclaimMemory("soft", nil, true)
    check("Built-in profile covers an unregistered plugin", purges == 1)
    Conductor.registerPlugin({ plugin = "storefront", on_reclaim = purge })
    Conductor.reclaimMemory("soft", nil, true)
    check("Registered plugin is reclaimed only once", purges == 2)
    package.loaded["storefront_cache"] = orig_cache

    mock_uimanager._window_stack = { { widget = { name = "kitchensink_dialog" } } }
    check("Foreground check ignores a partial-word window name", Conductor.isPluginInForeground("sink") == false)
    mock_uimanager._window_stack = { { widget = { name = "sink_dialog" } } }
    check("Foreground check matches a whole token", Conductor.isPluginInForeground("sink") == true)
    mock_uimanager._window_stack = {}
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 17: KOReader's bundled plugins are never intercepted
-- ----------------------------------------------------
do
    local path = resetScenario()
    local body = [[
        local ui, action = ...
        ui:scheduleIn(3, action)
        return true
    ]]
    local function isPassedThrough(plugin_dir)
        local schedule = assert(compile(body, "@plugins/" .. plugin_dir .. "/main.lua"))
        local function timer() end
        schedule(mock_uimanager, timer)
        return scheduled_timers[#scheduled_timers].action == timer
    end
    check("autosuspend timer passes through", isPassedThrough("autosuspend.koplugin"))
    check("autoturn timer passes through", isPassedThrough("autoturn.koplugin"))
    check("kosync timer passes through", isPassedThrough("kosync.koplugin"))
    check("Third-party plugin timer is still intercepted", not isPassedThrough("xray.koplugin"))
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 18: Timers only wait when memory is tight, and never pay the cooldown
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 5000
    Conductor.setClock(function() return fake_t end)
    Conductor.setCooldown(1.5)

    local blocker_done
    Conductor.requestSlot({
        plugin = "backup",
        priority = "idle_bg",
        run = function(done) blocker_done = done end,
    })

    local ran = 0
    plugin_schedule(mock_uimanager, 3, function() ran = ran + 1 end)
    fireLastTimer()
    check("Cheap timer runs at once despite an active background task", ran == 1)
    check("Pass-through is counted", Conductor.getStats().timers_passed_through == 1)

    writeMeminfo(path, TIGHT_MEM)
    local cheap = 0
    plugin_schedule(mock_uimanager, 3, function() cheap = cheap + 1 end)
    fireLastTimer()
    check("Cheap timer still runs at once when memory is tight", cheap == 1)

    local a, b = 0, 0
    plugin_schedule(mock_uimanager, 3, markHeavy(function() a = a + 1 end))
    fireLastTimer()
    plugin_schedule(mock_uimanager, 3, markHeavy(function() b = b + 1 end))
    fireLastTimer()
    check("Heavy timers wait behind the active task", a == 0 and b == 0)

    blocker_done()
    -- The clock does not move, so a 1.5s cooldown between them would block the second one
    flushTimers(20, 2)
    check("Held timers run back to back with no cooldown", a == 1 and b == 1)
    check("Explicit background work still gets the cooldown", Conductor.getMemoryStatus().queue_depth == 0)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 19: A timer that starts a child process is learned as heavy and then waits
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 6000
    Conductor.setClock(function() return fake_t end)

    local runs = 0
    local function syncWithChild()
        runs = runs + 1
        mock_ffiutil.runInSubProcess(function() end, true)
    end
    local key = Conductor.timerKey(syncWithChild)
    check("Timer key names the file and line", type(key) == "string" and key:find("storefront_conductor_test%.lua:%d+$") ~= nil)

    plugin_schedule(mock_uimanager, 3, syncWithChild)
    fireLastTimer()
    local first_pid = next_pid
    check("Unknown timer runs on its first firing", runs == 1)
    check("Timer that forked is learned as heavy", Profiles.isHeavy(key) and Profiles.get(key).forked == true)

    -- Another plugin's child process is still running: the heavy timer now waits
    plugin_schedule(mock_uimanager, 3, syncWithChild)
    fireLastTimer()
    check("Heavy timer waits while another child process runs", runs == 1 and Conductor.getStats().timers_held_heavy == 1)

    running_pids[first_pid] = nil
    mock_ffiutil.isSubProcessDone(first_pid)
    flushTimers()
    check("Heavy timer runs once the child process finishes", runs == 2)
    running_pids[next_pid] = nil
    mock_ffiutil.isSubProcessDone(next_pid)

    local cheap_runs = 0
    local function cheapPoll() cheap_runs = cheap_runs + 1 end
    mock_ffiutil.runInSubProcess(function() end, true)
    plugin_schedule(mock_uimanager, 3, cheapPoll)
    fireLastTimer()
    check("Cheap timer is never held, even with a child process running", cheap_runs == 1)
    running_pids[next_pid] = nil
    mock_ffiutil.isSubProcessDone(next_pid)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 20: Slow or memory-hungry timers are learned as heavy, and demoted again
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 7000
    Conductor.setClock(function() return fake_t end)

    local keep
    local allocate = true
    local function buildIndex()
        if allocate then
            local big = {}
            for i = 1, 60000 do big[i] = { i, i } end
            keep = big
        else
            keep = nil
        end
    end
    collectgarbage("collect")
    plugin_schedule(mock_uimanager, 3, buildIndex)
    fireLastTimer()
    local key = Conductor.timerKey(buildIndex)
    local p = Profiles.get(key)
    check("Timer that grows the heap by more than 2 MB is heavy", p and p.heavy and p.heap >= Profiles.HEAVY_HEAP_KB)

    allocate = false
    for _ = 1, 10 do
        plugin_schedule(mock_uimanager, 3, buildIndex)
        fireLastTimer()
    end
    check("Heavy timer goes back to cheap after repeated cheap runs", not Profiles.isHeavy(key))

    local function slowRender() fake_t = fake_t + 0.35 end
    plugin_schedule(mock_uimanager, 3, slowRender)
    fireLastTimer()
    check("Timer that runs longer than 200 ms is heavy", Profiles.isHeavy(Conductor.timerKey(slowRender)))
    check("Measured timers are counted", Conductor.getStats().timers_measured >= 12)
    keep = nil
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 21: A heavy timer waits for the user to pause
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 8000
    Conductor.setClock(function() return fake_t end)
    local runs = 0
    local heavy = markHeavy(function() runs = runs + 1 end)

    Conductor.noteUserInput()
    fake_t = fake_t + 0.5
    plugin_schedule(mock_uimanager, 3, heavy)
    fireLastTimer()
    flushTimers()
    check("Heavy timer waits while the user is interacting", runs == 0)
    fake_t = fake_t + 2
    flushTimers()
    check("Heavy timer runs once the user pauses", runs == 1)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 22: A held timer never waits longer than 30 seconds
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    Conductor.requestSlot({
        plugin = "backup",
        priority = "idle_bg",
        lease_s = 999,
        run = function() end, -- never calls done: the lane stays busy
    })
    local runs = 0
    plugin_schedule(mock_uimanager, 3, markHeavy(function() runs = runs + 1 end))
    fireLastTimer()
    flushTimers(50, 5)
    check("Heavy timer waits behind a long background job", runs == 0)
    flushTimers(50, 30)
    check("Held timer runs when its 30 s deadline passes", runs == 1 and Conductor.getStats().timers_hold_expired == 1)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 23: Learned profiles are saved, loaded and bounded
-- ----------------------------------------------------
do
    Profiles.reset()
    local file = "/tmp/test_conductor_profiles.json"
    os.remove(file)
    check("Nothing to save before anything is learned", Profiles.save(file) == false)
    Profiles.record("plugin.koplugin/sync.lua:10", 0.01, 0, true)
    Profiles.record("plugin.koplugin/clock.lua:5", 0.001, 1, false)
    check("Profiles save once a timer becomes heavy", Profiles.save(file) == true)
    check("Unchanged profiles are not written again", Profiles.save(file) == false)
    Profiles.reset()
    check("Saved heavy timers load in the next session", Profiles.load(file) == 1 and Profiles.isHeavy("plugin.koplugin/sync.lua:10"))
    check("Cheap timers are not saved", Profiles.get("plugin.koplugin/clock.lua:5") == nil)

    Profiles.reset()
    for i = 1, Profiles.MAX_ENTRIES + 25 do Profiles.record("k" .. i .. ".lua:1", 0, 0, false) end
    local total = Profiles.count()
    check("Profile store never grows past its limit", total == Profiles.MAX_ENTRIES)
    check("Oldest timers are dropped first", Profiles.get("k1.lua:1") == nil and Profiles.get("k" .. (Profiles.MAX_ENTRIES + 25) .. ".lua:1") ~= nil)
    os.remove(file)
end

-- ----------------------------------------------------
-- Test 24: Crash report writes only on changes, rate-limited, and detects an abnormal end
-- ----------------------------------------------------
do
    local CrashReport = require("storefront_crash_report")
    local json = require("json")
    local file = "/tmp/test_conductor_session.json"
    os.remove(file)
    local clock_t = 100
    local scheduled = {}
    local opts = {
        clock = function() return clock_t end,
        schedule = function(delay, fn) scheduled[#scheduled + 1] = fn end,
    }

    CrashReport.reset()
    check("First session has no previous report", CrashReport.start(file, opts) == nil)
    check("Session start writes once", CrashReport.getWriteCount() == 1)

    CrashReport.update({ jobs = { "xray:unit_scan_auto" }, children = { "storefront" }, level = "soft", avail_kb = 40000 })
    check("A change within 5 s waits for a trailing write", CrashReport.getWriteCount() == 1 and #scheduled == 1)
    CrashReport.update({ jobs = { "xray:unit_scan_auto" }, children = { "storefront", "xray" }, level = "soft" })
    check("Further changes share the pending write", #scheduled == 1)
    scheduled[1]()
    check("Trailing write happens", CrashReport.getWriteCount() == 2)
    clock_t = clock_t + 10
    CrashReport.update({ jobs = { "xray:unit_scan_auto" }, children = { "storefront", "xray" }, level = "soft", avail_kb = 39000 })
    check("Unchanged state is not written", CrashReport.getWriteCount() == 2)

    local saved = json.decode(io.open(file):read("*a"))
    check("Report file is small", #json.encode(saved) < 1024)

    -- KOReader is killed here: no markClean. The next start sees it.
    CrashReport.reset()
    local previous = CrashReport.start(file, opts)
    -- Free memory alone never causes a write, so the file holds the figure from the last write
    check("Abnormal end is reported", previous ~= nil and previous.level == "soft" and previous.avail_kb == 40000)
    check("Report lists jobs and child processes", previous and previous.jobs[1] == "xray:unit_scan_auto" and #previous.children == 2)
    check("Report is noteworthy", CrashReport.isNoteworthy(previous))

    CrashReport.markClean()
    CrashReport.update({ level = "critical" })
    local writes = CrashReport.getWriteCount()
    CrashReport.reset()
    check("Clean exit leaves no report", CrashReport.start(file, opts) == nil)
    check("Nothing is written while the session is marked clean", writes == 2)
    check("A calm abnormal end is not noteworthy", not CrashReport.isNoteworthy({ level = "ok", jobs = {}, children = {} }))
    CrashReport.reset()
    os.remove(file)
end

-- ----------------------------------------------------
-- Test 25: The conductor feeds the report and surfaces the previous session once
-- ----------------------------------------------------
do
    local json = require("json")
    local settings_dir = require("datastorage"):getSettingsDir()
    os.execute("mkdir -p " .. settings_dir)
    local state_file = settings_dir .. "/storefront_session_state.json"
    local f = assert(io.open(state_file, "w"))
    f:write(json.encode({ clean = false, level = "critical", avail_kb = 20480, jobs = { "xray:unit_scan_auto" }, children = { "storefront" } }))
    f:close()

    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 9000
    Conductor.setClock(function() return fake_t end)
    Conductor.startSession()
    local report = Conductor.takePreviousSessionReport()
    check("Previous abnormal session is surfaced", report ~= nil and report.level == "critical" and report.jobs[1] == "xray:unit_scan_auto")
    check("It is surfaced only once", Conductor.takePreviousSessionReport() == nil)

    local done_fn
    Conductor.requestSlot({ plugin = "backup", task = "nightly_backup", priority = "idle_bg", run = function(done) done_fn = done end })
    fake_t = fake_t + 6
    flushTimers(50, 10)
    local state = json.decode(io.open(state_file):read("*a"))
    check("Running background job is in the session file", state.clean == false and state.jobs[1] == "backup:nightly_backup")
    done_fn()
    Conductor.saveSessionState(true)
    state = json.decode(io.open(state_file):read("*a"))
    check("Clean exit marks the session clean", state.clean == true)
    os.remove(state_file)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 26: Timer interception can be turned off while the queue keeps working
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local blocker_done
    Conductor.requestSlot({ plugin = "backup", priority = "idle_bg", run = function(done) blocker_done = done end })

    local runs = 0
    local heavy = markHeavy(function() runs = runs + 1 end)
    plugin_schedule(mock_uimanager, 3, heavy)
    local wrapped = scheduled_timers[#scheduled_timers].action
    check("Timers are intercepted by default", Conductor.isTimerInterceptionEnabled() and wrapped ~= heavy)

    Conductor.setTimerInterception(false)
    fireLastTimer()
    check("A timer wrapped before switching off runs straight away", runs == 1)
    plugin_schedule(mock_uimanager, 3, heavy)
    check("New timers are no longer wrapped", scheduled_timers[#scheduled_timers].action == heavy)

    local queued_ran = false
    Conductor.requestSlot({ plugin = "sink", priority = "idle_bg", sync = true, run = function() queued_ran = true end })
    check("The requestSlot queue still serializes work", queued_ran == false)
    blocker_done()
    flushTimers()
    check("Queued work runs after the active job", queued_ran == true)
    Conductor.setTimerInterception(true)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 27: Reclaim tells each plugin once and skips the plugin it runs for
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local calls = { xray = 0, nimbus = 0, plain = 0 }
    -- X-Ray listens both ways: registerPlugin's on_reclaim and an onMemoryReclaim method
    Conductor.registerPlugin({ plugin = "xray", on_reclaim = function() calls.xray = calls.xray + 1 end })
    local reader = {
        { path = "/x/plugins/xray.koplugin", onMemoryReclaim = function() calls.xray = calls.xray + 1 end },
        { path = "/x/plugins/nimbus.koplugin", onMemoryReclaim = function() calls.nimbus = calls.nimbus + 1 end },
        { onMemoryReclaim = function() calls.plain = calls.plain + 1 end },
    }
    mock_uimanager._window_stack = { { widget = reader } }

    local res = Conductor.reclaimMemory("soft", nil, true)
    check("A plugin listening two ways is told once", calls.xray == 1)
    check("Method-only plugins and plain widgets are told", calls.nimbus == 1 and calls.plain == 1)
    check("Reclaim reports how many plugins it told", res.plugins_notified == 2)
    check("Reclaim reports heap freed", type(res.heap_freed_kb) == "number" and res.heap_freed_kb >= 0)

    Conductor.reclaimMemory("soft", "nimbus", true)
    check("The plugin a reclaim runs for is not told to drop its caches", calls.nimbus == 1 and calls.xray == 2)
    mock_uimanager._window_stack = {}
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 28: API compatibility and safety
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    check("API_VERSION is exposed for feature detection", Conductor.API_VERSION == 3)

    -- Not a tail call, so the plugin's frame stays on the stack
    local from_plugin = assert(compile([[
        local C = ...
        local id = C.identifyCallerPlugin(10)
        return id
    ]], "@/x/plugins/nimbus.koplugin/main.lua"))
    check("identifyCallerPlugin still accepts the old numeric argument", from_plugin(Conductor) == "nimbus")

    Conductor.setEnabled(false)
    local ok = pcall(Conductor.requestSlot, { plugin = "sink", run = function() error("boom") end })
    check("A failing task does not crash the caller when the Conductor is disabled", ok)
    Conductor.setEnabled(true)

    check("Old switch names still work", Conductor.setTimerInterception == Conductor.setManageOtherPlugins
        and Conductor.isTimerInterceptionEnabled == Conductor.isManagingOtherPlugins)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 29: Forks are credited to the running job; the switch skips the pre-fork GC for other plugins
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 10000
    Conductor.setClock(function() return fake_t end)

    local job_done
    Conductor.requestSlot({ plugin = "beeline", task = "inbox", priority = "idle_bg", lease_s = 10,
        run = function(done) job_done = done end })
    -- The fork happens from code whose stack does not show the plugin (e.g. a network reply):
    -- a core-path chunk run in its own coroutine, so no plugin frame is on the stack
    local fork_from_core = assert(compile([[
        local ffiutil = ...
        local pid = ffiutil.runInSubProcess(function() end, true)
        return pid
    ]], "@/x/frontend/ui/network/reply.lua"))
    local pid = coroutine.wrap(fork_from_core)(mock_ffiutil)
    check("A fork during a job is credited to that job's plugin", Conductor.hasActiveSubprocessForPlugin("beeline"))
    fake_t = fake_t + 11
    flushTimers(5, 10)
    check("The job's lease extends while its child process runs", Conductor.getStats().lease_expirations == 0)
    running_pids[pid] = nil
    mock_ffiutil.isSubProcessDone(pid)
    job_done()

    local stabilized = 0
    local orig_stabilize = Conductor.stabilizeBeforeFork
    Conductor.stabilizeBeforeFork = function(...) stabilized = stabilized + 1; return orig_stabilize(...) end
    local fork_from_plugin = assert(compile([[
        local ffiutil = ...
        local pid = ffiutil.runInSubProcess(function() end, true)
        return pid
    ]], "@/x/plugins/glimpse.koplugin/main.lua"))
    local pid2 = fork_from_plugin(mock_ffiutil)
    check("Other plugins' forks get the pre-fork GC while managed", stabilized == 1)
    Conductor.setManageOtherPlugins(false)
    local pid3 = fork_from_plugin(mock_ffiutil)
    check("Turning management off skips the pre-fork GC for other plugins", stabilized == 1)
    check("Child processes are still tracked with management off", Conductor.getActiveSubprocessCount() == 2)
    Conductor.setManageOtherPlugins(true)
    Conductor.stabilizeBeforeFork = orig_stabilize
    for _, p in ipairs({ pid2, pid3 }) do running_pids[p] = nil; mock_ffiutil.isSubProcessDone(p) end
    os.remove(path)
end

-- Kindle-sized meminfo with a chosen amount free (low-memory device: soft 45 MB, critical 28 MB)
local function kindleMem(free_mb)
    return string.format("MemTotal: 247852 kB\nMemFree: %d kB\nBuffers: 0 kB\nCached: 0 kB\n", free_mb * 1024)
end

-- ----------------------------------------------------
-- Test 30: A job's memory cost is its own child memory, not the system-wide drop
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(120))
    local fake_t = 11000
    Conductor.setClock(function() return fake_t end)
    local function writeStatm(pid, resident_pages, shared_pages)
        os.execute("mkdir -p " .. FAKE_PROC .. "/" .. pid)
        local f = assert(io.open(FAKE_PROC .. "/" .. pid .. "/statm", "w"))
        f:write(string.format("100000 %d %d 10 0 5 0\n", resident_pages, shared_pages)); f:close()
    end

    local finish, child
    writeStatm(next_pid + 1, 11000, 2000) -- the child's size right after fork: 36000 KB, shared with KOReader
    local fork_in_job = assert(compile([[
        local ffiutil = ...
        local pid = ffiutil.runInSubProcess(function() end, true)
        return pid
    ]], "@/x/plugins/storefront.koplugin/main.lua"))
    Conductor.requestSlot({ plugin = "storefront", task = "catalog_sync", priority = "idle_bg",
        run = function(done) finish = done; child = fork_in_job(mock_ffiutil) end })
    writeStatm(child, 15000, 2000) -- grows to 13000 private pages (52000 KB): 16000 KB added
    writeMeminfo(path, kindleMem(40)) -- unrelated memory use meanwhile (above the critical floor): must not count
    fake_t = fake_t + 1.5
    flushTimers(10, 2)
    running_pids[child] = nil; mock_ffiutil.isSubProcessDone(child)
    finish()
    local cost = Profiles.jobCost("storefront:catalog_sync")
    check("Job cost is the child's growth since fork, ignoring unrelated drops", cost and cost >= 16000 and cost < 17000)

    Profiles.recordJobCost("storefront:catalog_sync", 10 * 1024)
    check("One smaller run only lets the learned cost decay slowly", Profiles.jobCost("storefront:catalog_sync") >= 13000)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 31: A job waits until there is room for its learned cost
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(60)) -- above the 45 MB soft floor
    local fake_t = 12000
    Conductor.setClock(function() return fake_t end)
    Profiles.recordJobCost("storefront:catalog_sync", 50 * 1024) -- needs 28 + 50 = 78 MB

    local ran, rejected = false, nil
    Conductor.requestSlot({ plugin = "storefront", task = "catalog_sync", priority = "idle_bg", sync = true,
        run = function() ran = true end, on_rejected = function(r) rejected = r end })
    check("A job does not start without room for its learned cost", not ran and Conductor.getStats().slots_deferred_cost == 1)

    writeMeminfo(path, kindleMem(120))
    fake_t = fake_t + 3
    flushTimers(20, 5)
    check("The job starts once there is room", ran and rejected == nil)

    -- Never enough room: an idle job is skipped after its waits, like a low-memory rejection
    local path2 = resetScenario(kindleMem(60))
    Conductor.setClock(function() return fake_t end)
    Profiles.recordJobCost("xray:scan", 50 * 1024)
    local scan_ran, scan_rejected = false, nil
    Conductor.requestSlot({ plugin = "xray", task = "scan", priority = "idle_bg", sync = true,
        run = function() scan_ran = true end, on_rejected = function(r) scan_rejected = r end })
    for _ = 1, 10 do
        fake_t = fake_t + 20
        flushTimers(5, 20)
    end
    check("An idle job with no room after 4 waits is skipped", not scan_ran and scan_rejected == "low_memory"
        and Conductor.getStats().slots_deferred_cost == 4)

    -- Interactive work still runs after its waits
    local path3 = resetScenario(kindleMem(60))
    Conductor.setClock(function() return fake_t end)
    Profiles.recordJobCost("sink:push", 50 * 1024)
    local push_ran = false
    Conductor.requestSlot({ plugin = "sink", task = "push", priority = "interactive_bg", sync = true,
        run = function() push_ran = true end })
    for _ = 1, 10 do
        fake_t = fake_t + 20
        flushTimers(5, 20)
    end
    check("Interactive work runs anyway after its waits", push_ran)
    os.remove(path); os.remove(path2); os.remove(path3)
end

-- ----------------------------------------------------
-- Test 32: The memory watcher stops a background job when the user needs the memory
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(120))
    local fake_t = 13000
    Conductor.setClock(function() return fake_t end)
    local cancelled, rejected, plugin_cancel = false, nil, 0
    Conductor.registerPlugin({ plugin = "nimbus", on_cancel_bg = function() plugin_cancel = plugin_cancel + 1 end })
    Conductor.requestSlot({ plugin = "nimbus", task = "sync", priority = "idle_bg",
        run = function() end, cancel = function() cancelled = true end,
        on_rejected = function(r) rejected = r end })

    writeMeminfo(path, kindleMem(35)) -- below soft: caches are reclaimed, the job keeps running
    fake_t = fake_t + 1.1
    flushTimers(3, 1)
    check("Below the soft floor the watcher reclaims but lets the job run", not cancelled and Conductor.getStats().reclaims_soft >= 1)

    writeMeminfo(path, kindleMem(20)) -- the user opened something heavy: below critical
    fake_t = fake_t + 11
    flushTimers(3, 1)
    check("Below the critical floor the running job is stopped", cancelled and plugin_cancel == 1 and rejected == "low_memory")
    check("The stop is counted", Conductor.getStats().slots_preempted_low_mem == 1)

    scheduled_timers = {}
    writeMeminfo(path, kindleMem(120))
    flushTimers(5, 2)
    check("The watcher stops once no background work runs", #scheduled_timers == 0)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 33: Child processes are made the out-of-memory killer's first choice
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local function adjOf(pid)
        local f = io.open(FAKE_PROC .. "/" .. pid .. "/oom_score_adj")
        if not f then return nil end
        local v = f:read("*a"); f:close(); return v
    end
    local fork_from = function(plugin)
        local chunk = assert(compile([[
            local ffiutil = ...
            local pid = ffiutil.runInSubProcess(function() end, true)
            return pid
        ]], "@/x/plugins/" .. plugin .. ".koplugin/main.lua"))
        os.execute("mkdir -p " .. FAKE_PROC .. "/" .. (next_pid + 1))
        return chunk(mock_ffiutil)
    end

    local pid1 = fork_from("glimpse")
    check("Another plugin's child is deprioritized while managed", adjOf(pid1) == "800")
    Conductor.setManageOtherPlugins(false)
    local pid2 = fork_from("glimpse")
    check("It is left alone with management off", adjOf(pid2) == nil or adjOf(pid2) == "")
    Conductor.registerPlugin({ plugin = "xray" })
    local pid3 = fork_from("xray")
    check("An API plugin's child is always deprioritized", adjOf(pid3) == "800")
    Conductor.setManageOtherPlugins(true)
    check("Deprioritized children are counted", Conductor.getStats().children_deprioritized == 2)
    for _, p in ipairs({ pid1, pid2, pid3 }) do running_pids[p] = nil; mock_ffiutil.isSubProcessDone(p) end
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 34: User input triggers a cheap memory check, at most every 5 s
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(35)) -- below the soft floor, nothing in the background
    local fake_t = 14000
    Conductor.setClock(function() return fake_t end)
    Conductor.noteUserInput()
    check("A tap with low memory reclaims caches", Conductor.getStats().reclaims_soft == 1)
    fake_t = fake_t + 2
    Conductor.noteUserInput()
    check("Taps within 5 s do not check again", Conductor.getStats().input_memory_checks == 1)
    fake_t = fake_t + 10
    Conductor.noteUserInput()
    check("A later tap checks again", Conductor.getStats().input_memory_checks == 2)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 35: Learned job costs are saved and loaded with the timer profiles
-- ----------------------------------------------------
do
    Profiles.reset()
    local file = "/tmp/test_conductor_job_costs.json"
    os.remove(file)
    Profiles.recordJobCost("storefront:catalog_sync", 40000)
    check("A new job cost makes the profiles worth saving", Profiles.save(file) == true)
    Profiles.reset()
    Profiles.load(file)
    check("Job costs load in the next session", Profiles.jobCost("storefront:catalog_sync") == 40000)
    os.remove(file)
end

-- ----------------------------------------------------
-- Test 36: No garbage collection while a child process shares KOReader's pages
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local gc_calls = {}
    local real_gc = collectgarbage
    _G.collectgarbage = function(opt, ...)
        if opt == "collect" or opt == "step" then gc_calls[#gc_calls + 1] = opt end
        return real_gc(opt, ...)
    end

    Conductor.reclaimMemory("critical", nil, true)
    check("With no child, a critical reclaim collects garbage", #gc_calls == 1 and gc_calls[1] == "collect")

    local pid = mock_ffiutil.runInSubProcess(function() end, true) -- its own pre-fork GC counts once
    gc_calls = {}
    Conductor.reclaimMemory("critical", nil, true)
    check("With a child alive, reclaim frees caches but skips the collection", #gc_calls == 0)
    Conductor.stabilizeBeforeFork("xray", true)
    check("The pre-fork collection is skipped while another child is alive", #gc_calls == 0)
    check("Skipped collections are counted", Conductor.getStats().gc_skipped_for_child == 2)

    _G.collectgarbage = real_gc
    running_pids[pid] = nil
    mock_ffiutil.isSubProcessDone(pid)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 37: A timer that starts children waits for its own plugin's running child
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local fake_t = 15000
    Conductor.setClock(function() return fake_t end)
    local plugin_chunk = assert(compile([[
        local ffiutil, ui, timer_body = ...
        local function startJob()
            timer_body()
            ffiutil.runInSubProcess(function() end, true)
        end
        ui:scheduleIn(3, startJob)
        return startJob
    ]], "@/x/plugins/heavyfork.koplugin/main.lua"))
    local starts = 0
    local job = plugin_chunk(mock_ffiutil, mock_uimanager, function() starts = starts + 1 end)
    fireLastTimer() -- first run: learned as a timer that starts children
    local first_pid = next_pid
    check("The forking timer is learned", Profiles.startsChildren(Conductor.timerKey(job)))

    plugin_chunk(mock_ffiutil, mock_uimanager, function() starts = starts + 1 end)
    -- the chunk defines a new closure each call; same file and line, so the same key
    fireLastTimer()
    check("It waits while its own plugin's child is still running", starts == 1)
    running_pids[first_pid] = nil
    mock_ffiutil.isSubProcessDone(first_pid)
    flushTimers()
    check("It runs once that child has finished", starts == 2)
    running_pids[next_pid] = nil
    mock_ffiutil.isSubProcessDone(next_pid)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 38: A skipped job's learned cost shrinks, so it is not skipped forever
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(60)) -- 60 MB free; needs 28 + 50
    local fake_t = 16000
    Conductor.setClock(function() return fake_t end)
    Profiles.recordJobCost("nimbus:catalog_sync", 50 * 1024)
    local ran = false
    for _ = 1, 8 do -- each attempt: 4 waits, then a skip that shrinks the cost by 30 %
        Conductor.requestSlot({ plugin = "nimbus", task = "catalog_sync", priority = "idle_bg", sync = true,
            run = function() ran = true end })
        for _ = 1, 6 do fake_t = fake_t + 20; flushTimers(5, 20) end
        if ran then break end
    end
    local cost = Profiles.jobCost("nimbus:catalog_sync")
    check("After repeated skips the job eventually runs", ran == true)
    check("The learned cost came down below the free memory", cost < 32 * 1024)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 39: Interactive jobs wait only twice for room
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(60))
    local fake_t = 17000
    Conductor.setClock(function() return fake_t end)
    Profiles.recordJobCost("nimbus:fetch_covers", 50 * 1024)
    local ran = false
    Conductor.requestSlot({ plugin = "nimbus", task = "fetch_covers", priority = "interactive_bg", sync = true,
        run = function() ran = true end })
    for _ = 1, 4 do fake_t = fake_t + 20; flushTimers(5, 20) end
    check("An interactive job runs after two waits", ran and Conductor.getStats().slots_deferred_cost == 2)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 40: cancel and on_cancel_bg are told why the job was stopped
-- ----------------------------------------------------
do
    local path = resetScenario(kindleMem(120))
    local fake_t = 18000
    Conductor.setClock(function() return fake_t end)
    local cancel_reasons, plugin_reasons = {}, {}
    Conductor.registerPlugin({ plugin = "beeline", on_cancel_bg = function(r) plugin_reasons[#plugin_reasons + 1] = r end })
    local function startJob(extra)
        local opts = { plugin = "beeline", task = "inbox_sync", priority = "idle_bg", lease_s = 10,
            run = function() end, cancel = function(r) cancel_reasons[#cancel_reasons + 1] = r end }
        for k, v in pairs(extra or {}) do opts[k] = v end
        return Conductor.requestSlot(opts)
    end

    startJob()
    fake_t = fake_t + 11
    flushTimers(5, 10)
    check("Lease expiry says lease_expired", cancel_reasons[1] == "lease_expired" and plugin_reasons[1] == "lease_expired")

    startJob()
    writeMeminfo(path, kindleMem(20))
    fake_t = fake_t + 11
    flushTimers(5, 20)
    check("The memory watcher says low_memory", cancel_reasons[2] == "low_memory" and plugin_reasons[2] == "low_memory")

    writeMeminfo(path, kindleMem(120))
    fake_t = fake_t + 5
    flushTimers(5, 20)
    startJob()
    Conductor.onSuspend()
    check("Suspend says suspend", cancel_reasons[3] == "suspend" and plugin_reasons[3] == "suspend")
    Conductor.onResume()

    local handle = startJob({ lease_s = 100 })
    handle.cancel()
    check("handle.cancel says cancelled and skips on_cancel_bg", cancel_reasons[4] == "cancelled" and #plugin_reasons == 3)
    os.remove(path)
end

-- ----------------------------------------------------
-- Test 41: A child started inside a job is not credited to the timer that submitted the job
-- ----------------------------------------------------
do
    local path = resetScenario(HEALTHY_MEM)
    local timer_chunk = assert(compile([[
        local ui, C, ffiutil = ...
        local function submitScan()
            C.requestSlot({ plugin = "xray", task = "unit_scan_auto", priority = "idle_bg", sync = true,
                run = function() ffiutil.runInSubProcess(function() end, true) end })
        end
        ui:scheduleIn(3, submitScan)
        return submitScan
    ]], "@/x/plugins/xray.koplugin/main.lua"))
    local submit = timer_chunk(mock_uimanager, Conductor, mock_ffiutil)
    fireLastTimer()
    local key = Conductor.timerKey(submit)
    check("The job's child is not credited to the submitting timer", not Profiles.startsChildren(key))
    running_pids[next_pid] = nil; mock_ffiutil.isSubProcessDone(next_pid)
    os.remove(path)
end

os.execute("rm -rf " .. FAKE_PROC)

print("=== Storefront Memory Conductor Tests Summary ===")
print(string.format("Total Failures: %d", failures))
if failures > 0 then
    os.exit(1)
end
