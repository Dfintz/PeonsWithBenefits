-- SPDX-License-Identifier: Apache-2.0
-- Original code. Strict canonical-JSON codec and bounded packet reassembly for ledger sync messages.
-- Wire text is exactly what Ledger.EncodeJSON(value, true) emits (compact, sorted keys, pure ASCII).
-- Unpack decodes strictly and then re-encodes: only text that survives the round trip is accepted, so
-- lenient parsing, duplicate keys and alternative number or escape spellings cannot steer a peer.
local _, addon = ...
local Wire = {}

Wire.VERSION = 1
Wire.PACKET_LIMIT = 240
Wire.FRAGMENT_SIZE = 220
Wire.MAX_FRAGMENTS = 128
Wire.MAX_MESSAGE = 24 * 1024
Wire.LIMITS = {bytes = 64 * 1024, depth = 20, nodes = 20000}

local FAILURE = {}

local function fail(state, reason)
    error(setmetatable({reason = reason .. " (byte " .. state.pos .. ")"}, FAILURE), 0)
end

local function utf8(code)
    if code < 128 then return string.char(code) end
    if code < 2048 then return string.char(192 + math.floor(code / 64), 128 + code % 64) end
    if code < 65536 then
        return string.char(224 + math.floor(code / 4096), 128 + math.floor(code / 64) % 64, 128 + code % 64)
    end
    return string.char(240 + math.floor(code / 262144), 128 + math.floor(code / 4096) % 64,
        128 + math.floor(code / 64) % 64, 128 + code % 64)
end

local simple = {['"'] = '"', ["\\"] = "\\", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t"}

local function hex4(state, position)
    local digits = state.text:match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f]", position)
    if not digits then
        state.pos = position
        fail(state, "Invalid unicode escape")
    end
    return tonumber(digits, 16)
end

