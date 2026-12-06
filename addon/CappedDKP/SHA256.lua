-- SPDX-License-Identifier: Apache-2.0
-- Original implementation of the SHA-256 algorithm in FIPS 180-4; no library dependency.
local _, addon = ...
local MOD = 4294967296
local xorNibbles = {}
for a = 0, 15 do
    xorNibbles[a] = {}
    for b = 0, 15 do
        local x, y, value, place = a, b, 0, 1
        for _ = 1, 4 do
            if x % 2 ~= y % 2 then value = value + place end
            x, y, place = math.floor(x / 2), math.floor(y / 2), place * 2
        end
        xorNibbles[a][b] = value
    end
end
local function xor(a, b)
    local value, place = 0, 1
    for _ = 1, 8 do
        value = value + xorNibbles[a % 16][b % 16] * place
        a, b, place = math.floor(a / 16), math.floor(b / 16), place * 16
    end
    return value
end
local function band(a, b) return (a + b - xor(a, b)) / 2 end
local function rotate(value, count)
    return math.floor(value / 2 ^ count) + (value % 2 ^ count) * 2 ^ (32 - count)
end
local native = type(bit) == "table" and bit or bit32
local nativeRotate = type(native) == "table" and (native.ror or native.rrotate)
addon.SHA256Fast = type(native) == "table" and type(native.bxor) == "function"
    and type(native.band) == "function" and type(nativeRotate) == "function"
if addon.SHA256Fast then
    xor = function(a, b) return native.bxor(a, b) % MOD end
    band = function(a, b) return native.band(a, b) % MOD end
    rotate = function(value, count) return nativeRotate(value, count) % MOD end
end
local function sigma(value, a, b, c, shift)
    return xor(xor(rotate(value, a), rotate(value, b)),
        shift and math.floor(value / 2 ^ c) or rotate(value, c))
end
local constants = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
}
local function word(value)
    return string.char(math.floor(value / 16777216) % 256, math.floor(value / 65536) % 256,
        math.floor(value / 256) % 256, value % 256)
end
function addon.SHA256(text)
    addon.Check(type(text) == "string", "SHA-256 input must be text bytes")
    local length = #text
    local data = text .. string.char(128) .. string.rep("\0", (55 - length) % 64)
        .. word(math.floor(length / 536870912)) .. word((length * 8) % MOD)
    local hash = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}
    for offset = 1, #data, 64 do
        local w = {}
        for i = 1, 16 do
            local a, b, c, d = data:byte(offset + (i - 1) * 4, offset + (i - 1) * 4 + 3)
            w[i] = ((a * 256 + b) * 256 + c) * 256 + d
        end
        for i = 17, 64 do
            w[i] = (sigma(w[i-15],7,18,3,true) + w[i-16]
                + sigma(w[i-2],17,19,10,true) + w[i-7]) % MOD
        end
        local a,b,c,d,e,f,g,h = unpack(hash)
        for i = 1, 64 do
            local choose = xor(band(e, f), band(MOD - 1 - e, g))
            local majority = xor(xor(band(a, b), band(a, c)), band(b, c))
            local first = (h + sigma(e,6,11,25) + choose + constants[i] + w[i]) % MOD
            local second = (sigma(a,2,13,22) + majority) % MOD
            a,b,c,d,e,f,g,h = (first + second) % MOD,a,b,c,(d + first) % MOD,e,f,g
        end
        for i, value in ipairs({a,b,c,d,e,f,g,h}) do hash[i] = (hash[i] + value) % MOD end
    end
    local parts = {}
    for i, value in ipairs(hash) do parts[i] = string.format("%08x", value) end
    return table.concat(parts)
end
