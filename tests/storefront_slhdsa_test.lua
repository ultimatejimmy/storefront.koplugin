-- tests/storefront_slhdsa_test.lua
-- The Lua SLH-DSA verifier must accept signatures made by OpenSSL (an
-- independent FIPS 205 implementation) and reject anything altered.
-- Needs a real SHA-256, so it uses tests/vendor/sha2.lua (MIT, from KOReader).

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

print("=== Running Storefront SLH-DSA Test Suite ===")

local saved_sha2, saved_slh = package.loaded["ffi/sha2"], package.loaded["storefront_slhdsa"]
package.loaded["ffi/sha2"] = dofile(script_dir .. "vendor/sha2.lua")
package.loaded["storefront_slhdsa"] = nil

local ran, run_err = pcall(function()
    local SLH = require("storefront_slhdsa")
    local vectors = dofile(script_dir .. "vectors/slhdsa_vectors.lua")
    local bin = SLH.hexToBin

    -- Plain Lua is about 80x slower than LuaJIT, so check fewer vectors there.
    local count = jit and #vectors or 2
    for i = 1, count do
        local v = vectors[i]
        check("accepts OpenSSL signature " .. i, SLH.verify(bin(v.pk), bin(v.msg), bin(v.sig)))
    end

    local v = vectors[3]
    local pk, msg, sig = bin(v.pk), bin(v.msg), bin(v.sig)
    check("accepts the catalog-style message", SLH.verify(pk, msg, sig))

    local function flip(s, pos)
        return s:sub(1, pos - 1) .. string.char((s:byte(pos) + 1) % 256) .. s:sub(pos + 1)
    end
    -- One byte in each section of the signature.
    local sections = {
        { "randomizer", 1 },
        { "FORS secret value", 17 },
        { "FORS authentication path", 60 },
        { "first WOTS signature", 16 + 2912 + 1 },
        { "last authentication path", #sig },
    }
    for _, section in ipairs(sections) do
        check("rejects a changed " .. section[1], not SLH.verify(pk, msg, flip(sig, section[2])))
    end
    check("rejects a changed message", not SLH.verify(pk, msg .. " ", sig))
    check("rejects a changed public seed", not SLH.verify(flip(pk, 1), msg, sig))
    check("rejects a changed public root", not SLH.verify(flip(pk, 32), msg, sig))
    check("rejects another signer's key", not SLH.verify(bin(vectors[1].pk), msg, sig))
    check("rejects a truncated signature", not SLH.verify(pk, msg, sig:sub(1, -2)))
    check("rejects a padded signature", not SLH.verify(pk, msg, sig .. "\0"))
    check("rejects a short key", not SLH.verify(pk:sub(2), msg, sig))
    check("rejects nil input", not SLH.verify(pk, msg, nil))
end)

package.loaded["ffi/sha2"], package.loaded["storefront_slhdsa"] = saved_sha2, saved_slh
check("SLH-DSA tests ran" .. (ran and "" or (": " .. tostring(run_err))), ran)

if failures > 0 then error(failures .. " SLH-DSA test(s) failed") end
print("All SLH-DSA tests passed")
