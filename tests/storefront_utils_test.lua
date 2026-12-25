package.path = "storefront.koplugin/?.lua;tests/?.lua;" .. package.path
require("spec_helper")

local storefront_utils = require("storefront_utils")

describe("storefront_utils", function()
    describe("softWrapLongTokens", function()
        it("wraps tokens exceeding max length", function()
            local input = "short token_that_is_very_long_and_exceeds_the_default_maximum_length_limit"
            local result = storefront_utils.softWrapLongTokens(input, 20)
            assert.is_string(result)
            assert.truthy(result:find("\n"))
        end)

        it("handles empty or short input without modification", function()
            assert.are.same("", storefront_utils.softWrapLongTokens(""))
            assert.are.same("hello world", storefront_utils.softWrapLongTokens("hello world", 20))
        end)
    end)

    describe("normalizeMetaPath", function()
        it("normalizes meta paths correctly", function()
            assert.are.same("_meta.lua", storefront_utils.normalizeMetaPath("_meta.lua"))
            assert.are.same("plugins/my_plugin.koplugin/_meta.lua", storefront_utils.normalizeMetaPath("plugins/my_plugin.koplugin/_meta.lua"))
            assert.are.same("my_plugin.koplugin/_meta.lua", storefront_utils.normalizeMetaPath("my_plugin"))
        end)

        it("handles nil and empty strings", function()
            assert.is_nil(storefront_utils.normalizeMetaPath(nil))
            assert.is_nil(storefront_utils.normalizeMetaPath(""))
        end)
    end)

    describe("sanitizeMetaPath", function()
        it("returns normalized primary path when present", function()
            assert.are.same("test.koplugin/_meta.lua", storefront_utils.sanitizeMetaPath("test"))
        end)

        it("falls back to fallback path when primary path is nil/empty", function()
            assert.are.same("fallback.koplugin/_meta.lua", storefront_utils.sanitizeMetaPath("", "fallback"))
        end)
    end)

    describe("firstNonEmpty", function()
        it("returns first non-nil, non-empty value", function()
            assert.are.same("found", storefront_utils.firstNonEmpty(nil, "", "found", "other"))
            assert.are.same(123, storefront_utils.firstNonEmpty(nil, 123, "text"))
        end)

        it("returns nil when all inputs are empty or nil", function()
            assert.is_nil(storefront_utils.firstNonEmpty(nil, "", nil))
        end)
    end)

    describe("isVersionNewer", function()
        it("compares semver-style version strings correctly", function()
            assert.is_true(storefront_utils.isVersionNewer("1.2.0", "1.1.9"))
            assert.is_true(storefront_utils.isVersionNewer("v2.0.0", "1.9.9"))
            assert.is_false(storefront_utils.isVersionNewer("1.0.0", "1.0.0"))
            assert.is_false(storefront_utils.isVersionNewer("1.0.0", "1.1.0"))
        end)

        it("orders pre-releases with a dotted number, as in 1.0.0-beta.1", function()
            local older_to_newer = {
                "0.9.0", "1.0.0-dev.4", "1.0.0-dev.21", "1.0.0-alpha.2", "1.0.0-beta",
                "1.0.0-beta.1", "1.0.0-beta2", "1.0.0-beta-3", "1.0.0-beta.10", "1.0.0-rc.1", "1.0.0",
            }
            for i, older in ipairs(older_to_newer) do
                for j = i + 1, #older_to_newer do
                    local newer = older_to_newer[j]
                    assert.is_true(storefront_utils.isVersionNewer(newer, older), newer .. " > " .. older)
                    assert.is_false(storefront_utils.isVersionNewer(older, newer), older .. " < " .. newer)
                end
            end
            assert.is_false(storefront_utils.isVersionNewer("1.0.0-beta.2", "1.0.0-beta2"))
        end)

        it("returns false for invalid inputs", function()
            assert.is_false(storefront_utils.isVersionNewer(nil, "1.0.0"))
            assert.is_false(storefront_utils.isVersionNewer("1.0.0", nil))
        end)

        it("rejects non-semver scoped release tags and prevents false updates (#5088)", function()
            assert.is_false(storefront_utils.isVersionNewer("webapp/v2026.07.10.1", "1.0.4"))
            assert.is_false(storefront_utils.isVersionNewer("1.0.4", "webapp/v2026.07.10.1"))
            assert.is_false(storefront_utils.isVersionNewer("webapp/v2026.07.10.1", "webapp/v2026.07.10.1"))
            assert.is_false(storefront_utils.isVersionNewer("invalid", "1.0.0"))
            assert.is_false(storefront_utils.isVersionNewer("1.0.0", "invalid"))
        end)
    end)

    describe("isValidVersion", function()
        it("validates semantic and calendar version strings", function()
            assert.is_true(storefront_utils.isValidVersion("1.0.4"))
            assert.is_true(storefront_utils.isValidVersion("v2.0.0"))
            assert.is_true(storefront_utils.isValidVersion("v2026.07.28"))
            assert.is_true(storefront_utils.isValidVersion("2026.05.10"))
            assert.is_true(storefront_utils.isValidVersion("1.0.0-beta1"))
            assert.is_true(storefront_utils.isValidVersion("koreader-v1.0.0"))
            assert.is_true(storefront_utils.isValidVersion("koplugin/26.11.20"))
            assert.is_true(storefront_utils.isValidVersion("release_1.2.3"))
        end)

        it("rejects non-version strings and scoped component tags", function()
            assert.is_false(storefront_utils.isValidVersion("webapp/v2026.07.10.1"))
            assert.is_false(storefront_utils.isValidVersion("calibre-26.11.20"))
            assert.is_false(storefront_utils.isValidVersion("docker/v1.0"))
            assert.is_false(storefront_utils.isValidVersion("invalid"))
            assert.is_false(storefront_utils.isValidVersion(""))
            assert.is_false(storefront_utils.isValidVersion(nil))
        end)
    end)

    describe("hasKopluginZipAsset and isPluginRelease", function()
        it("detects .zip assets containing koplugin", function()
            assert.is_true(storefront_utils.hasKopluginZipAsset({
                tag_name = "custom-tag",
                assets = { { name = "nimbus.koplugin.zip" } },
            }))
            assert.is_false(storefront_utils.hasKopluginZipAsset({
                tag_name = "calibre-26.11.20",
                assets = { { name = "nimbus-calibre-26.11.20.zip" } },
            }))
            assert.is_false(storefront_utils.hasKopluginZipAsset({
                tag_name = "26.11.20",
                assets = { { name = "nimbus.koplugin.tar.gz" } },
            }))
        end)

        it("validates single releases via asset or tag and rejects drafts", function()
            assert.is_true(storefront_utils.isPluginRelease({ tag_name = "26.11.20" }))
            assert.is_true(storefront_utils.isPluginRelease({
                tag_name = "custom-release",
                assets = { { name = "MyPlugin.koplugin.zip" } },
            }))
            assert.is_false(storefront_utils.isPluginRelease({ tag_name = "calibre-26.11.20" }))
            assert.is_false(storefront_utils.isPluginRelease({ tag_name = "26.11.20", draft = true }))
            assert.is_false(storefront_utils.isPluginRelease(nil))
        end)
    end)

    describe("filterPluginReleases", function()
        it("uses strict *koplugin*.zip asset filtering when any release has one", function()
            local input = {
                { tag_name = "26.11.20.1", assets = { { name = "nimbus.koplugin.zip" } } },
                { tag_name = "26.11.20", assets = { { name = "nimbus.koplugin.zip" } } },
                { tag_name = "calibre-26.11.20", assets = { { name = "nimbus-calibre.zip" } } },
                { tag_name = "26.11.19", assets = { { name = "desktop-companion.zip" } } },
                { tag_name = "26.11.18", draft = true, assets = { { name = "nimbus.koplugin.zip" } } },
            }
            local out = storefront_utils.filterPluginReleases(input)
            assert.are.same(2, #out)
            assert.are.same("26.11.20.1", out[1].tag_name)
            assert.are.same("26.11.20", out[2].tag_name)
        end)

        it("filters by valid version tag when no release has a *koplugin*.zip asset", function()
            local input = {
                { tag_name = "26.11.20.1", assets = {} },
                { tag_name = "calibre-26.11.20", assets = {} },
                { tag_name = "26.11.20", assets = {} },
            }
            local out = storefront_utils.filterPluginReleases(input)
            assert.are.same(2, #out)
            assert.are.same("26.11.20.1", out[1].tag_name)
            assert.are.same("26.11.20", out[2].tag_name)
        end)

        it("falls back to all non-draft releases when no release has *koplugin*.zip or valid version tag", function()
            local input = {
                { tag_name = "webapp/v2026.07.10.1", assets = {} },
                { tag_name = "webapp/v2026.07.09.1", draft = true, assets = {} },
            }
            local out = storefront_utils.filterPluginReleases(input)
            assert.are.same(1, #out)
            assert.are.same("webapp/v2026.07.10.1", out[1].tag_name)
        end)
    end)

    describe("normalizeDescription", function()
        it("returns valid descriptions and filters function memory strings", function()
            assert.are.same("A nice plugin", storefront_utils.normalizeDescription("A nice plugin"))
            assert.are.same("", storefront_utils.normalizeDescription("function: 0x12345678"))
            assert.are.same("", storefront_utils.normalizeDescription(123))
        end)
    end)

    describe("parseGitHubTimestamp", function()
        it("parses ISO 8601 timestamp strings to os.time integers", function()
            local ts = storefront_utils.parseGitHubTimestamp("2026-07-29T12:00:00Z")
            assert.is_number(ts)
            assert.is_true(ts > 0)
        end)

        it("returns 0 for invalid inputs", function()
            assert.are.same(0, storefront_utils.parseGitHubTimestamp(nil))
            assert.are.same(0, storefront_utils.parseGitHubTimestamp("invalid"))
        end)
    end)

    describe("repoStarsValue", function()
        it("extracts star count from repo object or data field", function()
            assert.are.same(42, storefront_utils.repoStarsValue({ stars = 42 }))
            assert.are.same(99, storefront_utils.repoStarsValue({ data = { stargazers_count = 99 } }))
            assert.are.same(0, storefront_utils.repoStarsValue(nil))
        end)
    end)

    describe("repoIsFork", function()
        it("detects fork status from repo object or data field", function()
            assert.is_true(storefront_utils.repoIsFork({ fork = true }))
            assert.is_true(storefront_utils.repoIsFork({ data = { fork = true } }))
            assert.is_false(storefront_utils.repoIsFork({ fork = false }))
            assert.is_false(storefront_utils.repoIsFork(nil))
        end)
    end)

    describe("calcDynamicFontSize", function()
        it("returns max_font_size for nil or empty string", function()
            assert.are.same(22, storefront_utils.calcDynamicFontSize(nil, 300))
            assert.are.same(22, storefront_utils.calcDynamicFontSize("", 300))
            assert.are.same(18, storefront_utils.calcDynamicFontSize("", 300, "NotoSerif-Regular.ttf", 18, 10))
        end)

        it("returns a valid font size within specified range", function()
            local sz = storefront_utils.calcDynamicFontSize("Potwierdź aktualizację wszystkiego", 300, "NotoSerif-Regular.ttf", 22, 11)
            assert.is_number(sz)
            assert.is_true(sz >= 11 and sz <= 22)
        end)
    end)

    describe("calcGroupFontSize and calcProportionalBtnWidths", function()
        it("returns valid button widths summing to usable width", function()
            local texts = { "Anuluj", "Aktualizuj wszystko" }
            local total_w = 340
            local gap = 12
            local sz = storefront_utils.calcGroupFontSize(texts, total_w, gap, "cfont", 16, 18, 10)
            assert.is_number(sz)
            assert.is_true(sz >= 10 and sz <= 18)

            local widths = storefront_utils.calcProportionalBtnWidths(texts, total_w, gap, sz, "cfont")
            assert.are.same(2, #widths)
            assert.are.same(total_w - gap, widths[1] + widths[2])
        end)
    end)

    describe("createButton", function()
        local orig_bb, orig_btn, orig_theme

        local function makeStrictColor(val)
            return setmetatable({ _v = val }, {
                __eq = function(a, b)
                    if a == nil or b == nil then
                        error("attempt to index local 'color' (a nil value)")
                    end
                    return a._v == b._v
                end,
            })
        end

        before_each(function()
            orig_bb = package.loaded["ffi/blitbuffer"]
            orig_btn = package.loaded["ui/widget/button"]
            orig_theme = package.loaded["storefront_theme"]

            local COLOR_BLACK = makeStrictColor(0)
            local COLOR_WHITE = makeStrictColor(255)
            package.loaded["ffi/blitbuffer"] = {
                COLOR_BLACK = COLOR_BLACK,
                COLOR_WHITE = COLOR_WHITE,
            }
            package.loaded["storefront_theme"] = {
                border_btn = 1,
                radius_btn = 4,
            }
            package.loaded["ui/widget/button"] = {
                new = function(_, opts)
                    return {
                        opts = opts,
                        frame = { invert = false },
                    }
                end,
            }
        end)

        after_each(function()
            package.loaded["ffi/blitbuffer"] = orig_bb
            package.loaded["ui/widget/button"] = orig_btn
            package.loaded["storefront_theme"] = orig_theme
        end)

        it("handles omitted background without crashing on strict color equality", function()
            local btn = storefront_utils.createButton{ text = "Next ›" }
            assert.is_table(btn)
            assert.is_false(btn.opts.preselect)
            assert.is_false(btn.frame.invert)
        end)

        it("marks button as primary when background is COLOR_BLACK", function()
            local bb = package.loaded["ffi/blitbuffer"]
            local btn = storefront_utils.createButton{
                text = "Save",
                background = bb.COLOR_BLACK,
            }
            assert.is_true(btn.opts.preselect)
            assert.is_true(btn.frame.invert)
        end)

        it("marks button as primary when primary = true with nil background", function()
            local btn = storefront_utils.createButton{
                text = "Save",
                primary = true,
            }
            assert.is_true(btn.opts.preselect)
            assert.is_true(btn.frame.invert)
        end)

        it("treats COLOR_WHITE background as non-primary", function()
            local bb = package.loaded["ffi/blitbuffer"]
            local btn = storefront_utils.createButton{
                text = "Cancel",
                background = bb.COLOR_WHITE,
            }
            assert.is_false(btn.opts.preselect)
            assert.is_false(btn.frame.invert)
        end)
    end)
end)
