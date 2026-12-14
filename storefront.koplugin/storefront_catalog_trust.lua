--- storefront_catalog_trust.lua
--- Decides whether a downloaded catalog carries a valid signature from the
--- Storefront build. The signature is post-quantum (SLH-DSA, FIPS 205), so it
--- holds even if the network connection can't be trusted.

local json = require("json")
local logger = require("logger")

local Trust = {}

Trust.ALG = "SLH-DSA-SHA2-128s"

-- Public keys (hex). Filled in by tools/generate_signing_keys.sh.
-- The second one is a backup whose private key is kept offline.
Trust.KEYS = {
    ["sf-2026a"] = "74ff84fb3bdb720cf1c72bd06ba715a6b6e869e6018de36b821d534fd9f200bb",
    ["sf-2026b"] = "ac923723513bb551baa454152861e2e418dd9fbbdfb10cbd0b84e976cd6c6d61",
}

-- The fonts catalog is built by another repository and has its own keys, so a
-- signature for one catalog is never accepted for the other.
Trust.FONT_KEYS = {
    ["sf-fonts-2026a"] = "f7c9dcfd6d397ad988a4fea02c7a03840ef5c15a4cb8b35be4880cdfd4bc1753",
    ["sf-fonts-2026b"] = "d4cb97838019947eca0c8194f04070117ed7e7c678e21e7c92baf0cf67744b5f",
}

--- Catalog URL -> URL of its signature, or nil.
function Trust.sigUrlFor(catalog_url)
    if type(catalog_url) ~= "string" then return nil end
    if catalog_url:match("/catalog%.json$") or catalog_url:match("/fonts%.lite%.json$") then
        return (catalog_url:gsub("%.json$", ".sig.json"))
    end
    return nil
end

--- Must match tools/sign_catalog.py exactly.
function Trust.signedMessage(catalog_sha256, generated_at, key_id)
    return "storefront-catalog-v1\n" .. catalog_sha256 .. "\n" .. string.format("%.0f", generated_at) .. "\n" .. key_id
end

--- @param catalog_sha256 string hex SHA-256 of the catalog that was downloaded
--- @param sig_json string|nil contents of catalog.sig.json
--- @param last_generated_at number|nil timestamp of the newest catalog accepted so far
--- @param keys table|nil accepted public keys (defaults to the main catalog's)
--- @return string status "verified", "missing", "invalid" or "mismatch". A mismatch
---   means the catalog and signature don't belong together. That is also what a
---   cache serving one new and one old file looks like, so it needs a second look
---   before calling the catalog invalid.
--- @return number|string info the catalog's timestamp, or why it was rejected
function Trust.verify(catalog_sha256, sig_json, last_generated_at, keys)
    if type(sig_json) ~= "string" or sig_json == "" then
        return "missing", "no signature file"
    end
    local ok, doc = pcall(json.decode, sig_json)
    if not ok or type(doc) ~= "table" or doc.v ~= 1 or doc.alg ~= Trust.ALG then
        return "invalid", "unreadable signature file"
    end
    if type(doc.key_id) ~= "string" or type(doc.sig) ~= "string"
        or type(doc.catalog_sha256) ~= "string" or type(doc.generated_at) ~= "number" then
        return "invalid", "incomplete signature file"
    end
    local public_key = (keys or Trust.KEYS)[doc.key_id]
    if type(public_key) ~= "string" or #public_key ~= 64 then
        return "invalid", "unknown key " .. doc.key_id
    end
    if doc.catalog_sha256 ~= catalog_sha256 then
        return "mismatch", "signature is for a different catalog"
    end

    local SLH = require("storefront_slhdsa")
    local message = Trust.signedMessage(doc.catalog_sha256, doc.generated_at, doc.key_id)
    if not SLH.verify(SLH.hexToBin(public_key), message, SLH.hexToBin(doc.sig)) then
        return "invalid", "signature does not match"
    end

    -- A genuine but older catalog could be replayed to bring back an old,
    -- vulnerable release. Compared with what was seen before, not the device
    -- clock, which on many e-readers resets to 1970.
    if doc.generated_at < (tonumber(last_generated_at) or 0) then
        logger.warn("Storefront: catalog is older than one already accepted")
        return "mismatch", "older than the last accepted catalog"
    end
    return "verified", doc.generated_at
end

return Trust
