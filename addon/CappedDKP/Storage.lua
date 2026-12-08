-- SPDX-License-Identifier: Apache-2.0
-- Packing changes the SavedVariables envelope, never event or export identity.
local _, addon = ...
local Storage = {}

local function eventCount(database)
    addon.Check(type(database) == "table" and type(database.events) == "table",
        "Invalid saved journal; preserve the file and restore a backup")
    local count = 0
    for key in pairs(database.events) do
        addon.Integer(key, "Saved journal index", 1)
        addon.Check(key <= #database.events, "Saved journal has a gap; preserve the file")
        count = count + 1
    end
    addon.Check(count == #database.events, "Saved journal has a gap; preserve the file")
    return count
end

local function envelope(database, version)
    local result = {}
    for key, value in pairs(database) do
        if key ~= "events" then result[key] = value end
    end
    result.version, result.events = version, {}
    return result
end

function Storage.Pack(database)
    local count = eventCount(database)
    addon.Check(database.version == addon.Ledger.VERSION, "Unsupported saved journal; update the addon")
    local packed, raw = envelope(database, addon.Ledger.PACKED_VERSION), 0
    for id = 1, count do
        local event = database.events[id]
        addon.Check(type(event) == "table" and event.id == id and event.version == addon.Ledger.EVENT_VERSION,
            "Invalid journal sequence/version; original database retained")
        -- Enforce decode limits while encoding, rather than parsing the entire journal again at logout.
        local ok, text = pcall(addon.Ledger.EncodeJSON, event, true, addon.Wire.LIMITS)
        if ok then
            packed.events[id] = text
        else
            packed.events[id], raw = event, raw + 1
        end
    end
    return packed, raw
end

function Storage.Unpack(database)
    local count = eventCount(database)
    if database.version == addon.Ledger.VERSION then return database end
    addon.Check(database.version == addon.Ledger.PACKED_VERSION, "Unsupported saved guild journal; update the addon. Records preserved; no new guild ledger created.")
    local result = envelope(database, addon.Ledger.VERSION)
    for id = 1, count do
        local event = database.events[id]
        if type(event) == "string" then
            local reason
            event, reason = addon.Wire.Decode(event)
            addon.Check(event ~= nil, "Cannot decode saved event " .. id .. ": " .. tostring(reason)
                .. ". Database preserved unchanged")
        end
        addon.Check(type(event) == "table" and event.id == id and event.version == addon.Ledger.EVENT_VERSION,
            "Invalid saved event " .. id .. "; database preserved unchanged")
        result.events[id] = event
    end
    return result
end

-- A journal in a format this version can't read that never recorded anything. Only this case may be replaced
-- (by the Guild Master, after confirming); any journal with entries or extra fields stays preserved as it is.
function Storage.EmptyUnsupported(database)
    if type(database) ~= "table" then return false end
    local version = database.version
    if type(version) ~= "number" or version < 1 or version ~= math.floor(version)
        or version == addon.Ledger.VERSION or version == addon.Ledger.PACKED_VERSION then return false end
    if type(database.events) ~= "table" or next(database.events) ~= nil then return false end
    for key in pairs(database) do
        if key ~= "version" and key ~= "events" then return false end
    end
    return true
end

addon.Storage = Storage
