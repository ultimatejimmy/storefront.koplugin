param (
    [switch]$Watch
)

# Ensure WSL passes software rendering and X11 driver flags to fix graphics crashes & black screen issues in Copy Mode
$env:LIBGL_ALWAYS_SOFTWARE = "1"
$env:SDL_VIDEO_DRIVER = "x11"
$env:SDL_VIDEODRIVER = "x11"

$EnvList = @("LIBGL_ALWAYS_SOFTWARE/u", "SDL_VIDEO_DRIVER/u", "SDL_VIDEODRIVER/u")
foreach ($item in $EnvList) {
    $varName = $item.Split('/')[0]
    if ($env:WSLENV) {
        if ($env:WSLENV -notlike "*$varName*") {
            $env:WSLENV = "$env:WSLENV:$item"
        }
    }
    else {
        $env:WSLENV = $item
    }
}

$WslHome = (wsl sh -c "echo -n ~").Trim()
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = Split-Path $ScriptDir -Parent
$PluginDir = "storefront.koplugin"
$WSLDest = "$WslHome/.config/koreader/plugins/storefront.koplugin"

# The .deb package installs system-wide, so the app directory is static
$AppDir = "/usr/lib/koreader"
Write-Host "Using KOReader installation path: $AppDir" -ForegroundColor Yellow

