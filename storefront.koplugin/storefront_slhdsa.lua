--- storefront_slhdsa.lua
--- Signature VERIFICATION for SLH-DSA-SHA2-128s, the post-quantum hash-based
--- signature of NIST FIPS 205. Its security rests only on SHA-256.
---
--- Function names and steps follow the algorithms in the standard. Plain
--- arithmetic is used instead of bit operations so it runs on any Lua 5.1.
--- Checked against signatures made by OpenSSL: tests/storefront_slhdsa_test.lua

local sha2 = require("ffi/sha2")

local floor = math.floor
local char = string.char
local byte = string.byte

-- Parameter set SLH-DSA-SHA2-128s (FIPS 205 table 2)
local N = 16          -- hash length in bytes
local H = 63          -- total tree height
local D = 7           -- layers in the hypertree
local HP = 9          -- height of each layer's tree
local A = 12          -- height of each FORS tree
local K = 14          -- number of FORS trees
local LG_W = 4
local W = 16
local M = 30          -- message digest length in bytes
local LEN1 = 32
local LEN2 = 3
local LEN = LEN1 + LEN2

local PK_BYTES = 2 * N
local FORS_BYTES = K * (A + 1) * N
local XMSS_BYTES = (HP + LEN) * N
local SIG_BYTES = N + FORS_BYTES + D * XMSS_BYTES
assert(H == D * HP and SIG_BYTES == 7856)

-- Address types (FIPS 205 section 4.2)
local WOTS_HASH, WOTS_PK, TREE, FORS_TREE, FORS_ROOTS = 0, 1, 2, 3, 4

local HEX_TO_CHAR = {}
for i = 0, 255 do
    HEX_TO_CHAR[string.format("%02x", i)] = char(i)
    HEX_TO_CHAR[string.format("%02X", i)] = char(i)
end

local function hexToBin(hex)
    return (hex:gsub("%x%x", HEX_TO_CHAR))
end

local function sha256(data)
    return hexToBin(sha2.sha256(data))
end

--- 4-byte big-endian.
local function u32(x)
    return char(floor(x / 16777216) % 256, floor(x / 65536) % 256, floor(x / 256) % 256, x % 256)
end

--- Compressed 22-byte address (FIPS 205 section 11.2).
--- `tree` is already the 8-byte tree address.
local function adrs(layer, tree, kind, word1, word2, word3)
    return char(layer) .. tree .. char(kind) .. u32(word1) .. u32(word2) .. u32(word3)
end

--- F, H and T_l are the same function for this parameter set. `seed` is
--- PK.seed already padded to a full SHA-256 block.
local function thash(seed, address, data)
    return sha256(seed .. address .. data):sub(1, N)
end

--- Algorithm 4: splits a byte string into out_len integers of b bits.
local function base2b(x, b, out_len)
    local out = {}
    local pos, bits, total = 1, 0, 0
    local limit = 2 ^ b
    for i = 1, out_len do
        while bits < b do
            total = total * 256 + byte(x, pos)
            pos = pos + 1
            bits = bits + 8
        end
        bits = bits - b
        out[i] = floor(total / 2 ^ bits) % limit
        total = total % 2 ^ bits
    end
    return out
end

--- Algorithm 8: recovers a WOTS+ public key from a signature.
local function wotsPkFromSig(seed, sig, msg, layer, tree, keypair)
    local digits = base2b(msg, LG_W, LEN1)
    local csum = 0
    for i = 1, LEN1 do
        csum = csum + W - 1 - digits[i]
    end
    csum = csum * 16 -- left shift so the checksum fills whole nibbles
    local checksum_digits = base2b(char(floor(csum / 256) % 256, csum % 256), LG_W, LEN2)
    for i = 1, LEN2 do
        digits[LEN1 + i] = checksum_digits[i]
    end

    local ends = {}
    for i = 0, LEN - 1 do
        local node = sig:sub(i * N + 1, (i + 1) * N)
        -- Algorithm 5: walk the rest of the hash chain.
        for j = digits[i + 1], W - 2 do
            node = thash(seed, adrs(layer, tree, WOTS_HASH, keypair, i, j), node)
        end
        ends[i + 1] = node
    end
    return thash(seed, adrs(layer, tree, WOTS_PK, keypair, 0, 0), table.concat(ends))
end

