-- Unit tests for the patch-file filter in storefront_cache.lua.
-- Patch repos often ship specs and build tools next to the patch; only files KOReader's
-- userpatch loader would run ("<digits>-<name>.lua") may be offered on the install screen.
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. package.path

require("spec_helper")

local function runTests()
    print("==================================================")
    print("  RUNNING PATCH FILE FILTER TESTS                 ")
    print("==================================================")

    local passed = 0
    local failed = 0

    local function assertTest(condition, name, msg)
        if condition then
            passed = passed + 1
            print(" [PASS] " .. name)
        else
            failed = failed + 1
            print(" [FAIL] " .. name .. (msg and (" - " .. tostring(msg)) or ""))
        end
    end

    local Cache = require("storefront_cache")
    Cache.init()

    print("\n--- TEST 1: Real patches are kept ---")
    for _, path in ipairs({
        "2-xray-story-so-far.lua",
        "patches/2-foo.lua",
        "patches/nested/10-bar.lua",
        "2-disabled-patch.lua.disabled",
        "Highlight Suite/2-highlight.lua",
    }) do
        assertTest(Cache.isInstallablePatchPath(path), "keeps " .. path)
    end

    print("\n--- TEST 2: Dev folders are skipped at any depth ---")
    for _, path in ipairs({
        "spec/2-foo.lua", "specs/2-foo.lua", "test/2-foo.lua", "tests/2-foo.lua",
        "tools/2-foo.lua", "scripts/2-foo.lua", ".github/2-foo.lua",
        "patches/tests/2-foo.lua", "Tests/2-foo.lua", "spec\\2-foo.lua",
    }) do
        assertTest(Cache.isDevLuaPath(path), "dev path " .. path)
        assertTest(not Cache.isInstallablePatchPath(path), "skips " .. path)
    end

    print("\n--- TEST 3: Dev filenames are skipped ---")
    for _, path in ipairs({
        "2-foo_spec.lua", "2-foo_test.lua", "spec_helper.lua", "spec_runner.lua", "2-foo_spec.lua.disabled",
    }) do
        assertTest(Cache.isDevLuaPath(path), "dev name " .. path)
        assertTest(not Cache.isInstallablePatchPath(path), "skips " .. path)
    end

    print("\n--- TEST 4: Files KOReader would not run are skipped ---")
    for _, path in ipairs({
        "main.lua", "_meta.lua", "guard.lua", "readinglog-styles/fair/draw.lua",
        "deprecated-2-foo.lua", "2-foo.txt", "2-.lua", "", false,
    }) do
        assertTest(not Cache.isInstallablePatchPath(path), "skips " .. tostring(path))
    end

    print("\n--- TEST 5: Folder match is per path segment ---")
    assertTest(not Cache.isDevLuaPath("patches/2-testing.lua"), "patches/2-testing.lua is not dev")
    assertTest(not Cache.isDevLuaPath("my-tools-patches/2-foo.lua"), "my-tools-patches/ is not a dev folder")

    print("\n--- TEST 6: storePatchFiles drops dev files (catalog import and device refetch) ---")
    local REPO_ID = 990001
    Cache.storeRepos("patch", {
        { id = REPO_ID, name = "X-Ray_Story-So-Far-Patch", owner = "Pepe-PL", full_name = "Pepe-PL/X-Ray_Story-So-Far-Patch" },
    })
    local pepe_tree = {
        "2-xray-story-so-far.lua",
        "spec/patch_spec.lua",
        "spec/plot_recap_spec.lua",
        "spec/spec_helper.lua",
        "tools/spec_runner.lua",
    }
    local entries = {}
    for _, p in ipairs(pepe_tree) do
        table.insert(entries, { path = p, filename = p:match("([^/]+)$"), sha = "s", size = 1 })
    end
    Cache.storePatchFiles(REPO_ID, entries, "2026-12-01T00:00:00Z", true)
    local listed = Cache.listPatchFiles(REPO_ID)
    assertTest(#listed == 1, "only one patch file listed", "got " .. #listed)
    assertTest(listed[1] and listed[1].path == "2-xray-story-so-far.lua", "kept the real patch",
        listed[1] and listed[1].path)
    assertTest(Cache.countPatchFiles(REPO_ID) == 1, "stored rows are filtered too")

    print("\n--- TEST 7: listPatchFiles hides stale rows cached before the filter ---")
    local repo = Cache.getRepo(REPO_ID)
    repo.patch_files = {
        { path = "spec/spec_helper.lua", filename = "spec_helper.lua" },
        { path = "patches/3-other.lua", filename = "3-other.lua" },
        { path = "tools/spec_runner.lua", filename = "spec_runner.lua" },
        { path = "", filename = "4-filename-only.lua" },
    }
    repo._sorted_patch_files = nil
    listed = Cache.listPatchFiles(REPO_ID)
    local names = {}
    for _, f in ipairs(listed) do table.insert(names, f.filename) end
    assertTest(#listed == 2, "stale dev rows hidden", table.concat(names, ","))
    assertTest(names[1] == "3-other.lua" and names[2] == "4-filename-only.lua", "patches/ and filename-only rows kept",
        table.concat(names, ","))

    print("\n==================================================")
    print(string.format("RESULTS: %d PASSED, %d FAILED", passed, failed))
    print("==================================================")
    if failed > 0 then
        os.exit(1)
    end
end

runTests()
