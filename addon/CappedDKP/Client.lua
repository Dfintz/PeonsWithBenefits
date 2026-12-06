-- SPDX-License-Identifier: Apache-2.0
-- Original client boundary. No game-derived value is inspected before the secret check.
local _, addon = ...
local Client = {}
local lastRosterRequest

local function read(label, fn, ...)
    if type(fn) ~= "function" then return nil, label .. " is unavailable" end
    if type(issecretvalue) ~= "function" then
        return nil, label .. " cannot be safely inspected: issecretvalue is unavailable"
    end
    local ok, a, b, c, d = pcall(fn, ...)
    if not ok then return nil, label .. " failed: " .. tostring(a) end
    for i = 1, 4 do
        local value = select(i, a, b, c, d)
        local checked, secret = pcall(issecretvalue, value)
        if not checked then return nil, label .. " secret-value check failed: " .. tostring(secret) end
        if secret then return nil, label .. " returned a secret value" end
    end
    return {a, b, c, d}
end

function Client.Clock()
    local values, reason = read("GetServerTime", GetServerTime)
    addon.Check(values, reason)
    return addon.Integer(values[1], "Readable server time", 0)
end

Client.Read = read

local weaponSlots = {
    INVTYPE_WEAPON = true, INVTYPE_2HWEAPON = true, INVTYPE_WEAPONMAINHAND = true,
    INVTYPE_WEAPONOFFHAND = true, INVTYPE_RANGED = true, INVTYPE_RANGEDRIGHT = true, INVTYPE_THROWN = true
}

-- Equip slot and item class, from the instant item API or the cached item info; nil when unreadable. Forever declares
-- these only as C_Item functions (build 70790 export); the globals are for other clients. A table of sources, so a
-- missing function cannot end the list early.
local function itemType(itemID)
    local function capture(ok, ...) return ok, select("#", ...), {...} end
    local function readAll(fn)
        if type(fn) ~= "function" or type(issecretvalue) ~= "function" then return nil end
        local ok, count, results = capture(pcall(fn, itemID))
        if not ok then return nil end
        for i = 1, count do
            local checked, secret = pcall(issecretvalue, results[i])
            if not checked or secret then return nil end
        end
        return results
    end
    local api = type(C_Item) == "table" and C_Item or {}
    -- Function, equip slot position, item class position.
    local sources = {{api.GetItemInfoInstant, 4, 6}, {GetItemInfoInstant, 4, 6},
        {api.GetItemInfo, 9, 12}, {GetItemInfo, 9, 12}}
    for _, source in ipairs(sources) do
        local values = readAll(source[1])
        if values and type(values[source[2]]) == "string" then return values[source[2]], values[source[3]] end
    end
end

-- Automatic price class: weapon, trinket or normal (other gear). nil when the type is unreadable or the item cannot
-- be equipped (tier tokens, quest items): the Loot Master then picks the price, so a token is never priced as normal.
function Client.ItemPriceClass(itemID)
    if type(itemID) ~= "number" or itemID < 1 or itemID ~= math.floor(itemID) then return nil end
    local slot, class = itemType(itemID)
    if not slot or slot == "" or slot == "INVTYPE_NON_EQUIP_IGNORE" then return nil end
    if slot == "INVTYPE_TRINKET" then return "trinket" end
    if class == 2 or weaponSlots[slot] then return "weapon" end
    return "normal"
end

-- Display name only. The practice stand-in has no client item data, so a practice ledger names it here;
-- otherwise the client's cached name, or nil plus the read problem when there is none yet.
function Client.ItemName(itemID, practice)
    local Practice = addon.Practice
    if practice and Practice and itemID == Practice.ITEM then return Practice.ITEM_NAME end
    local api = type(C_Item) == "table" and C_Item or {}
    local values, reason = read("GetItemNameByID", api.GetItemNameByID, itemID)
    if values and type(values[1]) == "string" and values[1] ~= "" then return values[1] end
    return nil, reason
end

-- Equippable items are certainly gear; anything else (tokens, quest items) is left to the Loot Master.
function Client.ItemIsGear(itemID)
    if type(itemID) ~= "number" then return nil end
    local slot = itemType(itemID)
    if slot and slot ~= "" and slot ~= "INVTYPE_NON_EQUIP_IGNORE" then return true end
    return nil
end

local WEEK = 7 * 24 * 60 * 60

local function fullName(name, second, realm)
    if type(name) ~= "string" or not name:match("%S") or type(realm) ~= "string" or not realm:match("%S") then
        return nil, "Full character identity or normalized realm is unavailable"
    end
    local problem
    if second ~= nil and second ~= "" then
        if type(second) ~= "string" then
            problem = "UnitFullName second result is not readable text"
        elseif second:gsub("[%s%-]", "") ~= realm:gsub("[%s%-]", "") then
            -- Some Forever builds split first name and surname, not name and realm.
            if name:sub(-#second - 1) ~= " " .. second then name = name .. " " .. second end
        end
    end
    return name .. "-" .. realm, problem
end

-- The player's normalized realm for Name-Realm: text; false when the client answers but names none (WoW: Forever
-- withholds it since build 1.60.1.71037); nil and why when it cannot be read (an error or a secret fails closed).
local function realmName()
    local values, reason = read("GetNormalizedRealmName", GetNormalizedRealmName)
    if not values then return nil, reason end
    local realm = values[1]
    if type(realm) == "string" and realm:match("%S") then return realm end
    return false
