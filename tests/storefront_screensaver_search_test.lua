package.path = "plugins/storefront.koplugin/?.lua;storefront.koplugin/?.lua;../?.lua;?.lua;" .. package.path

local failures = 0
local function check(label, got, expected)
    if got == expected then
        print("PASS: " .. label)
    else
        failures = failures + 1
        print("FAIL: " .. label .. " | expected=" .. tostring(expected) .. " got=" .. tostring(got))
    end
    io.stdout:flush()
end

local dummy_widget = {
    extend = function(self, tbl)
        tbl = tbl or {}
        for k, v in pairs(self) do
            if tbl[k] == nil then tbl[k] = v end
        end
        return tbl
    end,
    new = function(self, tbl)
        tbl = tbl or {}
        for k, v in pairs(self) do
            if tbl[k] == nil then tbl[k] = v end
        end
        return tbl
    end,
    getSize = function() return { w = 100, h = 50 } end,
    enableDisable = function() end,
    isFocusable = function() return true end,
    open = function(self) return self or dummy_widget end,
    readSetting = function() end,
    saveSetting = function() end,
    isTrue = function(self, key) return false end,
    flush = function() end,
    copy = function(self)
        local c = {}
        for k, v in pairs(self) do c[k] = v end
        return c
    end,
    scheduleIn = function(self, delay, fn)
        if type(delay) == "function" then fn = delay end
        if fn then pcall(fn) end
    end,
    unschedule = function() end,
}

local widgets = {
    "ui/widget/button",
    "ui/widget/container/framecontainer",
    "ui/widget/container/scrollablecontainer",
    "ui/widget/container/centercontainer",
    "ui/widget/container/rightcontainer",
    "ui/widget/container/widgetcontainer",
    "ui/widget/container/inputcontainer",
    "ui/widget/container/movablecontainer",
    "ui/widget/focusmanager",
    "ui/widget/horizontalgroup",
    "ui/widget/horizontalspan",
    "ui/widget/verticalspan",
    "ui/widget/verticalgroup",
    "ui/widget/linewidget",
    "ui/widget/overlapgroup",
    "ui/widget/spinwidget",
    "ui/widget/textboxwidget",
    "ui/widget/textwidget",
    "ui/widget/titlebar",
    "ui/widget/iconwidget",
    "ui/widget/iconbutton",
    "ui/renderimage",
    "ui/trapper",
    "storefront_list_item",
    "ui/network/manager",
    "ui/widget/scrolltextwidget",
    "ui/widget/infomessage",
    "ui/widget/imagewidget",
    "ui/widget/imageviewer",
    "ui/geometry",
    "ui/gesturerange",
    "ui/widget/inputdialog",
    "libs/libkoreader-lfs",
    "socket.url",
    "ui/widget/textviewer",
    "apps/filemanager/filemanager",
    "socket.http",
    "ui/widget/confirmbox",
    "ui/widget/multiinputdialog",
    "ui/widget/checkbutton",
    "ui/widget/buttondialog",
    "storefront_repo_content",
    "storefront_plugin_paths",
    "ffi/archiver",
    "ffi/sha2",
    "socketutil",
    "socket",
}

for _, w in ipairs(widgets) do
    if w ~= "storefront_plugin_paths" and w ~= "libs/libkoreader-lfs" then
        package.loaded[w] = dummy_widget
    end
end

package.loaded["device"] = {
    screen = {
        getWidth = function() return 600 end,
        getHeight = function() return 800 end,
        scaleBySize = function(self, val) return val end,
    },
    input = { group = { PgFwd = 1, PgBack = 2, Back = 3 } },
    hasKeys = function() return false end,
    hasKeyboard = function() return false end,
}

package.loaded["ui/font"] = {
    getFace = function() return {} end,
}

package.loaded["ffi/blitbuffer"] = {
    new = function() return dummy_widget end,
    COLOR_BLACK = 0,
    COLOR_WHITE = 255,
    COLOR_GRAY = 128,
    COLOR_DARK_GRAY = 64,
    COLOR_LIGHT_GRAY = 192,
    Color8 = function(c) return c end,
}

package.loaded["ui/uimanager"] = {
    show = function() end,
    close = function() end,
    setDirty = function() end,
    unschedule = function() end,
    scheduleIn = function() end,
    nextTick = function(self_or_fn, fn)
        local cb = type(self_or_fn) == "function" and self_or_fn or fn
        if cb then pcall(cb) end
    end,
    forceRePaint = function() end,
}

