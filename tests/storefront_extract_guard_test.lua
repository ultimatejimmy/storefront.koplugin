-- tests/storefront_extract_guard_test.lua
-- Archive entries and file names must not escape their target folder.

local script_dir = debug.getinfo(1, "S").source:match("^@?(.*[/\\])") or "./"
package.path = script_dir .. "../storefront.koplugin/?.lua;" .. script_dir .. "?.lua;" .. script_dir .. "../?.lua;" .. package.path

require("spec_helper")

local Guard = require("storefront_extract_guard")

local failures = 0
local function check(label, condition)
    if condition then
        print("PASS\t" .. label)
    else
        failures = failures + 1
        print("FAIL\t" .. label)
    end
end

print("=== Running Storefront Extract Guard Test Suite ===")

for _, p in ipairs({ "main.lua", "lib/x.so", "a/b/c.txt", "..foo/bar", "foo../bar", "assets/", "with space.lua" }) do
    check("accepts path " .. p, Guard.isSafeRelPath(p))
end
for _, p in ipairs({ "../x", "a/../../x", "a/..", "/etc/x", "C:/x", "a\\..\\x", "\\x", "a\0b", "" }) do
    check("rejects path " .. p:gsub("%z", "\\0"), not Guard.isSafeRelPath(p))
end
check("rejects nil path", not Guard.isSafeRelPath(nil))

for _, n in ipairs({ "foo.koplugin", "my-plugin_2.koplugin", "My Plugin.koplugin" }) do
    check("accepts folder " .. n, Guard.isSafeName(n))
end
for _, n in ipairs({ "..", ".", "a/b", "../x.koplugin", "a\\b", "" }) do
    check("rejects folder " .. n, not Guard.isSafeName(n))
end

check("accepts a patch file", Guard.isSafePatchFilename("2-foo.lua"))
check("accepts a disabled patch file", Guard.isSafePatchFilename("2-foo.lua.disabled"))
check("rejects a patch path", not Guard.isSafePatchFilename("../2-foo.lua"))
check("rejects a nested patch path", not Guard.isSafePatchFilename("2-a/b.lua"))
check("rejects a non-lua patch", not Guard.isSafePatchFilename("2-foo.lua.txt"))

local function fakeReader(entries)
    return {
        iterate = function()
            local i = 0
            return function()
                i = i + 1
                return entries[i]
            end
        end,
    }
end

local good = fakeReader({ { path = "x.koplugin/main.lua", mode = "file", size = 10 } })
check("accepts a normal archive", Guard.checkArchive(good, "x.koplugin", "x.koplugin/") == true)

local slip = fakeReader({
    { path = "x.koplugin/main.lua", mode = "file", size = 10 },
    { path = "x.koplugin/../../settings.reader.lua", mode = "file", size = 10 },
})
check("rejects a zip-slip entry", Guard.checkArchive(slip, "x.koplugin", "x.koplugin/") == false)
check("rejects an unsafe plugin folder", Guard.checkArchive(good, "..", "x.koplugin/") == false)

local bomb = fakeReader({ { path = "x.koplugin/big", mode = "file", size = Guard.MAX_UNCOMPRESSED_BYTES + 1 } })
check("rejects an archive that unpacks too large", Guard.checkArchive(bomb, "x.koplugin", "x.koplugin/") == false)

-- The installer must refuse before writing anything.
local Installer = require("storefront_installer")
local extracted = 0
slip.extractToPath = function() extracted = extracted + 1 end
local ok = Installer.extractPluginToUserDir(slip, { plugin_dirname = "x.koplugin", prefix = "x.koplugin/" }, "/tmp/sf_guard_test")
check("installer refuses the zip-slip archive", ok == false)
check("installer writes nothing from it", extracted == 0)

-- The font previews bundle skips entries that would land outside its folder.
local saved_archiver = package.loaded["ffi/archiver"]
local written = {}
local entries = {
    { path = "Good/Good-Regular.ttf", mode = "file" },
    { path = "../../evil.ttf", mode = "file" },
    { path = "/abs/evil.otf", mode = "file" },
}
package.loaded["ffi/archiver"] = {
    Reader = {
        new = function()
            local reader = fakeReader(entries)
            reader.open = function() return true end
            reader.close = function() end
            reader.extractToPath = function(_, path)
                table.insert(written, path)
                return true
            end
            return reader
        end,
    },
}
local CatalogClient = require("storefront_net_catalog")
CatalogClient.extractFontPreviewsArchive("bundle.zip", "/tmp/sf_previews_test")
package.loaded["ffi/archiver"] = saved_archiver
check("previews bundle extracts only the safe entry", #written == 1 and written[1] == "Good/Good-Regular.ttf")

if failures > 0 then error(failures .. " extract guard test(s) failed") end
print("All extract guard tests passed")