end

-- WoW: Forever calls a character "First Surname": UnitFullName gives the surname where other clients give the
-- realm, names are unique in the region, guild members' realms differ and guild or whisper names carry none.
-- A realm would make one character look different on each PC, so "plain" naming leaves it out. "realm" naming
-- (Name-Realm) stays where the second name value is the realm. Decided once, from the player's own name; nil
-- (and Name-Realm rules, failing closed) while the name or the realm cannot be read.
local naming

local function sameRealm(second, realm)
    return type(second) == "string" and type(realm) == "string"
        and second:gsub("[%s%-]", "") == realm:gsub("[%s%-]", "")
end

local function namingMode()
    if naming then return naming end
    local unique = read("RegionalUniqueNamesEnabled", RegionalUniqueNamesEnabled)
    if unique and unique[1] == true then naming = "plain"; return naming end
    local player = read("UnitFullName", UnitFullName, "player")
    local name, second = player and player[1], player and player[2]
    if type(name) ~= "string" or not name:match("%S") then return nil end
    local realm = realmName()
    if realm == nil then return nil end
    -- A withheld realm, or a name already joined with its surname (Name-Realm names hold no space): Forever.
    if realm == false or name:find(" ", 1, true) then naming = "plain"
    elseif type(second) == "string" and second:match("%S") and not sameRealm(second, realm) then naming = "plain"
    else naming = "realm" end
    return naming
end