package.loaded["datastorage"] = {
    getDataDir = function() return "/tmp/koreader" end,
    getSettingsDir = function() return "/tmp/koreader" end,
}

package.loaded["util"] = {
    makePath = function(path) return true end,
    writeToFile = function(content, path) return true end,
    readFromFile = function(path) return "" end,
    trim = function(str) return str and str:gsub("^%s*(.-)%s*$", "%1") or "" end,
}

package.loaded["logger"] = {
    info = function() end,
    warn = function() end,
    dbg = function() end,
    err = function() end,
    setLevel = function() end,
    levels = { DBG = 1, INFO = 2, WARN = 3, ERR = 4 },
}

local _mock_json_store = { plugins = {}, patches = {}, item_options = {} }
package.loaded["json"] = {
    encode = function(val)
        return "MOCK_JSON"
    end,
    decode = function(str)
        return _mock_json_store
    end,
}

package.loaded["storefront_cache"] = {
    getLastFetched = function() return 0 end,
    countRepos = function() return 0 end,
    listRepos = function() return {} end,
    getRepo = function() return nil end,
    getRepoByName = function() return nil end,
}

local registered_actions = {}
package.loaded["dispatcher"] = {
    registerAction = function(self, id, action)
        registered_actions[id] = action
    end,
}
package.loaded["luasettings"] = dummy_widget
_G.G_defaults = {}
_G.G_reader_settings = dummy_widget

local Storefront = require("main")
local StorefrontUtils = require("storefront_utils")

local sample_catalog = {
    {
        id = "foggy-forest-pines",
        title = "Foggy Mountain Pines",
        author = "Unsplash (CC0)",
        category = "Nature",
        tags = { "alpine", "atmospheric", "evergreen", "fog", "forest", "pines", "trees" },
    },
    {
        id = "minimalist-ocean-waves",
        title = "Minimalist Ocean Horizon",
        author = "Unsplash (CC0)",
        category = "Minimalist",
        tags = { "coastal", "horizon", "line art", "marine", "minimalist", "ocean", "waves" },
    },
    {
        id = "starry-cat",
        title = "Starry Cat",
        author = "brpjtf2",
        submitter = "brpjtf2",
        category = "Nature",
        tags = { "animal", "cat", "kitten", "pet", "starry" },
    },
    {
        id = "durer-rhinoceros",
        title = "The Rhinoceros",
        author = "Albrecht Dürer",
        attribution = "The Metropolitan Museum of Art",
        category = "Art",
        tags = { "fine art", "woodcut", "historic", "rhino" },
    },
}

Storefront.screensavers_cache = sample_catalog
Storefront:ensureBrowserState()
Storefront.browser_state.tab = "Screensavers"

local function resetState()
    Storefront.screensavers_cache = sample_catalog
    Storefront.browser_state.search_text = ""
    Storefront.browser_state.owner = ""
    Storefront.browser_state.screensaver_search = ""
    Storefront.browser_state.screensaver_category = ""
    Storefront.browser_state.screensaver_categories = nil
    Storefront.browser_state.screensaver_sort = "featured"
    Storefront.browser_state.page = 1
end

print("--- Running Screensaver Search & Filter Tests ---")

