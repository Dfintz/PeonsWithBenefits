-- SPDX-License-Identifier: Apache-2.0
-- Bounded, local-only encounter candidates. Confirmed attendance stays journal-backed.
local _, addon = ...
local Review = {}
local LIMIT = 10
local MAX_NAME = 120

local function validText(value, maxLength)
    return type(value) == "string" and #value > 0 and #value <= maxLength
        and not value:find("[%c|]")
end

local function validMember(member)
    return type(member) == "table" and validText(member.character, MAX_NAME)
        and (member.connected == nil or type(member.connected) == "boolean")
        and (member.possibleBench == nil or type(member.possibleBench) == "boolean")
end

local function validCandidate(candidate)
    if type(candidate) ~= "table" or not addon.Rules.RaidInfo(candidate.raid)
        or not validText(candidate.name, MAX_NAME) or not validText(candidate.raidName, MAX_NAME)
        or type(candidate.id) ~= "number" or candidate.id < 0 or candidate.id ~= math.floor(candidate.id)
        or type(candidate.boss) ~= "number" or candidate.boss < 1 or candidate.boss ~= math.floor(candidate.boss)
        or type(candidate.killed) ~= "number" or candidate.killed < 0 or candidate.killed ~= math.floor(candidate.killed)
        or type(candidate.groupComplete) ~= "boolean" or type(candidate.group) ~= "table"
        or #candidate.group > 40 or type(candidate.members) ~= "table" or #candidate.members > 40
        or type(candidate.weekStart) ~= "number" or candidate.weekStart < 0
        or candidate.weekStart ~= math.floor(candidate.weekStart)
        or type(candidate.expires) ~= "number" or candidate.expires <= candidate.weekStart
        or candidate.expires ~= math.floor(candidate.expires) then return false end
    for _, character in ipairs(candidate.group) do
        if not validText(character, MAX_NAME) then return false end
    end
    for _, member in ipairs(candidate.members) do
        if not validMember(member) then return false end
    end
    if candidate.groupIssue ~= nil and not validText(candidate.groupIssue, 240) then return false end
    return true
end

local function validSessionCandidate(candidate)
    if type(candidate) ~= "table" or not addon.Rules.RaidInfo(candidate.raid)
        or not validText(candidate.name, MAX_NAME) or not validText(candidate.raidName, MAX_NAME)
        or type(candidate.id) ~= "number" or candidate.id < 0 or candidate.id ~= math.floor(candidate.id)
        or type(candidate.boss) ~= "number" or candidate.boss < 1 or candidate.boss ~= math.floor(candidate.boss)
        or type(candidate.killed) ~= "number" or candidate.killed < 0 or candidate.killed ~= math.floor(candidate.killed)
        or type(candidate.groupComplete) ~= "boolean" or type(candidate.group) ~= "table"
        or #candidate.group > 40 or type(candidate.members) ~= "table" or #candidate.members > 40 then
        return false
    end
    for _, character in ipairs(candidate.group) do
        if not validText(character, MAX_NAME) then return false end
    end
    for _, member in ipairs(candidate.members) do
        if not validMember(member) then return false end
    end
    if candidate.groupIssue ~= nil and not validText(candidate.groupIssue, 240) then return false end
    return true
end

local function key(candidate)
    return table.concat({candidate.raid, candidate.id, candidate.killed}, ":")
end

local function prune(list, now, week)
    for i = #list, 1, -1 do
        local candidate = list[i]
        if not validCandidate(candidate) or now >= candidate.expires
            or candidate.weekStart ~= week.start or candidate.expires ~= week.finish then
            table.remove(list, i)
        end
    end
end

