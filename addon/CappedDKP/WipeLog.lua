-- SPDX-License-Identifier: Apache-2.0
-- Bounded local log of boss wipes seen by this client. The journal has no wipe record,
-- so these entries are observations for the timeline only and never affect DKP.
local _, addon = ...
local Wipes = {}
local LIMIT = 100
local MAX_NAME = 120
Wipes.limit = LIMIT

local function validText(value)
    return type(value) == "string" and #value > 0 and #value <= MAX_NAME and not value:find("[%c|]")
end

local function whole(value, minimum)
    return type(value) == "number" and value == value and value == math.floor(value) and value >= minimum
end

local function valid(entry)
    if type(entry) ~= "table" or not whole(entry.time, 1) or not whole(entry.encounter, 0)
        or not whole(entry.boss, 1) or not validText(entry.name) or not addon.Rules.RaidInfo(entry.raid) then
        return false
    end
    return addon.Rules.BossName(entry.raid, entry.boss) == entry.name
end

local function key(entry) return entry.time .. ":" .. entry.encounter end

function Wipes.Initialize(report)
    local stored = CappedDKP_UI and CappedDKP_UI.wipes
    local entries, seen = {}, {}
    if stored ~= nil and type(stored) ~= "table" then
        report("Saved wipe log was invalid and has been ignored; the DKP journal was not changed.")
        stored = {}
    end
    local dropped = 0
    for index, entry in pairs(stored or {}) do
        if type(index) == "number" and valid(entry) and not seen[key(entry)] then
            seen[key(entry)] = true
            entries[#entries + 1] = {time = entry.time, encounter = entry.encounter, raid = entry.raid,
                boss = entry.boss, name = entry.name}
        else
            dropped = dropped + 1
        end
    end
    table.sort(entries, function(a, b)
        if a.time ~= b.time then return a.time < b.time end
        return a.encounter < b.encounter
    end)
    while #entries > LIMIT do table.remove(entries, 1); dropped = dropped + 1 end
    if dropped > 0 then
        report("Ignored or trimmed " .. dropped .. " saved wipe entries; the DKP journal was not changed.")
    end
    if CappedDKP_UI then CappedDKP_UI.wipes = entries end
    Wipes.entries = entries
end

-- Record one observed wipe of a known boss. Practice mode never records.
function Wipes.Record(encounterID, name, now, practice)
    if practice then return false, "Wipes are not recorded in TEST MODE" end
    local match = addon.Rules.MatchEncounter(name)
    if not match then return false, "Encounter is not a known Forever boss" end
    local entry = {time = now, encounter = encounterID, raid = match.raid, boss = match.boss, name = match.name}
    if not valid(entry) then return false, "Wipe observation was incomplete" end
    Wipes.entries = Wipes.entries or {}
    for _, existing in ipairs(Wipes.entries) do
        if key(existing) == key(entry) then return false, "Wipe already recorded" end
    end
    Wipes.entries[#Wipes.entries + 1] = entry
    while #Wipes.entries > LIMIT do table.remove(Wipes.entries, 1) end
    if CappedDKP_UI then CappedDKP_UI.wipes = Wipes.entries end
    return true
end

function Wipes.List(practice)
    if practice then return {} end
    local result = {}
    for _, entry in ipairs(Wipes.entries or {}) do
        result[#result + 1] = {time = entry.time, encounter = entry.encounter, raid = entry.raid,
            boss = entry.boss, name = entry.name}
    end
    return result
end

addon.WipeLog = Wipes