-- Test 1: All entries returned without search
resetState()
local items, total_pages = Storefront:buildScreensaverEntries()
check("Returns all 4 entries without filters", #items[1].cards, 4)

-- Test 2: Title search via main search bar (search_text)
resetState()
Storefront.browser_state.search_text = "Rhinoceros"
items = Storefront:buildScreensaverEntries()
check("Search title 'Rhinoceros' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.search_text = "Ocean"
items = Storefront:buildScreensaverEntries()
check("Search title 'Ocean' finds 1 entry", #items[1].cards, 1)

-- Test 3: Tag search via main search bar (search_text)
resetState()
Storefront.browser_state.search_text = "atmospheric"
items = Storefront:buildScreensaverEntries()
check("Search tag 'atmospheric' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.search_text = "kitten"
items = Storefront:buildScreensaverEntries()
check("Search tag 'kitten' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.search_text = "woodcut"
items = Storefront:buildScreensaverEntries()
check("Search tag 'woodcut' finds 1 entry", #items[1].cards, 1)

-- Test 4: Multi-term search (matching across title and tags)
resetState()
Storefront.browser_state.search_text = "foggy trees"
items = Storefront:buildScreensaverEntries()
check("Multi-term search 'foggy trees' matches Foggy Mountain Pines", #items[1].cards, 1)

-- Test 5: Submitter / Author search via Owner bar (owner)
resetState()
Storefront.browser_state.owner = "brpjtf2"
items = Storefront:buildScreensaverEntries()
check("Search owner 'brpjtf2' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.owner = "Dürer"
items = Storefront:buildScreensaverEntries()
check("Search owner 'Dürer' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.owner = "Unsplash"
items = Storefront:buildScreensaverEntries()
check("Search owner 'Unsplash' finds 2 entries", #items[1].cards, 2)

resetState()
Storefront.browser_state.owner = "Metropolitan"
items = Storefront:buildScreensaverEntries()
check("Search owner 'Metropolitan' (attribution) finds 1 entry", #items[1].cards, 1)

-- Test 6: Combined search_text (title/tag) + owner (submitter)
resetState()
Storefront.browser_state.search_text = "cat"
Storefront.browser_state.owner = "brpjtf2"
items = Storefront:buildScreensaverEntries()
check("Combined search 'cat' by 'brpjtf2' finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.search_text = "cat"
Storefront.browser_state.owner = "Unsplash"
items = Storefront:buildScreensaverEntries()
check("Combined search 'cat' by 'Unsplash' finds 0 entries", #items[1].cards, 0)

-- Test 7: Combined search with category filter
resetState()
Storefront.browser_state.search_text = "pines"
Storefront.browser_state.screensaver_categories = { nature = true }
items = Storefront:buildScreensaverEntries()
check("Search 'pines' in Nature category finds 1 entry", #items[1].cards, 1)

resetState()
Storefront.browser_state.search_text = "pines"
Storefront.browser_state.screensaver_categories = { minimalist = true }
items = Storefront:buildScreensaverEntries()
check("Search 'pines' in Minimalist category finds 0 entries", #items[1].cards, 0)

resetState()
Storefront.browser_state.screensaver_categories = { art = true }
items = Storefront:buildScreensaverEntries()
check("Category filter 'art' finds 1 entry", #items[1].cards, 1)

-- Test 8: hasActiveFilters for Screensavers
resetState()
check("hasActiveFilters is false when no filter", Storefront:hasActiveFilters("Screensavers"), false)

Storefront.browser_state.search_text = "cat"
check("hasActiveFilters is true when search_text is set", Storefront:hasActiveFilters("Screensavers"), true)

Storefront.browser_state.search_text = ""
Storefront.browser_state.owner = "brpjtf2"
check("hasActiveFilters is true when owner is set", Storefront:hasActiveFilters("Screensavers"), true)

-- Test 9: clearSearchAndFilters resets everything
Storefront:clearSearchAndFilters()
check("clearSearchAndFilters clears search_text", Storefront.browser_state.search_text, "")
check("clearSearchAndFilters clears owner", Storefront.browser_state.owner, "")
check("hasActiveFilters is false after clearSearchAndFilters", Storefront:hasActiveFilters("Screensavers"), false)

-- Test 10: Featured sort puts featured item first, followed by interleaved sources
resetState()
local multi_source_catalog = {
    { id = "sf-1", title = "SF Common 1", source = "Storefront", downloads = 100 },
    { id = "sf-2", title = "SF Featured 2", source = "Storefront", downloads = 50, featured = true, featuredPriority = 10 },
    { id = "sf-3", title = "SF Common 3", source = "Storefront", downloads = 200 },
    { id = "rb-1", title = "RB Top 1", source = "ReaderBackdrop", downloads = 1000 },
    { id = "rb-2", title = "RB Top 2", source = "ReaderBackdrop", downloads = 500 },
}
Storefront.screensavers_cache = multi_source_catalog
Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "featured"
items = Storefront:buildScreensaverEntries()
local card_ids = {}
for _, card in ipairs(items[1].cards) do
    table.insert(card_ids, card._entry.id)
end
check("Featured item is first", card_ids[1], "sf-2")
check("First non-featured is interleaved SF (sf-3)", card_ids[2], "sf-3")
check("Second non-featured is interleaved RB (rb-1)", card_ids[3], "rb-1")
check("Third non-featured is interleaved SF (sf-1)", card_ids[4], "sf-1")
check("Fourth non-featured is interleaved RB (rb-2)", card_ids[5], "rb-2")

-- Test 11: Downloads sort performs 1:1 interleaving when both sources enabled
resetState()
Storefront.screensavers_cache = multi_source_catalog
Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "downloads"
items = Storefront:buildScreensaverEntries()
local dl_card_ids = {}
for _, card in ipairs(items[1].cards) do
    table.insert(dl_card_ids, card._entry.id)
end
check("Downloads sort 1st is top SF (sf-3)", dl_card_ids[1], "sf-3")
check("Downloads sort 2nd is top RB (rb-1)", dl_card_ids[2], "rb-1")
check("Downloads sort 3rd is 2nd SF (sf-1)", dl_card_ids[3], "sf-1")
check("Downloads sort 4th is 2nd RB (rb-2)", dl_card_ids[4], "rb-2")
check("Downloads sort 5th is 3rd SF (sf-2)", dl_card_ids[5], "sf-2")

-- Test 12: Single source enabled does NOT interleave
resetState()
Storefront.screensavers_cache = multi_source_catalog
Storefront.browser_state.screensaver_sources = { storefront = false, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "downloads"
items = Storefront:buildScreensaverEntries()
local rb_only_ids = {}
for _, card in ipairs(items[1].cards) do
    table.insert(rb_only_ids, card._entry.id)
end
check("ReaderBackdrop only has 2 items", #rb_only_ids, 2)
check("ReaderBackdrop 1st is rb-1", rb_only_ids[1], "rb-1")
check("ReaderBackdrop 2nd is rb-2", rb_only_ids[2], "rb-2")

-- Test 13: default sort with no filters still returns every item, sorted
resetState()
local direct_cat = {
    { id = "ss-1", title = "Alpha", source = "Storefront", featured = true },
    { id = "ss-2", title = "Beta", source = "ReaderBackdrop" },
}
local res_fast = Storefront:filterAndSortScreensavers(direct_cat, {
    ss_sort = "featured",
    active_sources = { storefront = true, readerbackdrop = true },
})
check("Default sort returns same number of items", #res_fast, 2)
check("Default sort first item is ss-1", res_fast[1].id, "ss-1")
check("Default sort second item is ss-2", res_fast[2].id, "ss-2")

-- Test 14: closeBrowserMenu with keep_screensaver_cache preserves cache
resetState()
Storefront.screensavers_cache = direct_cat
Storefront.browser_menu = dummy_widget:new{}
Storefront:closeBrowserMenu({ keep_screensaver_cache = true })
check("closeBrowserMenu with keep_screensaver_cache preserves screensavers_cache", Storefront.screensavers_cache ~= nil, true)
Storefront:closeBrowserMenu()
check("closeBrowserMenu without keep_screensaver_cache purges screensavers_cache", Storefront.screensavers_cache == nil, true)

-- Test 15: Featured sort ignores the order of the published feed (the live feed
-- had featured items buried at positions 281-597 and was shown as published)
resetState()
local unsorted_feed = {
    { id = "s-1", title = "S1", source = "Storefront", downloads = 900 },
    { id = "s-2", title = "S2", source = "Storefront", downloads = 500 },
    { id = "f-low", title = "F Low", source = "Storefront", downloads = 1, featured = 1, featuredPriority = 10 },
    { id = "s-3", title = "S3", source = "Storefront", downloads = 700 },
    { id = "f-high", title = "F High", source = "Storefront", downloads = 1, featured = 1, featuredPriority = 100 },
}
local res_feed = Storefront:filterAndSortScreensavers(unsorted_feed, {
    ss_sort = "featured",
    active_sources = { storefront = true, readerbackdrop = true },
})
local feed_ids = {}
for _, e in ipairs(res_feed) do table.insert(feed_ids, e.id) end
check("Unsorted feed: featured by rank first, then downloads",
    table.concat(feed_ids, ","), "f-high,f-low,s-1,s-3,s-2")

-- Test 16: a featured ReaderBackdrop item counts as featured; the rest alternate
local mixed_feed = {
    { id = "s-1", title = "S1", source = "Storefront", downloads = 30 },
    { id = "rb-9", title = "RB9", source = "ReaderBackdrop", downloads = 1, featured = true },
    { id = "s-2", title = "S2", source = "Storefront", downloads = 20 },
    { id = "rb-1", title = "RB1", source = "ReaderBackdrop", downloads = 500 },
}
local res_mixed = Storefront:filterAndSortScreensavers(mixed_feed, {
    ss_sort = "featured",
    active_sources = { storefront = true, readerbackdrop = true },
})
local mixed_ids = {}
for _, e in ipairs(res_mixed) do table.insert(mixed_ids, e.id) end
check("Featured RB item first, then alternating", table.concat(mixed_ids, ","), "rb-9,s-1,rb-1,s-2")

-- Featured collection cards
local SS = require("storefront_screensavers_ui")
local real_get_cols = SS.getCachedCollections
local function setCollections(list) SS.getCachedCollections = function() return list end end
local function col(id, extra)
    local c = { id = id, title = "Col " .. id, items = { "s-1", "s-2", "s-3" }, coverHash = "h" .. id }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
end
local function ids_of(cards)
    local t = {}
    for _, c in ipairs(cards) do table.insert(t, c._entry.id) end
    return t
end
local function freshState()
    resetState()
    Storefront.browser_state.screensaver_collection = nil
    Storefront.browser_state.page = 1
    Storefront._filtered_screensavers_cache = nil
end
local function firstPage()
    local its = Storefront:buildScreensaverEntries()
    return its[1].cards
end

-- Test 17: featured collections lead the Featured view, ranked, capped at 3
freshState()
Storefront.screensavers_cache = unsorted_feed
Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "featured"
setCollections({
    col("plain"),
    col("low", { featured = 1, featuredPriority = 5 }),
    col("high", { featured = 1, featuredPriority = 50 }),
    col("mid", { featured = true, featuredPriority = 20 }),
    col("fourth", { featured = 1, featuredPriority = 1 }),
})
local cards = firstPage()
check("Collection cards come first", cards[1]._entry.is_collection, true)
check("Highest rank first", cards[1]._entry.collection_id, "high")
check("Then next rank", cards[2]._entry.collection_id, "mid")
check("Then third rank", cards[3]._entry.collection_id, "low")
check("Capped at 3 (4th featured collection not shown)", cards[4]._entry.is_collection, nil)
check("Featured screensaver follows the cards", cards[4]._entry.id, "f-high")
check("Card id matches the cover cache name", cards[1]._entry.id, "col_high_hhigh")
check("Card shows the image count", cards[1]._entry.count, 3)

-- Test 18: no cards when the view is filtered or not Featured
local function cardCount(prep)
    freshState()
    Storefront.screensavers_cache = unsorted_feed
    Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
    Storefront.browser_state.screensaver_sort = "featured"
    prep()
    local n = 0
    for _, c in ipairs(firstPage()) do if c._entry.is_collection then n = n + 1 end end
    return n
end
check("Cards shown with no filters", cardCount(function() end), 3)
check("No cards while searching", cardCount(function() Storefront.browser_state.search_text = "s1" end), 0)
check("No cards while filtering by owner", cardCount(function() Storefront.browser_state.owner = "x" end), 0)
check("No cards with a category filter", cardCount(function() Storefront.browser_state.screensaver_category = "Nature" end), 0)
check("No cards inside an open collection", cardCount(function() Storefront.browser_state.screensaver_collection = "high" end), 0)
check("No cards when Storefront source is off", cardCount(function()
    Storefront.browser_state.screensaver_sources = { storefront = false, readerbackdrop = true } end), 0)
check("No cards on Most Downloaded", cardCount(function() Storefront.browser_state.screensaver_sort = "downloads" end), 0)

-- Test 19: no featured collections means no cards
setCollections({ col("plain"), col("other", { pinned = true }) })
check("No featured collections, no cards", cardCount(function() end), 0)
setCollections({ col("empty", { featured = 1, items = {} }) })
check("Empty featured collection is skipped", cardCount(function() end), 0)
setCollections(nil)
check("No collections at all, no cards", cardCount(function() end), 0)

-- Test 20: tapping a collection card opens it from page 1
setCollections({ col("high", { featured = 1, featuredPriority = 50 }) })
freshState()
Storefront.screensavers_cache = unsorted_feed
Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "featured"
Storefront.browser_state.page = 1
local reopened = 0
local real_reopen = Storefront.reopenBrowser
Storefront.reopenBrowser = function() reopened = reopened + 1 end
Storefront.browser_menu = nil
local tap_cards = firstPage()
tap_cards[1]:onSfssCardTap()
check("Tap sets the open collection", Storefront.browser_state.screensaver_collection, "high")
check("Tap goes to page 1", Storefront.browser_state.page, 1)
check("Tap refreshes the view", reopened, 1)
Storefront.reopenBrowser = real_reopen

-- Test 21: opening it shows only that collection's items, in collection order
freshState()
Storefront.screensavers_cache = unsorted_feed
Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
Storefront.browser_state.screensaver_sort = "featured"
Storefront.browser_state.screensaver_collection = "high"
setCollections({ col("high", { featured = 1, items = { "s-3", "f-high" } }) })
local open_cards = firstPage()
check("Open collection: first item", open_cards[1]._entry.id, "s-3")
check("Open collection: second item", open_cards[2]._entry.id, "f-high")
check("Open collection: only its items", open_cards[3], nil)
SS.getCachedCollections = real_get_cols

-- Test 22: grid tiles keep the 3:4 image shape on tall, narrow phone screens;
-- screens wide enough for 3 columns keep their layout
local Dev = package.loaded["device"]
local real_screen = Dev.screen
local function gridFor(w, h, f)
    Dev.screen = {
        getWidth = function() return w end,
        getHeight = function() return h end,
        scaleBySize = function(_, v) return math.floor(v * f) end,
    }
    freshState()
    local big = {}
    for i = 1, 60 do big[i] = { id = "g-" .. i, title = "G" .. i, source = "Storefront", downloads = 100 - i } end
    Storefront.screensavers_cache = big
    Storefront.browser_state.screensaver_sources = { storefront = true, readerbackdrop = true }
    Storefront.browser_state.screensaver_sort = "downloads"
    local g = Storefront:buildScreensaverEntries()[1]
    local c = g.cards[1]
    return #g.grid_rows, #g.grid_rows[1], c._inner_w, c._img_h
end
for _, f in ipairs({ 2.0, 2.5, 3.0 }) do
    local rows, cols, iw, ih = gridFor(1080, 2400, f)
    check("Phone x" .. f .. ": 3 columns", cols, 3)
    check("Phone x" .. f .. ": tile image is 3:4", ih, math.floor(iw * 4 / 3))
    check("Phone x" .. f .. ": at least 2 rows", rows >= 2, true)
end
local k_rows, k_cols, k_iw, k_ih = gridFor(1236, 1648, 1.8)
check("Kindle Paperwhite: 3 rows", k_rows, 3)
check("Kindle Paperwhite: 4 columns", k_cols, 4)
check("Kindle Paperwhite: image box unchanged", k_iw .. "x" .. k_ih, "266x302")
local s_rows, s_cols, s_iw, s_ih = gridFor(600, 800, 1)
check("600x800: 2 rows", s_rows, 2)
check("600x800: 3 columns", s_cols, 3)
check("600x800: image box unchanged", s_iw .. "x" .. s_ih, "175x226")
Dev.screen = real_screen

-- Test 23: ReaderBackdrop images use only ReaderBackdrop's own thumbnails
-- (their terms forbid hosting copies) and link to their page for credit
do
    local SSUI = require("storefront_screensavers_ui")
    local function rb(extra)
        local t = { id = "rb-65rg8sm397daj4b", title = "Banjo", source = "ReaderBackdrop",
                    fullUrl = "https://utfs.io/f/full-key" }
        for k, v in pairs(extra or {}) do t[k] = v end
        return SSUI.normalizeItem(t)
    end
    local with_thumb = rb({ thumbnailUrl = "https://utfs.io/f/thumb-key" })
    check("RB: real thumbnail kept", with_thumb.thumbnailUrl, "https://utfs.io/f/thumb-key")
    check("RB: no hosted thumbnail invented", rb().thumbnailUrl, nil)
    check("RB: no hosted plugin thumbnail invented", rb().pluginThumbnailUrl, nil)
    check("RB: full image as thumbnail is treated as none",
        rb({ thumbnailUrl = "https://utfs.io/f/full-key" }).thumbnailUrl, nil)
    check("RB: page link built from id", SSUI.getSourcePageUrl(rb()),
        "https://readerbackdrop.com/backgrounds/65rg8sm397daj4b")
    check("RB: page link from feed wins", SSUI.getSourcePageUrl(rb({ pageUrl = "https://readerbackdrop.com/backgrounds/x" })),
        "https://readerbackdrop.com/backgrounds/x")
    check("Own screensaver: no ReaderBackdrop link",
        SSUI.getSourcePageUrl(SSUI.normalizeItem({ id = "foggy-forest-pines", title = "Foggy" })), nil)
    local own = SSUI.normalizeItem({ id = "foggy-forest-pines-2", title = "Foggy" })
    check("Own screensaver: still uses our thumbnail",
        own.thumbnailUrl, "https://raw.githubusercontent.com/ultimatejimmy/storefront-screensavers/main/images/thumbnails/foggy-forest-pines-2.jpg")
end

if failures > 0 then
    print(string.format("\nFAILED: %d errors", failures))
    os.exit(1)
else
    print("\nALL SCREENSAVER SEARCH TESTS PASSED SUCCESSFULLY!")
    os.exit(0)
end