function Review.Initialize(report)
    local stored = CappedDKP_UI and CappedDKP_UI.encounterCandidates
    if stored ~= nil and type(stored) ~= "table" then
        report("Saved encounter review data was invalid and has been ignored; the DKP journal was not changed.")
        stored = {}
    elseif type(stored) ~= "table" then
        stored = {}
    end
    local entries = {}
    for index, candidate in pairs(stored) do
        if type(index) ~= "number" or index < 1 or index ~= math.floor(index) then
            report("Invalid saved encounter review key ignored; the DKP journal was not changed.")
        elseif validCandidate(candidate) then
            entries[#entries + 1] = {index=index,candidate=addon.Copy(candidate)}
        else
            report("Invalid saved encounter review entry ignored; the DKP journal was not changed.")
        end
    end
    table.sort(entries,function(a,b)
        if a.candidate.killed~=b.candidate.killed then return a.candidate.killed<b.candidate.killed end
        return a.index<b.index
    end)
    if #entries > LIMIT then
        report("Excess saved encounter review entries were trimmed; the DKP journal was not changed.")
    end
    local valid = {}
    for index = math.max(1,#entries-LIMIT+1),#entries do
        valid[#valid+1]=entries[index].candidate
    end
    CappedDKP_UI.encounterCandidates = valid
    Review.volatile = {}
    Review.pending = valid
end

function Review.List(state, now, practice)
    if practice then return {} end
    local week = type(state) == "table" and state.week
    if type(week) == "table" and type(week.start) == "number" and type(week.finish) == "number" then
        if type(now) == "number" then prune(Review.pending or {}, now, week) end
    end
    local result = {}
    if type(week) == "table" and type(week.start) == "number" and type(week.finish) == "number" then
        for _, candidate in ipairs(Review.pending or {}) do
            if candidate.weekStart == week.start and candidate.expires == week.finish then
                result[#result + 1] = candidate
            end
        end
    end
    for _, candidate in ipairs(Review.volatile or {}) do result[#result + 1] = candidate end
    return result
end

function Review.Add(candidate, state, practice)
    if practice or type(state) ~= "table" then return false, "Encounter capture is disabled in TEST MODE" end
    if not validSessionCandidate(candidate) then
        return false, "Encounter candidate was incomplete; use manual boss entry"
    end
    local week = state.week
    if type(week) ~= "table" or type(week.start) ~= "number" or type(week.finish) ~= "number"
        or week.finish <= candidate.killed or week.finish <= week.start then
        return false, "Weekly window is unavailable; candidate is session-only"
    end
    local saved = {
        id = candidate.id, name = candidate.name, raid = candidate.raid, raidName = candidate.raidName,
        boss = candidate.boss, killed = candidate.killed, group = addon.Copy(candidate.group),
        groupComplete = candidate.groupComplete, groupIssue = candidate.groupIssue,
        members = addon.Copy(candidate.members or {}), weekStart = week.start, expires = week.finish
    }
    if not validCandidate(saved) then return false, "Encounter candidate was incomplete; use manual boss entry" end
    prune(Review.pending or {}, candidate.killed, week)
    local candidateKey = key(saved)
    for _, item in ipairs(Review.pending or {}) do
        if key(item) == candidateKey then return false, "Encounter candidate already captured" end
    end
    while #Review.pending >= LIMIT do table.remove(Review.pending, 1) end
    Review.pending[#Review.pending + 1] = saved
    return true, saved.expires
end

function Review.Remove(candidate)
    local candidateKey = key(candidate)
    for _, list in ipairs({Review.pending or {}, Review.volatile or {}}) do
        for i = #list, 1, -1 do
            if key(list[i]) == candidateKey then table.remove(list, i); return true end
        end
    end
    return false
end

function Review.SetVolatile(candidate)
    if not validSessionCandidate(candidate) then return false end
    Review.volatile = Review.volatile or {}
    local candidateKey = key(candidate)
    for _, item in ipairs(Review.volatile) do
        if key(item) == candidateKey then return false end
    end
    while #Review.volatile >= LIMIT do table.remove(Review.volatile, 1) end
    Review.volatile[#Review.volatile + 1] = addon.Copy(candidate)
    return true
end

-- A captured kill counts for the recorded raid week only if it happened inside it; a kill after that week ended
-- waits until the new week is recorded.
function Review.InWeek(state, candidate)
    local week = type(state) == "table" and state.week
    return type(week) == "table" and candidate.killed >= week.start and candidate.killed < week.finish
end

-- Credit by hand, or another officer's confirmation arriving by sync, leaves the captured kill in place. It needs no
-- confirmation once its boss is credited in a run of its raid in the kill's week.
function Review.Credited(state, candidate)
    if not Review.InWeek(state, candidate) then return false end
    for _, run in pairs(state.runs or {}) do
        if run.week == state.week.start and run.raid == candidate.raid and run.bosses[candidate.boss] then
            return true
        end
    end
    return false
end

-- Manual boss credit is a fallback: this names why automatic kill capture cannot be relied on, or nil.
Review.detection = true
function Review.SetFallback(reason) Review.fallback = reason end
function Review.Fallback(practice)
    if practice then return "test mode" end
    if not Review.detection then return "this PC can't detect boss kills" end
    return Review.fallback
end

addon.EncounterReview = Review