function Run-Workflow {
    Push-Location $RepoRoot
    try {
        Write-Host "`n--- Starting Verification Workflow ---" -ForegroundColor Cyan
        
        # 1. Sync
        Write-Host "Syncing to WSL..." -NoNewline
        wsl mkdir -p (Split-Path $WSLDest -Parent)
        
        wsl rsync -rv --delete --exclude=".git" --exclude="*.log" --exclude="storefront_config.lua" --exclude="storefront_configuration.lua" "./storefront.koplugin/" "$WSLDest/"
        if ($LASTEXITCODE -ne 0) {
            Write-Host " FAILED" -ForegroundColor Red
            return $false
        }

        # The config is intentionally excluded above so a local WSL token is not
        # overwritten. Bootstrap it only when the destination does not have one.
        Write-Host "Ensuring WSL config module..." -NoNewline
        if (Test-Path "./storefront.koplugin/storefront_config.lua") {
            wsl rsync -av --ignore-existing "./storefront.koplugin/storefront_config.lua" "$WSLDest/storefront_config.lua"
        } elseif (Test-Path "./storefront_config.lua") {
            wsl rsync -av --ignore-existing "./storefront_config.lua" "$WSLDest/storefront_config.lua"
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Host " FAILED (config sync)" -ForegroundColor Red
            return $false
        }
        Write-Host " SUCCESS" -ForegroundColor Green

        if (Test-Path "./tests/") {
            wsl rsync -rv --delete "./tests/" "$WSLDest/tests/"
        } elseif (Test-Path "./storefront.koplugin/tests/") {
            wsl rsync -rv --delete "./storefront.koplugin/tests/" "$WSLDest/tests/"
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Host " FAILED" -ForegroundColor Red
            return $false
        }
        # Sync assets folder (icons, etc.) separately if present
        if (Test-Path "./storefront.koplugin/assets/") {
            wsl rsync -av --delete "./storefront.koplugin/assets/" "$WSLDest/assets/"
        } elseif (Test-Path "./assets/") {
            wsl rsync -av --delete "./assets/" "$WSLDest/assets/"
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Host " FAILED (assets sync)" -ForegroundColor Red
            return $false
        }
        Write-Host " SUCCESS" -ForegroundColor Green

    # 2. Unit Tests
    Write-Host "Running unit tests (Bundled LuaJIT in WSL)..."
    $TestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_plugin_paths_test.lua" -f $WSLDest
    wsl bash -c `"$TestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Plugin Path Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running README Markdown-to-HTML unit tests..."
    $ReadmeTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_readme_test.lua" -f $WSLDest
    wsl bash -c `"$ReadmeTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "README Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Release Notes unit tests..."
    $ReleaseNotesTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_release_notes_test.lua" -f $WSLDest
    wsl bash -c `"$ReleaseNotesTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Release Notes Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Plugin Launch & Module Integrity tests..."
    $LaunchTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_launch_test.lua" -f $WSLDest
    wsl bash -c `"$LaunchTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Plugin Launch Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running UI loading crash tests..."
    $UiTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_ui_test.lua" -f $WSLDest
    wsl bash -c `"$UiTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "UI Crash Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Font System unit tests..."
    $FontTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_font_test.lua" -f $WSLDest
    wsl bash -c `"$FontTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Font System Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Ignore Updates unit tests..."
    $IgnoreTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_ignore_test.lua" -f $WSLDest
    wsl bash -c `"$IgnoreTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Ignore Updates Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Non-Touch & FocusManager unit tests..."
    $NonTouchTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_non_touch_test.lua" -f $WSLDest
    wsl bash -c `"$NonTouchTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Non-Touch Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Settings Button & Dialog unit tests..."
    $SettingsTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_settings_test.lua" -f $WSLDest
    wsl bash -c `"$SettingsTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Settings Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Cache Limit & Eviction unit tests..."
    $CacheLimitTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_cache_limit_test.lua" -f $WSLDest
    wsl bash -c `"$CacheLimitTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Cache Limit Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running CDN Mirror Fallback unit tests..."
    $MirrorsTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_mirrors_test.lua" -f $WSLDest
    wsl bash -c `"$MirrorsTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "CDN Mirror Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Ratings System & Downward Override unit tests..."
    $RatingsTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_ratings_test.lua" -f $WSLDest
    wsl bash -c `"$RatingsTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Ratings Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Notification Manager & UI unit tests..."
    $NotifTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_notification_mgr_test.lua" -f $WSLDest
    wsl bash -c `"$NotifTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Notification Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Settings Persistence & Non-Clobbering unit tests..."
    $PersistenceTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_settings_persistence_test.lua" -f $WSLDest
    wsl bash -c `"$PersistenceTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Settings Persistence Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Branch Install unit tests..."
    $BranchTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_branch_install_test.lua" -f $WSLDest
    wsl bash -c `"$BranchTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Branch Install Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Menu & Blueprint Touch unit tests..."
    $TouchTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_menu_blueprint_touch_test.lua" -f $WSLDest
    wsl bash -c `"$TouchTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Menu & Blueprint Touch Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Blueprint System unit tests..."
    $BlueprintTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_blueprint_test.lua" -f $WSLDest
    wsl bash -c `"$BlueprintTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Blueprint System Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Update Speedup & Cancel Toast unit tests (#5084)..."
    $UpdateSpeedTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_update_speed_test.lua" -f $WSLDest
    wsl bash -c `"$UpdateSpeedTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Update Speedup Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Delete, Stale Record & Core Plugin Protection unit tests (#5086)..."
    $DeleteTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_delete_test.lua" -f $WSLDest
    wsl bash -c `"$DeleteTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Delete & Stale Record Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Low-Memory Guard & Catalog Staging unit tests..."
    $LowMemTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_low_memory_guard_test.lua" -f $WSLDest
    wsl bash -c `"$LowMemTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Low-Memory Guard Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Storefront Memory Conductor unit tests..."
    $ConductorTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_conductor_test.lua" -f $WSLDest
    wsl bash -c `"$ConductorTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Memory Conductor Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Offline UI Responsiveness regression tests..."
    $OfflineTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_offline_responsiveness_test.lua" -f $WSLDest
    wsl bash -c `"$OfflineTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Offline UI Responsiveness Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Offline Font Sync regression tests..."
    $OfflineFontTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_offline_font_test.lua" -f $WSLDest
    wsl bash -c `"$OfflineFontTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Offline Font Sync Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Catalog Refresh unit tests..."
    $CatalogRefreshTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_catalog_refresh_test.lua" -f $WSLDest
    wsl bash -c `"$CatalogRefreshTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Catalog Refresh Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Catalog Routing unit tests..."
    $CatalogRoutingTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_catalog_routing_test.lua" -f $WSLDest
    wsl bash -c `"$CatalogRoutingTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Catalog Routing Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Offline Cache matrix tests..."
    foreach ($CacheScenario in @("plugin-only", "patch-only", "complete", "empty", "worker-inspection", "direct-plugin-only", "no-bundled-patches")) {
        $OfflineCacheTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' CACHE_SCENARIO={1} ./luajit {0}/tests/storefront_offline_cache_test.lua" -f $WSLDest, $CacheScenario
        wsl bash -c `"$OfflineCacheTestCmd`"
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Offline Cache Tests FAILED: $CacheScenario" -ForegroundColor Red
            return $false
        }
    }
    Write-Host "Running Offline Init regression tests..."
    foreach ($InitScenario in @("wifi-off", "connected-no-wan")) {
        $OfflineInitTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' INIT_SCENARIO={1} ./luajit {0}/tests/storefront_offline_init_test.lua" -f $WSLDest, $InitScenario
        wsl bash -c `"$OfflineInitTestCmd`"
        if ($LASTEXITCODE -ne 0) {
            Write-Host "Offline Init Tests FAILED: $InitScenario" -ForegroundColor Red
            return $false
        }
    }
    Write-Host "Running Disk-Full Write Safety unit tests..."
    $DiskFullTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_disk_full_test.lua" -f $WSLDest
    wsl bash -c `"$DiskFullTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Disk-Full Write Safety Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Patch File Filter unit tests..."
    $PatchFilterTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_patch_file_filter_test.lua" -f $WSLDest
    wsl bash -c `"$PatchFilterTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Patch File Filter Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Screensaver Search, Featured sort and featured collection tests..."
    $SsSearchTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/storefront_screensaver_search_test.lua" -f $WSLDest
    wsl bash -c `"$SsSearchTestCmd`"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Screensaver Search Tests FAILED." -ForegroundColor Red
        return $false
    }
    foreach ($Suite in @("storefront_verify_test", "storefront_download_mirror_test", "storefront_extract_guard_test", "storefront_token_scope_test", "storefront_catalog_mode_test", "storefront_slhdsa_test", "storefront_catalog_trust_test")) {
        Write-Host "Running $Suite..."
        $SecurityTestCmd = "cd $AppDir && LUA_PATH='{0}/?.lua;./?.lua;./?/init.lua;frontend/?.lua;frontend/?/init.lua;libs/?.lua;common/?.lua;common/?/init.lua;;' ./luajit {0}/tests/{1}.lua" -f $WSLDest, $Suite
        wsl bash -c `"$SecurityTestCmd`"
        if ($LASTEXITCODE -ne 0) {
            Write-Host "$Suite FAILED." -ForegroundColor Red
            return $false
        }
    }
    Write-Host "Running Translation Audit..."
    $AuditScript = if (Test-Path "./tools/audit_translations.py") { "./tools/audit_translations.py" } else { "./audit_translations.py" }
    wsl python3 $AuditScript
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Translation Audit FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Running Translation Sync Tool Tests..."
    wsl python3 -m unittest -v tests/test_sync_translations.py
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Translation Sync Tool Tests FAILED." -ForegroundColor Red
        return $false
    }
    Write-Host "Tests PASSED" -ForegroundColor Green

    # 3. Restart KOReader
    Write-Host "Restarting KOReader..." -ForegroundColor Cyan
    wsl pkill -9 -f koreader 2>$null
    Start-Sleep -Seconds 1

    # Define start command
    $DefaultCmd = "C:\Windows\System32\wsl.exe --exec dbus-launch --exit-with-session bash -c `"/usr/bin/koreader`""
    $StartCmd = if ($env:KOREADER_START_CMD) { $env:KOREADER_START_CMD } else { $DefaultCmd }
    
    Write-Host "Starting KOReader: $StartCmd"
    # Use cmd /c start to ensure it's fully detached and quotes are preserved
    $cmdLine = "/c start `"`" $StartCmd"
    Start-Process cmd.exe -ArgumentList $cmdLine -WindowStyle Hidden

        Write-Host "`nReady!" -ForegroundColor Green
        return $true
    }
    finally {
        Pop-Location
    }
}

if ($Watch) {
    Write-Host "Watching for changes..." -ForegroundColor Magenta
    $watcher = New-Object System.IO.FileSystemWatcher
    $watcher.Path = (Get-Item ".").FullName
    $watcher.Filter = "*.lua"
    $watcher.IncludeSubdirectories = $true
    $watcher.EnableRaisingEvents = $true

    $action = {
        Run-Workflow
    }

    Register-ObjectEvent $watcher "Changed" -Action $action
    Register-ObjectEvent $watcher "Created" -Action $action
    Register-ObjectEvent $watcher "Deleted" -Action $action
    Register-ObjectEvent $watcher "Renamed" -Action $action

    while ($true) { Start-Sleep -Seconds 1 }
}
else {
    Run-Workflow
}
