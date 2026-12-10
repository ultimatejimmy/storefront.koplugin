--- storefront_extract_guard.lua
--- Rejects archive entries and file names that would write outside their target
--- folder, and archives large enough to fill the device.
--- Deliberately permissive otherwise: spaces, unicode and odd names are fine.

local Guard = {}

Guard.MAX_UNCOMPRESSED_BYTES = 1024 * 1024 * 1024
Guard.MAX_ENTRIES = 20000

--- True if a path inside an archive stays inside the folder it's extracted to.
function Guard.isSafeRelPath(rel)
    if type(rel) ~= "string" or rel == "" then return false end
    if rel:find("%z") then return false end
    if rel:match("^[/\\]") or rel:match("^%a:") then return false end
    for segment in rel:gmatch("[^/\\]+") do
        if segment == ".." then return false end
    end
    return true
end

--- True if a name is a single folder or file name, not a path.
function Guard.isSafeName(name)
    if type(name) ~= "string" or name == "" then return false end
    if name == "." or name == ".." then return false end
    if name:find("%z") or name:find("/", 1, true) or name:find("\\", 1, true) then
        return false
    end
    return true
end

function Guard.isSafePatchFilename(name)
    if not Guard.isSafeName(name) then return false end
    return name:match("%.lua$") ~= nil or name:match("%.lua%.disabled$") ~= nil
end

--- Checks a whole plugin archive before anything is written.
--- Returns true, or false and a reason for the log.
function Guard.checkArchive(reader, plugin_dirname, prefix)
    if not Guard.isSafeName(plugin_dirname) then
        return false, "unsafe plugin folder name: " .. tostring(plugin_dirname)
    end
    prefix = prefix or ""
    local count, total = 0, 0
    for entry in reader:iterate() do
        count = count + 1
        -- libarchive reports sizes as int64 cdata, hence tonumber().
        total = total + (tonumber(entry.size) or 0)
        local path = entry.path
        if path and path:sub(1, #prefix) == prefix then
            local rel = path:sub(#prefix + 1)
            if rel ~= "" and not Guard.isSafeRelPath(rel) then
                return false, "unsafe path in archive: " .. path
            end
        end
        if count > Guard.MAX_ENTRIES then
            return false, "too many files in archive"
        end
        if total > Guard.MAX_UNCOMPRESSED_BYTES then
            return false, "archive too large when unpacked"
        end
    end
    return true
end

return Guard