-- "First Surname" from the names Forever gives: a split surname, a name with a "-Realm" part, or "First-Surname".
-- Realm parts carry digits ("CAMWOWEU5Realm7PvE"); surnames don't.
local function plainName(name, surname)
    if type(name) ~= "string" then return nil end
    name = name:gsub("%s+", " "):match("^ ?(.-) ?$")
    if name == "" or name:find("[%c|]") then return nil end
    local base, rest = name:match("^([^%-]+)%-(.*)$")
    if base then
        local second = rest:match("^[^%-]*")
        if not base:find(" ", 1, true) and second ~= "" and not second:find("%d") then
            base = base .. " " .. second
        end
        name = base:match("^ ?(.-) ?$")
        if name == "" then return nil end
    end
    if type(surname) == "string" then
        surname = surname:match("^%s*(.-)%s*$")
        if surname ~= "" and not surname:find("[%d%s%-%c|]") and name:sub(-#surname - 1) ~= " " .. surname then
            name = name .. " " .. surname
        end
    end
    return name
end

-- A unit's two name values as a plain name; a second value equal to the readable realm is a realm, not a surname.
local function plainUnit(name, second)
    if sameRealm(second, realmName()) then second = nil end
    return plainName(name, second)
end

-- This client's own character, or nil and why not.
local function playerName()
    local identity, reason = read("UnitFullName", UnitFullName, "player")
    if not identity then return nil, reason end
    if type(identity[1]) ~= "string" or not identity[1]:match("%S") then
        return nil, "The game has not reported your character name yet; type /reload"
    end
    if namingMode() == "plain" then
        local name = plainUnit(identity[1], identity[2])
        if name then return name end
        return nil, "Your character name is not readable text"
    end
    local realm, realmReason = realmName()
    if not realm then return nil, realmReason or "The game reports no realm for your character" end
    return fullName(identity[1], identity[2], realm)
end

-- A guild roster name in this client's naming: plain on Forever; elsewhere Name-Realm, adding the realm the
-- roster leaves out. nil when it cannot be named.
local function rosterName(name, realm)
    if type(name) ~= "string" or not name:match("%S") then return nil end
    if namingMode() == "plain" then return plainName(name) end
    if name:find("-", 1, true) then return name end
    realm = realm or realmName()
    if not realm then return nil end
    return name .. "-" .. realm
end

-- A name from chat, an addon message or a typed command, in this client's naming. Plain naming drops a realm part
-- and reads "First-Surname"; elsewhere the text is kept exactly. nil when unreadable.
function Client.SenderName(name)
    if namingMode() == "plain" then return plainName(name) end
    return name
end

local function truthy(label, fn, ...)
    local values = read(label, fn, ...)
    return values ~= nil and values[1] ~= nil and values[1] ~= false
end

-- Form suggestions only: every helper returns nil instead of guessing when the client value is unreadable.
function Client.UnitCharacter(unit)
    local identity = read("UnitFullName", UnitFullName, unit)
    if not identity then return nil end
    if namingMode() == "plain" then return plainUnit(identity[1], identity[2]) end
    local realm = realmName()
    if not realm then return nil end
    local actor, problem = fullName(identity[1], identity[2], realm)
    if problem then return nil end
    return actor
end

function Client.TargetCharacter()
    if not truthy("UnitExists", UnitExists, "target") or not truthy("UnitIsPlayer", UnitIsPlayer, "target") then
        return nil
    end
    return Client.UnitCharacter("target")
end

function Client.GroupCharacters()
    local names, seen, missing = {}, {}, 0
    local function add(unit)
        local name = Client.UnitCharacter(unit)
        if not name then missing = missing + 1
        elseif not seen[name] then seen[name], names[#names + 1] = true, name end
    end
    local count = read("GetNumGroupMembers", GetNumGroupMembers)
    local total = count and count[1]
    if type(total) ~= "number" or total ~= math.floor(total) or total < 0 then total = 0 end
    total = math.min(total, 40)
    if total > 0 and truthy("IsInRaid", IsInRaid) then
        for index = 1, total do add("raid" .. index) end
    else
        add("player")
        for index = 1, math.min(total - 1, 4) do add("party" .. index) end
    end
    if #names == 0 then
        local me = Client.UnitCharacter("player")
        if me then names[1] = me end
    end
    table.sort(names)
    return names, missing
end

-- true for a connected member of the current group, false when the character is not in the group or is
-- disconnected, nil when the group or its connection state cannot be read.
function Client.GroupConnected(character)
    if type(character) ~= "string" then return nil end
    local count = read("GetNumGroupMembers", GetNumGroupMembers)
    local total = count and count[1]
    if type(total) ~= "number" or total < 0 or total ~= math.floor(total) or total > 40 then return nil end
    local raid = read("IsInRaid", IsInRaid)
    if not raid or type(raid[1]) ~= "boolean" then return nil end
    local units = {}
    if total > 0 and raid[1] then
        for index = 1, total do units[#units + 1] = "raid" .. index end
    else
        units[1] = "player"
        for index = 1, math.min(math.max(total - 1, 0), 4) do units[#units + 1] = "party" .. index end
    end
    local unreadable = false
    for _, unit in ipairs(units) do
        local name = Client.UnitCharacter(unit)
        if name == character then
            local state = read("UnitIsConnected", UnitIsConnected, unit)
            if state and type(state[1]) == "boolean" then return state[1] end
            return nil
        elseif not name then
            unreadable = true
        end
    end
    if unreadable then return nil end
    return false
end

function Client.GroupRosterSnapshot()
    local snapshot = {characters = {}, complete = false}
    local count, countIssue = read("GetNumGroupMembers", GetNumGroupMembers)
    if not count or type(count[1]) ~= "number" or count[1] < 0
        or count[1] ~= math.floor(count[1]) or count[1] > 40 then
        snapshot.issue = countIssue or "Group size is unavailable or invalid"
        return snapshot
    end
    local raid, raidIssue = read("IsInRaid", IsInRaid)
    if not raid or type(raid[1]) ~= "boolean" then
        snapshot.issue = raidIssue or "Raid or party state is unreadable"
        return snapshot
    end
    local total = count[1]
    local expected = total > 0 and total or 1
    local missing, seen = 0, {}
    local playerPosition = read("UnitPosition", UnitPosition, "player")
    local playerMap = playerPosition and playerPosition[4]
    if type(playerMap) ~= "number" or playerMap <= 0 or playerMap ~= math.floor(playerMap) then
        playerMap = nil
    end
    local function add(unit)
        local character = Client.UnitCharacter(unit)
        if not character then
            missing = missing + 1
        elseif seen[character] then
            missing = missing + 1
        else
            seen[character] = true
            snapshot.characters[#snapshot.characters + 1] = character
            local facts = {character = character}
            local connected = read("UnitIsConnected", UnitIsConnected, unit)
            if connected and type(connected[1]) == "boolean" then facts.connected = connected[1] end
            local position = read("UnitPosition", UnitPosition, unit)
            local map = position and position[4]
            if type(map) == "number" and map > 0 and map == math.floor(map) and playerMap then
                facts.possibleBench = map ~= playerMap
            end
            snapshot.members[#snapshot.members + 1] = facts
        end
    end
    snapshot.members = {}
    if total > 0 and raid[1] then
        for index = 1, total do add("raid" .. index) end
    else
        add("player")
        for index = 1, math.min(math.max(total - 1, 0), 4) do add("party" .. index) end
    end
    table.sort(snapshot.characters)
    snapshot.missing = missing
    snapshot.complete = missing == 0 and #snapshot.characters == expected
    if not snapshot.complete then
        snapshot.issue = "Could not read every group member at the encounter"
    end
    return snapshot
end

function Client.CurrentRaid()
    local info = read("GetInstanceInfo", GetInstanceInfo)
    if not info or type(info[1]) ~= "string" or not addon.Rules then return nil end
    if not addon.Rules.RaidInfo(info[1]) then return nil end
    return addon.Rules.RaidKey(info[1])
end

function Client.SuggestWeek(state)
    local ok, now = pcall(Client.Clock)
    if not ok then return nil end
    local region = state and state.week and state.week.region
    if state and state.week and type(state.week.finish) == "number" then
        if now < state.week.finish then return nil end
        local start = state.week.finish
        for _ = 1, 520 do
            if now < start + WEEK then return {start = start, finish = start + WEEK, region = region} end
            start = start + WEEK
        end
        return nil
    end
    if not C_DateAndTime or type(C_DateAndTime.GetSecondsUntilWeeklyReset) ~= "function" then return nil end
    local values = read("C_DateAndTime.GetSecondsUntilWeeklyReset", C_DateAndTime.GetSecondsUntilWeeklyReset)
    local seconds = values and values[1]
    if type(seconds) ~= "number" or seconds <= 0 or seconds > WEEK or seconds ~= math.floor(seconds) then return nil end
    return {start = now + seconds - WEEK, finish = now + seconds, region = region}
end

-- A roster read counts as fresh only shortly after the client reported GUILD_ROSTER_UPDATE.
local FRESH_SECONDS = 120
local lastRosterUpdate
-- Counts roster updates, so a roster read can be reused until the next one (the clock has whole seconds only).
local rosterSerial = 0

function Client.NoteRosterUpdate()
    local ok, now = pcall(Client.Clock)
    if ok then lastRosterUpdate = now end
    rosterSerial = rosterSerial + 1
end

local function requestRoster(now)
    if lastRosterRequest and now - lastRosterRequest < 10 then return end
    local request = C_GuildInfo and type(C_GuildInfo.GuildRoster) == "function"
        and C_GuildInfo.GuildRoster or GuildRoster
    if type(request) ~= "function" then return end
    lastRosterRequest = now
    local ok, reason = pcall(request)
    if not ok then return "Guild roster refresh failed: " .. tostring(reason) end
end

local function readColumns(label, fn, columns, ...)
    if type(fn) ~= "function" then return nil, label .. " is unavailable" end
    if type(issecretvalue) ~= "function" then
        return nil, label .. " cannot be safely inspected: issecretvalue is unavailable"
    end
    local results = {pcall(fn, ...)}
    if not results[1] then return nil, label .. " failed: " .. tostring(results[2]) end
    local picked = {}
    for _, column in ipairs(columns) do
        local value = results[column + 1]
        local checked, secret = pcall(issecretvalue, value)
        if not checked then return nil, label .. " secret-value check failed: " .. tostring(secret) end
        if secret then return nil, label .. " returned a secret value" end
        picked[column] = value
    end
    return picked
end
Client.ReadColumns = readColumns

-- True only when the game calls the item a consumable (item class 0); nil for anything else or an unreadable class.
-- Forever declares C_Item.GetItemInfoInstant and no global GetItemInfoInstant; the global is for other clients.
function Client.ItemIsConsumable(itemID)
    if type(itemID) ~= "number" or itemID < 1 or itemID ~= math.floor(itemID) then return nil end
    local api = type(C_Item) == "table" and C_Item or {}
    for _, source in ipairs({{"C_Item.GetItemInfoInstant", api.GetItemInfoInstant},
        {"GetItemInfoInstant", GetItemInfoInstant}}) do
        if type(source[2]) == "function" then
            local values = readColumns(source[1], source[2], {6}, itemID)
            if values then return values[6] == 0 or nil end
        end
    end
    return nil
end

-- Rank definitions can include ranks that do not currently have a member.
function Client.GuildRankIndices()
    local ranks = {}
    local numRanks = read("GuildControlGetNumRanks", GuildControlGetNumRanks)
    if numRanks and type(numRanks[1]) == "number" and numRanks[1] >= 1 and numRanks[1] <= 20 then
        for index = 1, numRanks[1] do
            local rank = read("GuildControlGetRankName", GuildControlGetRankName, index)
            local name = rank and rank[1]
            if type(name) == "string" and name:match("%S") then ranks[name] = index - 1 end
        end
    end
    return ranks
end

-- Display-only roster for the Roster window. Notes are never kept; nothing here is journaled.
function Client.GuildRoster()
    local result = {members = {}, ranks = {}}
    local okNow, now = pcall(Client.Clock)
    if not okNow then result.issue = tostring(now); return result end
    result.readAt = now
    result.issue = requestRoster(now)
    result.fresh = lastRosterUpdate ~= nil and now >= lastRosterUpdate and now - lastRosterUpdate <= FRESH_SECONDS
    local count, reason = read("GetNumGuildMembers", GetNumGuildMembers)
    if not count or type(count[1]) ~= "number" or count[1] < 0
        or count[1] ~= math.floor(count[1]) or count[1] > 10000 then
        result.issue = result.issue or reason or "Guild roster count unavailable"
        return result
    end
    local realm
    if namingMode() ~= "plain" then
        realm = realmName()
        if not realm then
            result.issue = result.issue or "Guild realm unavailable"
            return result
        end
    end
    local rosterInfo = GetGuildRosterInfo
    if type(rosterInfo) ~= "function" and C_GuildInfo then rosterInfo = C_GuildInfo.GetGuildRosterInfo end
    local seenRank = {}
    for index = 1, count[1] do
        local row, rowReason = readColumns("GetGuildRosterInfo", rosterInfo, {1, 2, 3, 4, 5, 9}, index)
        local name = row and type(row[2]) == "string" and row[2]:match("%S") and rosterName(row[1], realm)
        if not name then
            result.issue = rowReason or "Some roster rows were unreadable"
        else
            result.members[#result.members + 1] = {
                name = name, rank = row[2],
                rankIndex = type(row[3]) == "number" and row[3] or nil,
                level = type(row[4]) == "number" and row[4] or nil,
                class = type(row[5]) == "string" and row[5] or nil,
                online = row[9] == true or row[9] == 1
            }
            if not seenRank[row[2]] then
                seenRank[row[2]] = true
                result.ranks[#result.ranks + 1] = {name = row[2], index = type(row[3]) == "number" and row[3] or 99}
            end
        end
    end
    for name, index in pairs(Client.GuildRankIndices()) do
        if not seenRank[name] then result.ranks[#result.ranks + 1] = {name = name, index = index} end
    end
    table.sort(result.ranks, function(a, b)
        if a.index ~= b.index then return a.index < b.index end
        return a.name < b.name
    end)
    table.sort(result.members, function(a, b) return a.name < b.name end)
    if count[1] == 0 then result.issue = result.issue or "Empty guild roster" end
    return result
end

-- Officer-note adapters for OfficerNotes.lua. UNVERIFIED on Forever: the Classic names, the officer note in
-- GetGuildRosterInfo column 8 and GuildRosterSetOfficerNote(index, text) are assumed, not observed.
local function guildFunction(name)
    if C_GuildInfo and type(C_GuildInfo[name]) == "function" then return C_GuildInfo[name], "C_GuildInfo." .. name end
    return _G[name], name
end

local function permission(name)
    local fn, label = guildFunction(name)
    local values, reason = read(label, fn)
    if not values then return false, reason end
    return values[1] == true or values[1] == 1, nil
end

function Client.OfficerNoteAccess()
    local canView, viewIssue = permission("CanViewOfficerNote")
    local canEdit, editIssue = permission("CanEditOfficerNote")
    return {canView = canView, canEdit = canEdit, issue = viewIssue or editIssue}
end

local function rosterInfoFunction()
    local rosterInfo = GetGuildRosterInfo
    if type(rosterInfo) ~= "function" and C_GuildInfo then rosterInfo = C_GuildInfo.GetGuildRosterInfo end
    return rosterInfo
end

local function noteRow(index, realm)
    local row, reason = readColumns("GetGuildRosterInfo", rosterInfoFunction(), {1, 8}, index)
    if not row then return nil, reason end
    if type(row[1]) ~= "string" or not row[1]:match("%S") then return nil, "Roster name unreadable" end
    if row[8] ~= nil and type(row[8]) ~= "string" then return nil, "Officer note unreadable" end
    local name = rosterName(row[1], realm)
    if not name then return nil, "Roster name unreadable" end
    return {index = index, name = name, note = row[8] or ""}
end

-- Officer notes with their 1-based roster index. Rows that cannot be read are counted, never guessed.
function Client.OfficerNotes()
    local result = {members = {}, unreadable = 0}
    local okNow, now = pcall(Client.Clock)
    if not okNow then result.failed = tostring(now); return result end
    result.issue = requestRoster(now)
    result.fresh = lastRosterUpdate ~= nil and now >= lastRosterUpdate and now - lastRosterUpdate <= FRESH_SECONDS
    local count, reason = read("GetNumGuildMembers", GetNumGuildMembers)
    if not count or type(count[1]) ~= "number" or count[1] < 1
        or count[1] ~= math.floor(count[1]) or count[1] > 10000 then
        result.failed = reason or "Guild roster count unavailable"
        return result
    end
    local realm
    if namingMode() ~= "plain" then
        local realmReason
        realm, realmReason = realmName()
        if not realm then
            result.failed = realmReason or "Guild realm unavailable"
            return result
        end
    end
    result.realm = realm
    for index = 1, count[1] do
        local row, rowReason = noteRow(index, realm)
        if row then result.members[#result.members + 1] = row
        else
            result.unreadable = result.unreadable + 1
            result.issue = result.issue or rowReason
        end
    end
    table.sort(result.members, function(a, b) return a.name < b.name end)
    return result
end

-- Re-reads one row immediately before a write so a moved row or an edited note is never overwritten.
function Client.OfficerNoteAt(index, realm)
    return noteRow(index, realm)
end

function Client.SetOfficerNote(index, text)
    local fn, label = guildFunction("GuildRosterSetOfficerNote")
    if type(fn) ~= "function" then return false, label .. " is unavailable" end
    local ok, reason = pcall(fn, index, text)
    if not ok then return false, label .. " failed: " .. tostring(reason) end
    return true
end

-- Class tokens for colouring names, learned from the guild roster and the current group. Display only:
-- kept for this session, never saved, synced or journaled. Unknown or unreadable classes stay uncoloured.
local classes, palette = {}, {}
local guildCount, guildReadAt, groupSize, groupReadAt
local CLASS_RETRY = 15

local function due(last, now) return not last or now < last or now - last >= CLASS_RETRY end

function Client.RememberClass(character, token)
    if type(character) == "string" and character:match("%S") and type(token) == "string" and token:match("^%u+$") then
        classes[character] = token
    end
end

-- A changed guild or group size is read at once; an unchanged one at most every CLASS_RETRY seconds.
-- An empty or unreadable roster starts no wait, so the update that brings the roster after login is read.
function Client.LearnClasses()
    local ok, now = pcall(Client.Clock)
    if not ok then return end
    local count = read("GetNumGuildMembers", GetNumGuildMembers)
    local total = count and count[1]
    if type(total) == "number" and total >= 1 and total <= 10000 and total == math.floor(total)
        and (total ~= guildCount or due(guildReadAt, now)) then
        local plain = namingMode() == "plain"
        local realm = not plain and realmName() or nil
        if plain or realm then
            guildCount, guildReadAt = total, now
            local rosterInfo = rosterInfoFunction()
            for index = 1, total do
                -- Column 11 is the class token on current clients; column 5 is the class name (English fallback).
                local row = readColumns("GetGuildRosterInfo", rosterInfo, {1, 5, 11}, index)
                local name = row and rosterName(row[1], realm)
                if name then
                    local token = type(row[11]) == "string" and row[11]:match("^%u+$")
                        or type(row[5]) == "string" and (row[5]:upper():gsub("[^%u]", "")) or nil
                    Client.RememberClass(name, token)
                end
            end
        end
    end
    local group = read("GetNumGroupMembers", GetNumGroupMembers)
    local size = group and group[1]
    if type(size) ~= "number" or size ~= math.floor(size) or size < 0 then size = 0 end
    size = math.min(size, 40)
    if size == groupSize and not due(groupReadAt, now) then return end
    groupSize, groupReadAt = size, now
    local units = {}
    if size > 0 and truthy("IsInRaid", IsInRaid) then
        for index = 1, size do units[#units + 1] = "raid" .. index end
    else
        units[1] = "player"
        for index = 1, math.min(size - 1, 4) do units[#units + 1] = "party" .. index end
    end
    for _, unit in ipairs(units) do
        local values = read("UnitClass", UnitClass, unit)
        if values then Client.RememberClass(Client.UnitCharacter(unit), values[2]) end
    end
end

local function shade(value) return type(value) == "number" and value >= 0 and value <= 1 end

-- r, g, b for a learned class, or nil. The client's class colour first, then the shared colour table.
function Client.ClassColor(character)
    local token = type(character) == "string" and classes[character]
    if not token then return nil end
    if palette[token] == nil then
        local color
        if type(C_ClassColor) == "table" then
            local values = read("C_ClassColor.GetClassColor", C_ClassColor.GetClassColor, token)
            color = values and values[1]
        end
        if type(color) ~= "table" and type(RAID_CLASS_COLORS) == "table" then color = RAID_CLASS_COLORS[token] end
        palette[token] = type(color) == "table" and shade(color.r) and shade(color.g) and shade(color.b)
            and {color.r, color.g, color.b} or false
    end
    local rgb = palette[token]
    if rgb then return rgb[1], rgb[2], rgb[3] end
end

function Client.GuildRanks()
    local snapshot = {ranks = {}}
    local now = Client.Clock()
    snapshot.readAt = now
    snapshot.fresh = lastRosterUpdate ~= nil and now >= lastRosterUpdate and now - lastRosterUpdate <= FRESH_SECONDS
    snapshot.issue = requestRoster(now)
    local count, reason = readColumns("GetNumGuildMembers", GetNumGuildMembers, {1})
    if not count or type(count[1]) ~= "number" or count[1] < 0
        or count[1] ~= math.floor(count[1]) or count[1] > 10000 then
        snapshot.issue = snapshot.issue or reason or "Guild roster count unavailable"
        return snapshot
    end
    local realm, realmReason
    if namingMode() ~= "plain" then
        realm, realmReason = realmName()
        if not realm then
            snapshot.issue = snapshot.issue or realmReason or "Guild realm unavailable"
            return snapshot
        end
    end
    for index = 1, count[1] do
        local rosterInfo = GetGuildRosterInfo
        if type(rosterInfo) ~= "function" and C_GuildInfo then rosterInfo = C_GuildInfo.GetGuildRosterInfo end
        local row, rowReason = readColumns("GetGuildRosterInfo (1-based index)", rosterInfo, {1, 2}, index)
        local character = row and type(row[2]) == "string" and row[2]:match("%S") and rosterName(row[1], realm)
        if not character then
            return {ranks = {}, issue = rowReason or "Incomplete readable guild ranks"}
        end
        if snapshot.ranks[character] then
            return {ranks = {}, issue = "Ambiguous guild identity; all accounts default to Trial"}
        end
        snapshot.ranks[character] = row[2]
    end
    if count[1] == 0 then snapshot.issue = "Empty guild roster" end
    return snapshot
end

-- The in-game Guild Master: true or false once the guild data has loaded, nil while it loads or cannot be read.
-- Only the Guild Master is offered guild setup; raiders' clients never need guild records.
function Client.IsGuildMaster()
    local leader = read("IsGuildLeader", IsGuildLeader)
    if not leader or type(leader[1]) ~= "boolean" then return nil end
    if leader[1] then return true end
    local inGuild = read("IsInGuild", IsInGuild)
    if inGuild and inGuild[1] == false then return false end
    -- Right after login the answer can be false before the guild roster arrives; ask for it and wait.
    local count = read("GetNumGuildMembers", GetNumGuildMembers)
    if count and type(count[1]) == "number" and count[1] > 0 then return false end
    local ok, now = pcall(Client.Clock)
    if ok then requestRoster(now) end
    return nil
end

-- This character's guild as a stable key, "club:<id>", from C_Club.GetGuildClubId. Forever declares that nilable and
-- RequiresClubsInitialized, so it can stay nil until INITIAL_CLUBS_LOADED. Otherwise nil and why: "unavailable" (no
-- API), "unreadable" (an error, a secret or an unexpected value), "none" (not in a guild) or "pending" (in a guild
-- the game hasn't reported yet). Records belong to a key, never to a guild name: two guilds can share a name.
function Client.GuildKey()
    local api = type(C_Club) == "table" and C_Club.GetGuildClubId
    if type(api) ~= "function" then return nil, "unavailable" end
    local values = read("C_Club.GetGuildClubId", api)
    if not values then return nil, "unreadable" end
    local id = values[1]
    if type(id) == "string" and #id <= 20 then
        local digits = id:match("^0*([1-9]%d*)$")
        if digits then return "club:" .. digits end
    -- Above the safe integer range two different club IDs can become the same Lua number.
    elseif type(id) == "number" and id >= 1 and id < 2^53 and id == math.floor(id) then
        return "club:" .. string.format("%.0f", id)
    end
    if id ~= nil then return nil, "unreadable" end
    local inGuild = read("IsInGuild", IsInGuild)
    if inGuild and inGuild[1] == false then return nil, "none" end
    return nil, "pending"
end

-- The guild's name, for display only: nil when unreadable.
function Client.GuildLabel()
    local values = read("GetGuildInfo", GetGuildInfo, "player")
    local name = values and values[1]
    if type(name) == "string" and name:match("%S") and #name <= 64 and not name:find("[%c|]") then return name end
end

-- The guild roster's names in this client's naming, read once per GUILD_ROSTER_UPDATE.
local members

local function memberKey(name)
    if type(name) ~= "string" or #name > 160 or name:find("[%c|]") then return nil end
    return rosterName(name)
end

local function readMembers()
    local result = {serial = rosterSerial, names = {}}
    local count = read("GetNumGuildMembers", GetNumGuildMembers)
    local total = count and count[1]
    if type(total) ~= "number" or total < 1 or total > 10000 or total ~= math.floor(total) then return result end
    local realm
    if namingMode() ~= "plain" then
        realm = realmName()
        if not realm then return result end
    end
    local rosterInfo, complete = rosterInfoFunction(), true
    for index = 1, total do
        local row = readColumns("GetGuildRosterInfo", rosterInfo, {1}, index)
        local name = row and rosterName(row[1], realm)
        if name then result.names[name] = true else complete = false end
    end
    result.complete = complete
    return result
end

-- True when the guild roster lists this character; false only when a fresh, complete roster read leaves them out;
-- nil when that can't be told (no roster update in the last two minutes, or an unreadable or empty read). Intake
-- refuses a sender only on false, so a stale roster never shuts out the guild.
function Client.GuildMember(name)
    local key = memberKey(name)
    local okNow, now = pcall(Client.Clock)
    if not key or not okNow then return nil end
    if not (lastRosterUpdate and now >= lastRosterUpdate and now - lastRosterUpdate <= FRESH_SECONDS) then
        requestRoster(now)
        return nil
    end
    if not members or members.serial ~= rosterSerial then members = readMembers() end
    if members.names[key] then return true end
    if members.complete then return false end
    return nil
end

function Client.WeeklyResetCheck(week)
    if not week or not C_DateAndTime or type(C_DateAndTime.GetSecondsUntilWeeklyReset) ~= "function" then
        return {available = false, reason = "C_DateAndTime.GetSecondsUntilWeeklyReset unavailable"}
    end
    local beforeOK, before = pcall(Client.Clock)
    if not beforeOK then return {available = false, reason = tostring(before)} end
    local values, reason = read("C_DateAndTime.GetSecondsUntilWeeklyReset",
        C_DateAndTime.GetSecondsUntilWeeklyReset)
    if not values or type(values[1]) ~= "number" or values[1] < 0
        or values[1] ~= math.floor(values[1]) then
        return {available = false, reason = reason or "Weekly reset API returned an invalid duration"}
    end
    local afterOK, after = pcall(Client.Clock)
    if not afterOK then return {available = false, reason = tostring(after)} end
    local lower, upper = week.finish - after, week.finish - before
    local matches = values[1] >= lower and values[1] <= upper
    return {available = true, matches = matches, seconds = values[1],
        expectedFrom = lower, expectedTo = upper, checkedAt = after}
end

function Client.Inspect()
    local status = { issues = {} }
    local function issue(message) status.issues[#status.issues + 1] = message end
    if type(issecretvalue) ~= "function" then
        issue("Secret-value guard unavailable; client API reads and writes are disabled")
    end
    local build, reason = read("GetBuildInfo", GetBuildInfo)
    if build then
        status.version, status.build, status.interface = build[1], build[2], build[4]
        if type(status.interface) ~= "number" or status.interface < 16000 or status.interface > 19999 then
            issue("This addon only loads on the WoW: Forever interface range 16000-19999")
        end
    else issue(reason) end
    local actor, problem = playerName()
    if problem then issue(problem) end
    status.actor, status.naming = actor, namingMode()
    local clockOK, clockReason = pcall(Client.Clock)
    if not clockOK then issue(tostring(clockReason)) end
    status.canWrite = #status.issues == 0 and type(issecretvalue) == "function"
    return status
end

function Client.Diagnostics(status, ledger)
    local rollHints=addon.Preferences and addon.Preferences.RollSuggestionsEnabled
        and addon.Preferences.RollSuggestionsEnabled()
    local lines = {
        "PwB Loot client diagnostics. " .. addon.NativeTested,
        "Version: " .. tostring(status.version or "unavailable"),
        "Build: " .. tostring(status.build or "unavailable"),
        "Interface: " .. tostring(status.interface or "unavailable"),
        "Writes: " .. (status.canWrite and "enabled by API checks only" or "disabled"),
        "Character identity: " .. (status.actor and "available (not included)" or "unavailable"),
        "Character names: " .. (status.naming == "plain" and "First Surname, no realm (WoW: Forever)"
            or status.naming == "realm" and "Name-Realm" or "not known yet"),
        "Secret-value guard: " .. (type(issecretvalue) == "function" and "available" or "unavailable; API reads and writes disabled"),
        "Journal: " .. (ledger and (#ledger.database.events .. " records loaded") or "unavailable"),
        ledger and Client.JournalSize(ledger) or "Journal size: unavailable",
        "Roll capture: manual confirmation required; chat hints "
            ..(rollHints and "enabled (client-format parser unverified)" or "off"),
        "Guild rank reader: "..((type(GetNumGuildMembers)=="function"
            and (type(GetGuildRosterInfo)=="function" or C_GuildInfo and type(C_GuildInfo.GetGuildRosterInfo)=="function"))
            and "1-based roster read user-verified on Forever 1.60.1; role mapping and sync UNVERIFIED"
            or "unavailable; retain verified journaled rank/cap"),
        "Player comms: opt-in addon whispers; native delivery UNVERIFIED",
        "Game UI: right-click menus " .. (addon.MemberMenu and addon.MemberMenu.NativeState() or "addon")
            .. "; Options > AddOns " .. addon.NativeUI.options .. "; window frames " .. addon.NativeUI.frames
            .. " (UNVERIFIED in game)",
        "Roster update event: " .. (lastRosterUpdate and "seen this session" or "not seen yet; role sync waits for a fresh read"),
        "Guild records: " .. (addon.Guilds and addon.Guilds.Describe() or "unavailable"),
        "Persistence: requires normal logout/reload and native verification"
    }
    local config = ledger and ledger.state.config
    if config and config.roleRanks then
        lines[#lines + 1] = "Rank role sync: " .. (config.roleSyncIssue or "last applied at entry " .. tostring(config.roleSyncEntry or "none"))
    end
    if ledger and ledger.state.week then
        local reset = ledger:WeeklyResetCheck(ledger.state.week)
        if not reset.available then lines[#lines+1] = "Weekly reset check: WARNING: " .. reset.reason
        elseif not reset.matches then
            lines[#lines+1] = "Weekly reset check: MISMATCH; reset-dependent writes are paused"
        else lines[#lines+1] = "Weekly reset check: agrees with recorded boundary" end
    end
    if ledger and ledger.practice then
        table.insert(lines, 1, "TEST MODE - temporary records; sync and capture are off; this is not an in-game test result")
    end
    for _, message in ipairs(status.issues) do lines[#lines + 1] = "ERROR: " .. message end
    for _, message in ipairs(addon.EventIssues) do lines[#lines + 1] = "WARNING: " .. message end
    return table.concat(lines, "\n")
end

-- Size of the exact JSON the snapshot check hashes, against the interactive hashing limit.
function Client.JournalSize(ledger)
    local ok, text = pcall(ledger.ExportJSON, ledger)
    if not ok then return "Journal size: unavailable (" .. tostring(text) .. ")" end
    local limit = addon.Snapshot and addon.Snapshot.SizeLimit() or 4 * 1024 * 1024
    local percent = math.floor(#text * 100 / limit + 0.5)
    return string.format("Journal size: %.1f KB JSON, %d%% of the %s snapshot-check limit%s",
        #text / 1024, percent, limit >= 1024 * 1024 and (limit / (1024 * 1024)) .. " MB" or (limit / 1024) .. " KB",
        percent >= 80 and " - WARNING: export a backup and plan an offline check" or "")
end

local rosterListeners = {}
function Client.OnRosterUpdate(callback)
    rosterListeners[#rosterListeners + 1] = callback
end

-- Called by the addon's event frame on GUILD_ROSTER_UPDATE.
function Client.RosterUpdated()
    Client.NoteRosterUpdate()
    for _, callback in ipairs(rosterListeners) do pcall(callback) end
end

addon.Client = Client