local function readString(state)
    local text, pos, parts = state.text, state.pos + 1, {}
    while true do
        local stop = text:find('[%z\1-\31"\\\127-\255]', pos)
        if not stop then
            state.pos = #text + 1
            fail(state, "Unterminated string")
        end
        if stop > pos then parts[#parts + 1] = text:sub(pos, stop - 1) end
        state.pos = stop
        local byte = text:byte(stop)
        if byte == 34 then
            state.pos = stop + 1
            return table.concat(parts)
        end
        if byte ~= 92 then fail(state, "Raw control or non-ASCII byte in string") end
        local letter = text:sub(stop + 1, stop + 1)
        if letter == "u" then
            local code = hex4(state, stop + 2)
            pos = stop + 6
            if code == 0 then fail(state, "NUL escape is not accepted") end
            if code >= 55296 and code <= 56319 then
                if text:sub(pos, pos + 1) ~= "\\u" then fail(state, "Unpaired surrogate") end
                local low = hex4(state, pos + 2)
                if low < 56320 or low > 57343 then fail(state, "Unpaired surrogate") end
                code = 65536 + (code - 55296) * 1024 + (low - 56320)
                pos = pos + 6
            elseif code >= 56320 and code <= 57343 then
                fail(state, "Unpaired surrogate")
            end
            parts[#parts + 1] = utf8(code)
        elseif simple[letter] then
            parts[#parts + 1] = simple[letter]
            pos = stop + 2
        else
            fail(state, "Invalid escape")
        end
    end
end

local function readNumber(state)
    local text, start = state.text, state.pos
    local sign, digits = text:match("^(-?)(%d+)", start)
    if not digits then fail(state, "Invalid number") end
    if #digits > 1 and digits:sub(1, 1) == "0" then fail(state, "Leading zero in number") end
    local stop = start + #sign + #digits
    local fraction = text:match("^%.(%d+)", stop)
    if fraction then stop = stop + 1 + #fraction end
    local following = text:sub(stop, stop)
    if following == "." or following == "e" or following == "E" then fail(state, "Unsupported number form") end
    local number = tonumber(text:sub(start, stop - 1))
    if not number or number ~= number or number >= 1e14 or number <= -1e14 then fail(state, "Number out of range") end
    if number == 0 and sign == "-" then fail(state, "Negative zero is not accepted") end
    state.pos = stop
    return number
end

local function readValue(state, depth)
    state.nodes = state.nodes + 1
    if state.nodes > state.limits.nodes then fail(state, "Too many values") end
    local text, pos = state.text, state.pos
    local byte = text:byte(pos)
    if byte == 34 then return readString(state) end
    if byte == 123 or byte == 91 then
        if depth > state.limits.depth then fail(state, "Nesting is too deep") end
        local object, result, count = byte == 123, {}, 0
        local closer = object and 125 or 93
        state.pos = pos + 1
        if text:byte(state.pos) == closer then
            state.pos = state.pos + 1
            return result
        end
        while true do
            if object then
                if text:byte(state.pos) ~= 34 then fail(state, "Expected an object key") end
                state.nodes = state.nodes + 1
                local key = readString(state)
                if result[key] ~= nil then fail(state, "Duplicate key") end
                if text:byte(state.pos) ~= 58 then fail(state, "Expected a colon") end
                state.pos = state.pos + 1
                result[key] = readValue(state, depth + 1)
            else
                count = count + 1
                result[count] = readValue(state, depth + 1)
            end
            local separator = text:byte(state.pos)
            state.pos = state.pos + 1
            if separator == closer then return result end
            if separator ~= 44 then fail(state, "Expected a comma or closing bracket") end
        end
    end
    if byte == 116 and text:sub(pos, pos + 3) == "true" then
        state.pos = pos + 4
        return true
    end
    if byte == 102 and text:sub(pos, pos + 4) == "false" then
        state.pos = pos + 5
        return false
    end
    if byte == 110 and text:sub(pos, pos + 3) == "null" then fail(state, "null is not accepted") end
    if byte == 45 or (byte and byte >= 48 and byte <= 57) then return readNumber(state) end
    fail(state, "Unexpected character")
end

-- Returns the decoded value, or nil and a reason. Never raises. Accepts only compact ASCII JSON without
-- null, negative zero, exponents, duplicate keys, NUL or unpaired surrogates, within the size limits.
function Wire.Decode(text, limits)
    if type(text) ~= "string" then return nil, "Message is not text" end
    local effective = {}
    for key, value in pairs(Wire.LIMITS) do effective[key] = limits and limits[key] or value end
    if #text == 0 or #text > effective.bytes then return nil, "Message size is out of range" end
    local state = {text = text, pos = 1, nodes = 0, limits = effective}
    local ok, value = pcall(function()
        local result = readValue(state, 1)
        if state.pos ~= #text + 1 then fail(state, "Trailing data") end
        return result
    end)
    if ok then return value end
    if type(value) == "table" and getmetatable(value) == FAILURE then return nil, value.reason end
    return nil, "Message could not be decoded: " .. tostring(value):sub(1, 80)
end

function Wire.Encode(value)
    return addon.Ledger.EncodeJSON(value, true)
end

function Wire.Pack(kind, fields)
    local message = {t = kind, v = Wire.VERSION}
    for key, value in pairs(fields or {}) do
        addon.Check(key ~= "t" and key ~= "v", "Reserved message field " .. tostring(key))
        message[key] = value
    end
    return Wire.Encode(message)
end

-- A message object only if the text is exactly its own canonical encoding and names a type.
function Wire.Unpack(text, limits)
    local message, reason = Wire.Decode(text, limits)
    if message == nil then return nil, reason end
    if type(message) ~= "table" or text:byte(1) ~= 123 then return nil, "Message is not an object" end
    local ok, again = pcall(Wire.Encode, message)
    if not ok or again ~= text then return nil, "Message is not canonical JSON" end
    if message.v ~= Wire.VERSION then return nil, "Unsupported sync message version" end
    if type(message.t) ~= "string" or message.t == "" or #message.t > 12 then return nil, "Message type is missing" end
    return message
end

function Wire.Split(text, token)
    addon.Check(type(text) == "string" and #text > 0 and #text <= Wire.MAX_MESSAGE, "Message is too large to send")
    addon.Check(not text:find("[^ -~]"), "Message is not printable ASCII")
    if #text <= Wire.PACKET_LIMIT then return {text} end
    addon.Check(type(token) == "string" and #token <= 8 and token:match("^%w+$"), "Fragment token is invalid")
    local total = math.ceil(#text / Wire.FRAGMENT_SIZE)
    addon.Check(total <= Wire.MAX_FRAGMENTS, "Message needs too many fragments")
    local packets = {}
    for index = 1, total do
        local from = (index - 1) * Wire.FRAGMENT_SIZE + 1
        packets[index] = "~" .. token .. "|" .. index .. "|" .. total .. "|" .. text:sub(from, from + Wire.FRAGMENT_SIZE - 1)
    end
    return packets
end

-- A fragment token for one outgoing message: an optional one-letter prefix, then the send second (mod 0x10000) and
-- the sender's message serial in hex, 8 characters in all. A receiver remembers a finished token for two minutes
-- (Settle), and a serial starts again at 1 after /reload, so the clock part keeps a reloaded sender's new tokens
-- from repeating its old ones and being dropped as duplicates.
function Wire.Token(prefix, serial, now)
    addon.Check(type(prefix) == "string" and #prefix <= 1 and not prefix:find("%W"), "Fragment token prefix is invalid")
    local digits = 4 - #prefix
    return string.format("%s%04x%0" .. digits .. "x", prefix, math.floor(tonumber(now) or 0) % 0x10000,
        math.floor(tonumber(serial) or 0) % 16 ^ digits)
end

-- "whole", text | "fragment", token, index, total, payload | nil, reason
function Wire.Classify(packet)
    if type(packet) ~= "string" or #packet == 0 or #packet > Wire.PACKET_LIMIT then
        return nil, "Packet size is out of range"
    end
    if packet:find("[^ -~]") then return nil, "Packet is not printable ASCII" end
    if packet:byte(1) == 123 then return "whole", packet end
    local token, index, total, payload = packet:match("^~(%w+)|(%d+)|(%d+)|(.+)$")
    if not token or #token > 8 or #index > 3 or #total > 3 then return nil, "Malformed fragment" end
    index, total = tonumber(index), tonumber(total)
    if total < 2 or total > Wire.MAX_FRAGMENTS or index < 1 or index > total then
        return nil, "Fragment index is out of range"
    end
    return "fragment", token, index, total, payload
end

local Assembler = {}
Assembler.__index = Assembler

-- clock() returns seconds. Memory is bounded: a few messages per sender, a few overall, and each one
-- expires when idle or after a hard lifetime.
function Wire.Assembler(clock, options)
    options = options or {}
    return setmetatable({
        clock = clock, idle = options.idle or 45, lifetime = options.lifetime or 300,
        perSender = options.perSender or 4, capacity = options.capacity or 12,
        pending = {}, finished = {}, drops = {}
    }, Assembler)
end

local function count(self, reason)
    self.drops[reason] = (self.drops[reason] or 0) + 1
end

function Assembler:Prune()
    local now, remembered = self.clock(), 0
    for key, record in pairs(self.pending) do
        if now - record.last > self.idle or now - record.first > self.lifetime then
            self.pending[key] = nil
            count(self, "expired")
        end
    end
    for key, expires in pairs(self.finished) do
        if now >= expires then self.finished[key] = nil else remembered = remembered + 1 end
    end
    if remembered > 64 then self.finished = {} end
end

function Assembler:Settle(key, reason)
    self.pending[key] = nil
    self.finished[key] = self.clock() + 120
    if reason then count(self, reason) end
end

-- Returns the finished message text, or nil with "partial", "duplicate" or "rejected" and a reason.
function Assembler:Feed(sender, packet)
    if type(sender) ~= "string" or sender == "" then
        count(self, "malformed")
        return nil, "rejected", "sender"
    end
    local kind, token, index, total, payload = Wire.Classify(packet)
    if not kind then
        count(self, "malformed")
        return nil, "rejected", token
    end
    if kind == "whole" then return token end
    self:Prune()
    local key = sender .. "\n" .. token
    if self.finished[key] then return nil, "duplicate" end
    local record = self.pending[key]
    if record then
        if record.total ~= total then
            self:Settle(key, "conflict")
            return nil, "rejected", "conflict"
        end
        local existing = record.parts[index]
        if existing == payload then return nil, "duplicate" end
        if existing then
            self:Settle(key, "conflict")
            return nil, "rejected", "conflict"
        end
    else
        local mine, overall, oldestKey, oldest = 0, 0
        for otherKey, other in pairs(self.pending) do
            overall = overall + 1
            if other.sender == sender then
                mine = mine + 1
                if not oldest or other.first < oldest then oldestKey, oldest = otherKey, other.first end
            end
        end
        if mine >= self.perSender then
            self.pending[oldestKey] = nil
            overall = overall - 1
            count(self, "evicted")
        end
        if overall >= self.capacity then
            count(self, "overflow")
            return nil, "rejected", "overflow"
        end
        local now = self.clock()
        record = {sender = sender, total = total, parts = {}, count = 0, bytes = 0, first = now, last = now}
        self.pending[key] = record
    end
    record.parts[index] = payload
    record.count, record.bytes, record.last = record.count + 1, record.bytes + #payload, self.clock()
    if record.bytes > Wire.MAX_MESSAGE then
        self:Settle(key, "overflow")
        return nil, "rejected", "overflow"
    end
    if record.count < record.total then return nil, "partial" end
    local pieces = {}
    for position = 1, record.total do pieces[position] = record.parts[position] end
    self:Settle(key)
    return table.concat(pieces)
end

function Assembler:Pending()
    local total = 0
    for _ in pairs(self.pending) do total = total + 1 end
    return total
end

function Assembler:Reset()
    self.pending, self.finished = {}, {}
end

addon.Wire = Wire
