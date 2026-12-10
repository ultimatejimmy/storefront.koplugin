--- storefront_verify.lua
--- Checks downloaded files against the hashes published in the catalog:
--- SHA-256 for release assets, git blob SHA-1 for patches.

local logger = require("logger")
local ok_sha2, sha2 = pcall(require, "ffi/sha2")

local Verify = {}

-- Files are hashed in chunks so large zips don't have to fit in RAM.
local CHUNK_BYTES = 64 * 1024

--- "sha256:<64 hex>" (GitHub's asset digest format) -> lowercase hex, or nil.
function Verify.parseSha256Digest(value)
    if type(value) ~= "string" then return nil end
    local hex = value:lower():match("^sha256:(%x+)$")
    if hex and #hex == 64 then return hex end
    return nil
end

function Verify.fromAsset(asset)
    if type(asset) ~= "table" then return nil end
    local hex = Verify.parseSha256Digest(asset.digest)
    if not hex then return nil end
    return { kind = "sha256", value = hex }
end

function Verify.fromPatch(patch)
    if type(patch) ~= "table" or type(patch.sha) ~= "string" then return nil end
    if #patch.sha ~= 40 or not patch.sha:match("^%x+$") then return nil end
    return { kind = "git_blob_sha1", value = patch.sha:lower() }
end

--- Returns the lowercase hex hash of a file, or nil and a reason.
--- @param kind string "sha256" or "git_blob_sha1"
function Verify.hashFile(path, kind)
    local algo = (kind == "sha256" and "sha256") or (kind == "git_blob_sha1" and "sha1") or nil
    if not algo then return nil, "unknown hash kind" end
    if not (ok_sha2 and sha2 and sha2[algo]) then return nil, "sha2 unavailable" end

    local file = io.open(path, "rb")
    if not file then return nil, "cannot open file" end

    local ok, result = pcall(function()
        local append = sha2[algo]()
        if kind == "git_blob_sha1" then
            local size = file:seek("end")
            file:seek("set", 0)
            append(string.format("blob %d\0", size))
        end
        while true do
            local chunk = file:read(CHUNK_BYTES)
            if not chunk then break end
            append(chunk)
        end
        return append():lower()
    end)
    file:close()

    if not ok then return nil, tostring(result) end
    return result
end

--- Returns ok, status ("unverified", "verified", "mismatch", "hash_error"), actual hash.
function Verify.check(path, expected)
    if not expected then return true, "unverified" end
    local actual, err = Verify.hashFile(path, expected.kind)
    if not actual then
        logger.warn("Storefront: could not hash download", path, err)
        return false, "hash_error"
    end
    if actual == expected.value then
        return true, "verified", actual
    end
    logger.warn("Storefront: hash mismatch", path, expected.kind, "expected", expected.value, "got", actual)
    return false, "mismatch", actual
end

return Verify
