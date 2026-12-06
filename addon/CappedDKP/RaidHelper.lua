-- SPDX-License-Identifier: Apache-2.0
-- Read-only comparison of an offline Raid-Helper snapshot with the local journal.
-- The journal is the record and Raid-Helper only mirrors it, so a difference means Raid-Helper is out of date.
-- Correcting it is done outside the game by tools\capped_dkp_raidhelper_push.py; nothing here writes anything.
-- The addon has no network access: tools\capped_dkp_raidhelper.py writes RaidHelperData.lua.
local _, addon = ...
local RaidHelper = {}

RaidHelper.FORMAT = "capped-dkp-raidhelper"
RaidHelper.VERSION = 1
local MAX_DKP, MAX_EVENTS, MAX_SIGNUPS, MAX_FACTS = 400, 120, 60, 200
local MAX_VALUE = 1000000
RaidHelper.limits = {dkp = MAX_DKP, events = MAX_EVENTS, signups = MAX_SIGNUPS, facts = MAX_FACTS}

local function finite(value)
    return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

local function whole(value)
    return finite(value) and value == math.floor(value)
end

-- Discord display names are controlled by other people: strip control codes and neutralise chat escapes.
local function clean(value, limit)
    if type(value) ~= "string" then return nil end
    value = value:gsub("[%c\127]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if #value > limit then
        local cut = limit
        while cut > 0 do
            local byte = value:byte(cut + 1)
            if not byte or byte < 0x80 or byte >= 0xC0 then break end
            cut = cut - 1
        end
        value = value:sub(1, cut)
    end
    value = value:gsub("|", "||")
    if value == "" then return nil end
    return value
end
RaidHelper.Clean = clean

local function discordID(value)
    return type(value) == "string" and value:match("^%d+$") ~= nil and #value >= 17 and #value <= 20
end

local function eventID(value)
    return type(value) == "string" and value:match("^%d+$") ~= nil and #value >= 1 and #value <= 24
end

local function count(value)
    return whole(value) and value >= 0 and value or nil
end

local function normalizeSignups(list, issues)
    local result, skipped = {}, 0
    if type(list) ~= "table" then return result, 0 end
    for _, entry in ipairs(list) do
        if #result >= MAX_SIGNUPS then skipped = skipped + 1
        elseif type(entry) == "table" and discordID(entry.userId) then
            result[#result + 1] = {
                userId = entry.userId, name = clean(entry.name, 40) or "unnamed",
                class = clean(entry.class, 24), spec = clean(entry.spec, 24),
                role = clean(entry.role, 24), status = clean(entry.status, 16)
            }
        else skipped = skipped + 1 end
    end
    if skipped > 0 then issues[#issues + 1] = skipped .. " sign-up row(s) were skipped as invalid or over the limit" end
    return result, skipped
end

-- Returns normalized data or nil plus a plain reason; never raises on hostile file content.
function RaidHelper.Normalize(bundle, now)
    if type(bundle) ~= "table" then return nil, "No Raid-Helper snapshot is installed." end
    if bundle.format ~= RaidHelper.FORMAT or bundle.version ~= RaidHelper.VERSION then
        return nil, "The Raid-Helper file is not a supported snapshot format."
    end
    if not count(bundle.generated) then return nil, "The Raid-Helper snapshot has no valid creation time." end
    local issues = {}
    local totals = type(bundle.totals) == "table" and bundle.totals or {}
    local data = {
        generated = bundle.generated, server = clean(tostring(bundle.server or ""), 24) or "unknown",
        dkp = {}, events = {}, facts = {}, issues = issues, omitted = {dkp = 0, events = 0, facts = 0}
    }
    if finite(now) then
        data.age = now - bundle.generated
        if data.age < -86400 then
            data.age = nil
            issues[#issues + 1] = "Snapshot time is in the future; treat its age as unknown."
        end
    end
    local dkpSeen, skipped = {}, 0
    if type(bundle.dkp) == "table" then
        for _, entry in ipairs(bundle.dkp) do
            if #data.dkp >= MAX_DKP then skipped = skipped + 1
            elseif type(entry) == "table" and discordID(entry.id) and finite(entry.value)
                and math.abs(entry.value) <= MAX_VALUE then
                local row = {id = entry.id, name = clean(entry.name, 40) or "unnamed", value = entry.value}
                data.dkp[#data.dkp + 1] = row
                dkpSeen[row.id] = (dkpSeen[row.id] or 0) + 1
            else skipped = skipped + 1 end
        end
        for _, row in ipairs(data.dkp) do row.duplicate = dkpSeen[row.id] > 1 or nil end
    end
    data.omitted.dkp = skipped + (count(totals.dkp)
        and math.max(0, totals.dkp - #data.dkp - skipped) or 0)
    if data.omitted.dkp > 0 then
        issues[#issues + 1] = data.omitted.dkp .. " balance row(s) are missing, invalid or over the limit"
    end
    table.sort(data.dkp, function(a, b)
        local left, right = a.name:lower(), b.name:lower()
        if left ~= right then return left < right end
        return a.id < b.id
    end)

    local eventSkipped = 0
    if type(bundle.events) == "table" then
        for _, entry in ipairs(bundle.events) do
            if #data.events >= MAX_EVENTS then eventSkipped = eventSkipped + 1
            elseif type(entry) == "table" and eventID(entry.id) and count(entry.start) then
                local signups = normalizeSignups(entry.signups, issues)
                data.events[#data.events + 1] = {
                    id = entry.id, title = clean(entry.title, 80) or "Untitled event",
                    start = entry.start, finish = count(entry["end"]), closing = count(entry.closing),
                    channel = clean(entry.channel, 40), leader = clean(entry.leader, 40),
                    signups = signups, signupTotal = count(entry.signupTotal) or #signups
                }
            else eventSkipped = eventSkipped + 1 end
        end
    end
    data.omitted.events = eventSkipped + (count(totals.events)
        and math.max(0, totals.events - #data.events - eventSkipped) or 0)
    if data.omitted.events > 0 then
        issues[#issues + 1] = data.omitted.events .. " event(s) are missing, invalid or over the limit"
    end
    table.sort(data.events, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.id < b.id
    end)

    local factSkipped = 0
    if type(bundle.facts) == "table" then
        for _, entry in ipairs(bundle.facts) do
            if #data.facts >= MAX_FACTS then factSkipped = factSkipped + 1
            elseif type(entry) == "table" and count(entry.time) and clean(entry.text, 160) then
                data.facts[#data.facts + 1] = {
                    source = clean(entry.source, 24) or "external", time = entry.time,
                    encounter = clean(entry.encounter, 60), text = clean(entry.text, 160)
                }
            else factSkipped = factSkipped + 1 end
        end
    end
    data.omitted.facts = factSkipped
    if factSkipped > 0 then issues[#issues + 1] = factSkipped .. " fact(s) were skipped as invalid or over the limit" end
    table.sort(data.facts, function(a, b)
        if a.time ~= b.time then return a.time < b.time end
        return a.text < b.text
    end)
    return data
end

function RaidHelper.AgeText(age)
    if not finite(age) then return "age unknown" end
    if age < 0 then age = 0 end
    local days, hours = math.floor(age / 86400), math.floor(age % 86400 / 3600)
    if days > 0 then return days .. "d " .. hours .. "h old" end
    if hours > 0 then return hours .. "h old" end
    return math.floor(age / 60) .. "m old"
end

local ATTENTION = {differs = 1, skipped = 2, fraction = 3, duplicate = 4, unlinked = 5, match = 6, absent = 7}
RaidHelper.stateLabels = {
    match = "Matches", differs = "Differs", skipped = "Won't push", fraction = "Not whole",
    duplicate = "Duplicate", unlinked = "Not linked", absent = "Not in snapshot"
}

local function firstCharacter(state, accountID)
    local names = {}
    for character, id in pairs(state.characters or {}) do
        if id == accountID then names[#names + 1] = character end
    end
    table.sort(names)
    return names[1]
end

local function suggestion(state, name, accountsByName, linkedAccounts)
    local candidates, found = {}, 0
    for _, character in ipairs(accountsByName[name:lower()] or {}) do
        local id = state.characters[character]
        if id and not linkedAccounts[id] and not candidates[id] then
            candidates[id] = character
            found = found + 1
        end
    end
    if found ~= 1 then return nil end
    local _, character = next(candidates)
    return character
end

-- Compare balances by shared Discord ID only. Names never link accounts; a name match is just a prompt.
-- "skipped" rows are the ones the push tool leaves alone by default; row.delta is Raid-Helper minus journal.
function RaidHelper.Reconcile(state, data)
    addon.Check(type(state) == "table" and type(data) == "table", "Reconcile needs a journal state and snapshot")
    local byDiscord, linkedAccounts, byName = {}, {}, {}
    for id, account in pairs(state.accounts or {}) do
        if account.discord then byDiscord[account.discord] = id; linkedAccounts[id] = true end
    end
    for character in pairs(state.characters or {}) do
        local short = character:match("^([^-]+)") or character
        local key = short:lower()
        byName[key] = byName[key] or {}
        byName[key][#byName[key] + 1] = character
    end
    for _, list in pairs(byName) do table.sort(list) end

    local rows, counts, listed = {}, {}, {}
    for _, entry in ipairs(data.dkp) do
        local row = {id = entry.id, name = entry.name, value = entry.value}
        local accountID = byDiscord[entry.id]
        listed[entry.id] = true
        if entry.duplicate then
            row.state, row.reason = "duplicate", "This Discord ID appears more than once in the snapshot; fix it in Raid-Helper."
        elseif not whole(entry.value) then
            row.state, row.reason = "fraction", "Raid-Helper holds a fraction; PwB Loot uses whole numbers."
        elseif not accountID then
            row.state, row.reason = "unlinked", "No journal account has this Discord ID."
            row.suggestion = suggestion(state, entry.name, byName, linkedAccounts)
        else
            local account = state.accounts[accountID]
            row.account, row.character = accountID, firstCharacter(state, accountID)
            row.balance = addon.Rules.Balance(account)
            row.delta = entry.value - row.balance
            if row.delta == 0 then
                row.state = "match"
            elseif account.departed then
                row.state, row.reason = "skipped", "Departed account; the push tool skips it by default."
            elseif row.balance < 0 then
                row.state, row.reason = "skipped",
                    "Negative journal balance; the push tool skips it by default (Raid-Helper's handling is unverified)."
            else
                row.state = "differs"
                row.reason = ("Journal %d, Raid-Helper %d: Raid-Helper is %d %s the journal. "
                    .. "The journal is the record; the push tool corrects Raid-Helper."):format(
                    row.balance, entry.value, math.abs(row.delta), row.delta < 0 and "below" or "above")
            end
        end
        counts[row.state] = (counts[row.state] or 0) + 1
        rows[#rows + 1] = row
    end
    local absent = {}
    for discord, accountID in pairs(byDiscord) do
        if not listed[discord] and not state.accounts[accountID].departed then
            absent[#absent + 1] = {
                id = discord, name = firstCharacter(state, accountID) or accountID, state = "absent",
                account = accountID, character = firstCharacter(state, accountID),
                balance = addon.Rules.Balance(state.accounts[accountID]),
                reason = "Linked in the journal but not listed in this snapshot."
            }
        end
    end
    for _, row in ipairs(absent) do rows[#rows + 1] = row; counts.absent = (counts.absent or 0) + 1 end
    table.sort(rows, function(a, b)
        if ATTENTION[a.state] ~= ATTENTION[b.state] then return ATTENTION[a.state] < ATTENTION[b.state] end
        local left, right = a.name:lower(), b.name:lower()
        if left ~= right then return left < right end
        return a.id < b.id
    end)
    counts.attention = (counts.differs or 0) + (counts.skipped or 0) + (counts.fraction or 0)
        + (counts.duplicate or 0) + (counts.unlinked or 0)
    return {rows = rows, counts = counts}
end

-- Sign-ups are Discord intentions. They are never attendance and never create or link an account.
function RaidHelper.Bundle()
    return addon.RaidHelperBundle
end

function RaidHelper.Load(now)
    return RaidHelper.Normalize(RaidHelper.Bundle(), now)
end

addon.RaidHelper = RaidHelper