--- Climbs a Merkle tree from a leaf using the authentication path.
--- `index` is the leaf's position, counted across all trees sharing the address.
local function climb(seed, node, auth, height, index, address_for)
    for level = 0, height - 1 do
        local sibling = auth:sub(level * N + 1, (level + 1) * N)
        local pair
        if index % 2 == 0 then
            pair = node .. sibling
        else
            pair = sibling .. node
        end
        index = floor(index / 2)
        node = thash(seed, address_for(level + 1, index), pair)
    end
    return node
end

--- Algorithm 11: recovers the root of one XMSS tree.
local function xmssPkFromSig(seed, leaf, sig, msg, layer, tree)
    local leaf_node = wotsPkFromSig(seed, sig:sub(1, LEN * N), msg, layer, tree, leaf)
    return climb(seed, leaf_node, sig:sub(LEN * N + 1), HP, leaf, function(height, index)
        return adrs(layer, tree, TREE, 0, height, index)
    end)
end

--- Algorithm 17: recovers the FORS public key.
local function forsPkFromSig(seed, sig, digest, tree, keypair)
    local indices = base2b(digest, A, K)
    local roots = {}
    for i = 0, K - 1 do
        local offset = i * (A + 1) * N
        local secret = sig:sub(offset + 1, offset + N)
        local auth = sig:sub(offset + N + 1, offset + (A + 1) * N)
        local index = i * 2 ^ A + indices[i + 1]
        local leaf = thash(seed, adrs(0, tree, FORS_TREE, keypair, 0, index), secret)
        roots[i + 1] = climb(seed, leaf, auth, A, index, function(height, node_index)
            return adrs(0, tree, FORS_TREE, keypair, height, node_index)
        end)
    end
    return thash(seed, adrs(0, tree, FORS_ROOTS, keypair, 0, 0), table.concat(roots))
end

--- Big-endian bytes -> integer. Only used for values that fit a double exactly.
local function toInt(s)
    local value = 0
    for i = 1, #s do
        value = value * 256 + byte(s, i)
    end
    return value
end

--- Algorithm 20.
local function verifyInternal(pk, msg, sig)
    if #pk ~= PK_BYTES or #sig ~= SIG_BYTES then return false end
    local pk_seed, pk_root = pk:sub(1, N), pk:sub(N + 1)
    local seed = pk_seed .. string.rep("\0", 64 - N)
    local r = sig:sub(1, N)
    local fors_sig = sig:sub(N + 1, N + FORS_BYTES)

    -- H_msg is MGF1-SHA-256; one block covers all M bytes.
    local digest = sha256(r .. pk_seed .. sha256(r .. pk_seed .. pk_root .. msg) .. u32(0)):sub(1, M)
    local fors_digest = digest:sub(1, 21)

    -- The tree index is 54 bits, more than a double holds exactly, so it is
    -- kept as two halves: hi (22 bits) and lo (32 bits).
    local hi = toInt(digest:sub(22, 24)) % 2 ^ 22
    local lo = toInt(digest:sub(25, 28))
    local leaf = toInt(digest:sub(29, 30)) % 2 ^ HP

    local tree = u32(hi) .. u32(lo)
    local node = forsPkFromSig(seed, fors_sig, fors_digest, tree, leaf)

    -- Algorithm 13: walk up the hypertree.
    for layer = 0, D - 1 do
        if layer > 0 then
            leaf = lo % 2 ^ HP
            lo = floor(lo / 2 ^ HP) + (hi % 2 ^ HP) * 2 ^ (32 - HP)
            hi = floor(hi / 2 ^ HP)
            tree = u32(hi) .. u32(lo)
        end
        local start = N + FORS_BYTES + layer * XMSS_BYTES
        node = xmssPkFromSig(seed, leaf, sig:sub(start + 1, start + XMSS_BYTES), node, layer, tree)
    end

    return node == pk_root
end

local SLH = {}

--- Algorithm 24, with an empty context string.
--- All arguments are raw byte strings. Returns true or false, never raises.
function SLH.verify(public_key, message, signature)
    if type(public_key) ~= "string" or type(message) ~= "string" or type(signature) ~= "string" then
        return false
    end
    local ok, result = pcall(verifyInternal, public_key, "\0\0" .. message, signature)
    return ok and result == true
end

SLH.hexToBin = hexToBin

return SLH
