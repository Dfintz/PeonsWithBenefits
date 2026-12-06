-- SPDX-License-Identifier: Apache-2.0
-- Original guild policy reducer. All changes are replayed from the local journal.
local _, addon = ...
local Rules = {}
local Check, Text, Integer = addon.Check, addon.Text, addon.Integer
local WEEK = 7 * 24 * 60 * 60
local raidInfo = {
    Deeps = {name = "Barrow Deeps", size = 10, bosses = {
        "Deepscar Matriarch", "Khalith the Dreadspinner", "Elder Tangleclaw",
        "Well of Sorrow", "Amethrax", "Del'lynar Songwood", "Ravus and Darlissa", "Sonya Darkhallow"}},
    Hyjal = {name = "Hyjal Summit", size = 20, bosses = {
        "Bandalar", "Ancient of Decay", "Time-Lost Battalion", "Sylvestris Dusksong",
        "Old Gloomlurker", "Gharalis the Abyssal", "Kathris the Haunted", "Elder Minderel",
        "Anara Chillwind", "Tracker Stillwind", "Council of Thorns", "The Wild King", "Nythus the Dreambound"}},
    Onyxia = {name = "Onyxia's Lair", bosses = {"Onyxia"}}
}
local raidSizes = {Deeps = 8, Hyjal = 13, Onyxia = 1}
local raidAliases = {["Barrow Deeps"] = "Deeps", ["Hyjal Summit"] = "Hyjal", ["Onyxia's Lair"] = "Onyxia"}
local prices = { normal = {50, 10}, trinket = {75, 15}, token = {75, 15}, weapon = {100, 20} }
-- Guild decision: no price list. The Loot Master's client records one of these, read from the item type;
-- tier tokens cannot be told apart from other non-gear, so the Loot Master picks token.
local autoPrices = { weapon = {100, 20}, trinket = {75, 15}, token = {75, 15}, normal = {50, 10} }
local autoPriceNames = { weapon = "Weapon", trinket = "Trinket", token = "Tier token", normal = "Other gear" }
local handlers = {}

function Rules.RaidKey(name) return raidAliases[name] or name end
function Rules.RaidInfo(name) return raidInfo[Rules.RaidKey(name)] end
function Rules.BossName(raid, ordinal)
    local info = Rules.RaidInfo(raid)
    return info and info.bosses[ordinal]
end
function Rules.MatchEncounter(name)
    if type(name) ~= "string" then return nil end
    local found
    for key, info in pairs(raidInfo) do
        for ordinal, boss in ipairs(info.bosses) do
            if boss == name then
                if found then return nil end
                found = {raid = key, boss = ordinal, name = boss}
            end
        end
    end
    return found
end
function Rules.RaidNames()
    return {Deeps = raidInfo.Deeps.name, Hyjal = raidInfo.Hyjal.name, Onyxia = raidInfo.Onyxia.name}
end

function Rules.Empty()
    return {
        accounts = {}, characters = {}, specs = {}, config = nil, tier = nil, tierHistory = {},
        week = nil, raids = {}, runs = {}, plans = {}, awards = {}, drops = {}, loot = nil,
        teams = {}, lastTime = 0
    }
end

local function account(s, character)
    local id = s.characters[character]
    Check(id and s.accounts[id], "Unregistered character: " .. tostring(character))
    return s.accounts[id], id
end

-- Before 0.1.45 a Forever character was recorded as "First Surname-Realm", each client adding its own realm. A
-- realm part carries digits ("CAMWOWEU4Realm2PvP"); surnames don't, and Forever names are unique in the region, so
-- such a name and "First Surname" are one character. Journals are never rewritten, so role lists compare names
-- without that realm part. Any other difference, such as a realm without digits, still makes two characters.
local function characterKey(name)
    local base, realm = name:match("^([^%-]+)%-([^%-]+)$")
    if base and realm:find("%d") then return base end
    return name
end

local function sameCharacter(a, b)
    return a == b or type(a) == "string" and type(b) == "string" and characterKey(a) == characterKey(b)
end

-- The registered character a role list names: the name itself, or the name a pre-0.1.45 entry now has.
local function registeredName(s, name)
    if s.characters[name] ~= nil then return name end
    if type(name) ~= "string" then return nil end
    local key = characterKey(name)
    if s.characters[key] ~= nil then return key end
end

local function listed(s, permitted, character)
    for _, allowed in ipairs(permitted or {}) do
        local registered = registeredName(s, allowed)
        local id = registered and s.characters[registered]
        if sameCharacter(allowed, character) or (id and id == s.characters[character]) then return true end
    end
    return false
end

-- A guild rank belongs to one character, so a synced role never extends to that character's linked alts.
local function syncedListed(s, synced, character)
    for _, allowed in ipairs(synced or {}) do
        if sameCharacter(allowed, character) then
            local id = s.characters[character]
            return id ~= nil and s.accounts[id] ~= nil and not s.accounts[id].departed
        end
    end
    return false
end

-- Explicit role lists always count; rank-synced lists add to them and never include the leader.
local function role(s, character, name)
    if not s.config then return false end
    if name == "leader" then return listed(s, {s.config.leader}, character) end
    if listed(s, s.config[name], character) then return true end
    local synced = s.config.syncedRoles and s.config.syncedRoles[name]
    return synced ~= nil and syncedListed(s, synced, character)
end

local function requireRole(s, character, name)
    Check(role(s, character, name), "Required role: " .. name)
end

local function activeWeek(s, time)
    Check(s.week and time >= s.week.start and time < s.week.finish,
        "Set the actual shared weekly reset boundaries before continuing")
end

local function idle(s)
    Check(not s.loot, "Finish or cancel the current item before changing balances, status or setup")
end

local function points(a) return addon.Models.PointInfo.Attach(a.points) end
local function balance(a) return points(a):Balance() end

function Rules.Status(s, a)
    if not s.config or not s.config.membershipPolicy then return "legacy" end
    return a.membershipStatus or "trial"
end

function Rules.Cap(s, a)
    if addon.Rulesets and addon.Rulesets.Options(s) then
        local known = addon.Policy.Known(a)
        return known and addon.Rulesets.CapForStatus(s,known.status) or math.huge
    end
    if addon.Rulesets and addon.Rulesets.PWB(s) then return math.huge end
    if addon.Policy and addon.Policy.Active(s) then
        local known = addon.Policy.Known(a)
        if not known then return math.huge end
        -- PWB stores zero as its unlimited-cap sentinel; it is not a real cap
        -- when a later capped-profile rank read is temporarily unavailable.
        if known.cap == 0 then
            return math.min(s.config.cap, known.status == "full" and 280 or 100)
        end
        return known.cap
    end
    if not s.config.membershipPolicy then return s.config.cap end
    return math.min(s.config.cap, Rules.Status(s, a) == "full" and 280 or 100)
end

function Rules.Floor(s, a)
    if addon.Rulesets and addon.Rulesets.PWB(s) then return 0 end
    if not s.config.membershipPolicy then return -math.huge end
    return Rules.Status(s, a) == "full" and -100 or 0
end

function Rules.CanNeed(s, a)
    if addon.Rulesets and addon.Rulesets.PWB(s) then return addon.Policy.Known(a) ~= nil end
    if addon.Policy and addon.Policy.Active(s) then
        return addon.Policy.Known(a) and Rules.Status(s, a) == "full"
    end
    return not s.config.membershipPolicy or Rules.Status(s, a) == "full"
end

function Rules.WithinFloor(s, a, cost)
    return balance(a) - cost >= Rules.Floor(s, a)
end

local function membershipSnapshot(s, e)
    if addon.Policy and addon.Policy.Active(s) then return addon.Policy.Snapshot(s, e) end
    local snapshot = e.data.membershipSnapshot
    Check(type(snapshot) == "table" and type(snapshot.ranks) == "table",
        "Readable guild-rank snapshot required; unavailable ranks must be explicitly recorded")
    e.membership = e.membership or {}
    for id, a in pairs(s.accounts) do
        local rank = a.membershipCharacter and snapshot.ranks[a.membershipCharacter] or nil
        Check(rank == nil or type(rank) == "string", "Invalid guild rank")
        local status = rank and s.config.rankMappings[rank] or "trial"
        status = status or "trial"
        local oldStatus, oldCap = Rules.Status(s, a), a.activeCap or s.config.cap
        local newCap = math.min(s.config.cap, status == "full" and 280 or 100)
        local before, reserve = balance(a), a.points.reserve or 0
        Check(not s.loot or (oldStatus == status and oldCap == newCap),
            "Guild membership changed during this item; cancel and reopen before allocating")
        a.membershipStatus, a.membershipRank = status, rank
        a.membershipIssue = snapshot.issue
        a.points.reserve = reserve
        if before > newCap then
            a.points.reserve = reserve + before - newCap
        elseif newCap > oldCap and reserve > 0 then
            a.points.reserve = reserve - math.min(reserve, math.max(0, newCap - before))
        end
        a.activeCap = newCap
        local previous = e.membership[id]
        e.membership[id] = {
            character = a.membershipCharacter or "", rank = rank or "", status = status,
            previousCap = previous and previous.previousCap or oldCap, cap = newCap,
            previousBalance = previous and previous.previousBalance or before, balance = balance(a),
            previousReserve = previous and previous.previousReserve or reserve,
            reserve = a.points.reserve, issue = snapshot.issue or ""
        }
    end
end

local function member(s, character)
    local a, id = account(s, character)
    Check(not a.departed, "Account has departed; record its return first")
    return a, id
end

local function independent(s, checker, subject)
    requireRole(s, checker, "officers")
    local _, id = account(s, checker)
    Check(id ~= subject, "A different person's officer account must check this action")
end

local function recipientIsLM(s, id)
    local synced = s.config.syncedRoles and s.config.syncedRoles.lootmasters
    for _, list in ipairs({s.config.lootmasters or {}, synced or {}}) do
        for _, character in ipairs(list) do
            local registered = registeredName(s, character)
            if registered and s.characters[registered] == id then return true end
        end
    end
    return false
end

local syncableRoles = {"officers", "lootmasters", "raidleaders"}

-- A roster read may change synced roles only when it is fresh, complete and non-empty.
local function usableRoster(snapshot)
    if type(snapshot) ~= "table" or type(snapshot.ranks) ~= "table" then
        return false, "No recorded guild roster read"
    end
    if snapshot.issue then return false, "Guild roster read incomplete: " .. tostring(snapshot.issue) end
    if snapshot.fresh ~= true then return false, "Guild roster read was not fresh" end
    if next(snapshot.ranks) == nil then return false, "Guild roster read was empty" end
    return true
end

local function syncedFrom(s, ranks)
    local result = {}
    for _, name in ipairs(syncableRoles) do
        local wanted, list = {}, {}
        for _, rank in ipairs(s.config.roleRanks[name] or {}) do wanted[rank] = true end
        for character, rank in pairs(ranks) do
            local id = s.characters[character]
            if type(rank) == "string" and wanted[rank] and id and s.accounts[id]
                and not s.accounts[id].departed then
                list[#list + 1] = character
            end
        end
        table.sort(list)
        result[name] = list
    end
    return result
end

local function syncRoles(s, e)
    local c = s.config
    local snapshot = e.data.membershipSnapshot
    if not c or not c.roleRanks or next(c.roleRanks) == nil or s.loot or snapshot == nil then return end
    local ok, reason = usableRoster(snapshot)
    if not ok then
        c.roleSyncIssue = reason .. "; synced roles unchanged"
        return
    end
    c.syncedRoles = syncedFrom(s, snapshot.ranks)
    c.roleSyncIssue, c.roleSyncEntry = nil, e.id
end

-- Preview only: returns the synced lists a recorded read would produce, or nil and the reason.
function Rules.RoleSyncPreview(s, snapshot)
    if not s.config or not s.config.roleRanks or next(s.config.roleRanks) == nil then
        return nil, "No rank-to-role mapping approved"
    end
    local ok, reason = usableRoster(snapshot)
    if not ok then return nil, reason end
    return syncedFrom(s, snapshot.ranks)
end

function Rules.RoleSource(s, character, name)
    if not s.config then return nil end
    if name == "leader" then return listed(s, {s.config.leader}, character) and "explicit" or nil end
    if listed(s, s.config[name], character) then return "explicit" end
    local synced = s.config.syncedRoles and s.config.syncedRoles[name]
    if synced and syncedListed(s, synced, character) then return "synced" end
end

function Rules.RecipientIsLM(s, id)
    return s.config ~= nil and recipientIsLM(s, id)
end

local function checkedRecipient(s, id, checker)
    if recipientIsLM(s, id) then independent(s, checker, id) end
end

local function item(s, id)
    Integer(id, "Item ID", 1)
    if addon.Policy and addon.Policy.Active(s) then
        Check(s.tier and s.tier.locked, "Publish and lock the tier matrix first")
        return s.tier.items[id] or {category = "normal", rankOneSpecs = 0, unlisted = true}
    end
    Check(s.tier and s.tier.locked and s.tier.items[id], "Item missing from locked tier classification")
    return s.tier.items[id]
end

local function costs(info, s)
    local p = prices[info.category]
    local class = info.category
    if info.category ~= "token" and (info.category == "weapon"
        or (info.category == "trinket" and info.rankOneSpecs >= 1)
        or (info.category == "normal" and info.rankOneSpecs >= 3)) then
        class,p = "weapon",prices.weapon
    end
    local options = s and addon.Rulesets and addon.Rulesets.Options(s)
    if options then
        local key = class == "normal" and "other" or class == "token" and "trinket" or class
        return options[key.."Need"],options[key.."Greed"]
    end
    return p[1], p[2]
end

function Rules.Priority(a, cost)
    local value=balance(a)
    if value < 0 then return 5, value end
    local prior = next(a.needs) ~= nil
    if prior then return value >= cost and 3 or 4, value end
    return value >= cost and 1 or 2, value
end

function Rules.Costs(info, s) return costs(info,s) end
function Rules.AutoPrice(class, s)
    local price = autoPrices[class]
    if price then
        local need,greed = costs({category=class,rankOneSpecs=0},s)
        return need,greed,autoPriceNames[class]
    end
end
function Rules.ItemCostLabel(s, itemID, class)
    if not s or type(itemID) ~= "number" or itemID < 1 or itemID ~= math.floor(itemID) then
        return "PwB Loot price unavailable"
    end
    if autoPrices[class] then
        local need, greed, name = Rules.AutoPrice(class,s)
        return "PwB Loot price (" .. name .. "): Need " .. need .. " DKP; Greed " .. greed .. " DKP"
    end
    local tier = s.tier
    local automatic = "weapon " .. Rules.AutoPrice("weapon",s) .. ", trinket or tier token "
        .. Rules.AutoPrice("trinket",s) .. ", other " .. Rules.AutoPrice("normal",s) .. " Need"
    if not tier then
        return "PwB Loot price: set from the item type when the item opens (" .. automatic .. ")"
    end
    if not tier or not tier.locked then
        return "PwB Loot price unavailable: the tier is not locked"
    end
    local info = tier.items and tier.items[itemID]
    if not info and addon.Policy and addon.Policy.Active(s) then
        return "PwB Loot price: the Loot Master picks it when the item opens (" .. automatic .. ")"
    end
    if not info then return "PwB Loot price unavailable: item is not classified in this tier" end
    local need, greed = costs(info,s)
    return "Fixed PwB Loot price (" .. info.category .. "): Need " .. need .. " DKP; Greed " .. greed .. " DKP"
end
Rules.Account, Rules.Member, Rules.Balance = account, member, balance
Rules.RequireRole, Rules.ActiveWeek = requireRole, activeWeek
Rules.HasRole, Rules.Listed, Rules.Idle = role, listed, idle
Rules.SameCharacter, Rules.RegisteredName = sameCharacter, registeredName
Rules.CheckedRecipient = checkedRecipient
function Rules.RequireOverview(s, actor)
    Check(role(s,actor,"raidleaders") or role(s,actor,"lootmasters") or role(s,actor,"leader"),
        "Required role: raidleaders or lootmasters")
end

local function names(list, label)
    Check(type(list) == "table" and #list > 0, label .. " needs at least one character")
    local seen = {}
    for _, value in ipairs(list) do
        Text(value, label)
        Check(not seen[value], "Duplicate " .. label)
        seen[value] = true
    end
end

function handlers.setup(s, e, d)
    Check(not s.config, "Setup already exists; use logged administration commands")
    Integer(d.cap, "Adopted cap", 100)
    Check(d.membershipPolicy == nil or d.membershipPolicy == "membership-v1", "Unsupported membership policy")
    Check(d.rulesPolicy == nil or d.rulesPolicy == addon.Rulesets.CUSTOM_POLICY,
        "Unsupported initial guild rules; update the addon")
    Text(d.leader, "Guild Raid Leader")
    Check(d.leader == e.actor, "Initial setup must be recorded on the Guild Raid Leader's client")
    names(d.officers, "officers")
    names(d.lootmasters, "lootmasters")
    names(d.raidleaders, "raidleaders")
    s.config = {
        cap = d.cap, leader = d.leader, officers = d.officers,
        lootmasters = d.lootmasters, raidleaders = d.raidleaders,
        membershipPolicy = d.membershipPolicy,
        rankMappings = d.membershipPolicy and {Trial = "trial", Newcomer = "trial"} or nil
    }
    for raid, count in pairs(raidSizes) do
        s.raids[raid] = {count = count, farm = false, name = raidInfo[raid].name,
            size = raidInfo[raid].size, bossNames = addon.Copy(raidInfo[raid].bosses)}
    end
end

function handlers.roles(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Check(d.role == "officers" or d.role == "lootmasters" or d.role == "raidleaders"
        or d.role == "leader", "Unknown role")
    Text(d.reason, "Role-change reason")
    if d.role == "leader" then
        account(s, d.character)
        s.config.leader = d.character
    else
        names(d.names, "Role members")
        for _, name in ipairs(d.names) do account(s, name) end
        s.config[d.role] = d.names
    end
end

function handlers.cap(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Integer(d.value, "Adopted cap", 100)
    Text(d.reason, "Guild adoption record")
    if not s.config.membershipPolicy then
        for _, a in pairs(s.accounts) do
            Check(balance(a) <= d.value, "Balance above new cap; reconcile by logged correction first")
        end
    end
    s.config.cap = d.value
end

function handlers.policy(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Check(not s.config.membershipPolicy, "Membership policy already active")
    Text(d.reason, "Confirmed policy adoption and balance migration record")
    local oldCap = s.config.cap
    s.config.membershipPolicy = "membership-v1"
    s.config.rankMappings = {Trial = "trial", Newcomer = "trial"}
    s.config.cap = 280
    for _, a in pairs(s.accounts) do a.activeCap = oldCap end
end

function handlers.rankmap(s, e, d)
    idle(s)
    Check(role(s, e.actor, "leader") or role(s, e.actor, "officers"), "Required role: leader or officers")
    Check(s.config.membershipPolicy, "Adopt membership policy first")
    Text(d.rank, "Exact in-game guild rank")
    Check(d.status == "full" or d.status == "trial", "Status must be full or trial")
    Text(d.reason, "Guild rank mapping decision")
    s.config.rankMappings[d.rank] = d.status
end

function handlers.membership(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    Check(s.config.membershipPolicy, "Adopt membership policy first")
    local a, id = account(s, d.character)
    Check(s.characters[d.main] == id, "Membership character must belong to this shared account")
    Text(d.reason, "Designated membership character decision")
    a.membershipCharacter = d.main
end

function handlers.guildrefresh(s, e)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    Check(s.config.membershipPolicy, "Adopt membership policy first")
end

-- Leader-approved rank list per role; later fresh roster reads keep the synced list current.
function handlers.rolemap(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Check(s.config.membershipPolicy, "Adopt membership policy first")
    Check(d.role == "officers" or d.role == "lootmasters" or d.role == "raidleaders",
        "Rank sync covers officers, lootmasters or raidleaders; the guild leader is never synced")
    Check(type(d.ranks) == "table", "Guild rank list required; use - to stop syncing this role")
    local seen = {}
    for _, rank in ipairs(d.ranks) do
        Text(rank, "Exact in-game guild rank")
        Check(not seen[rank], "Duplicate guild rank")
        seen[rank] = true
    end
    Text(d.reason, "Rank-to-role approval record")
    s.config.roleRanks = s.config.roleRanks or {}
    s.config.syncedRoles = s.config.syncedRoles or {}
    if #d.ranks == 0 then
        s.config.roleRanks[d.role], s.config.syncedRoles[d.role] = nil, nil
    else
        -- Removing a rank fails closed: holders clear until a usable roster read syncs this role again.
        local kept = {}
        for _, rank in ipairs(d.ranks) do kept[rank] = true end
        for _, rank in ipairs(s.config.roleRanks[d.role] or {}) do
            if not kept[rank] then s.config.syncedRoles[d.role] = nil; break end
        end
        s.config.roleRanks[d.role] = addon.Copy(d.ranks)
    end
    if next(s.config.roleRanks) == nil then s.config.roleSyncIssue = nil end
end

function handlers.rotlist(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Check(s.tier and not s.tier.locked, "Publish the rot list before tier lock")
    Check(type(d.items) == "table", "Explicit published item list required")
    Text(d.evidence, "Published tier major-upgrade/catch-up list reference; guide selection is not inferred")
    s.tier.rotItems, s.tier.rotEvidence = {}, d.evidence
    for _, id in ipairs(d.items) do
        Integer(id, "Listed rot-prevention item", 1)
        Check(s.tier.items[id], "Classify each listed item first")
        s.tier.rotItems[id] = true
    end
end

function handlers.tier(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    Text(d.name, "Tier")
    Text(d.guide, "Published BiS guide")
    Text(d.phase, "Guide phase")
    Text(d.criteria, "Published main-spec eligibility criteria")
    Check(not s.tierHistory[d.name], "Use a new tier identifier; each tier's list is fixed")
    s.tierHistory[d.name] = true
    s.tier = {
        name = d.name, guide = d.guide, phase = d.phase, criteria = d.criteria,
        items = {}, locked = false
    }
end

function handlers.classify(s, e, d)
    idle(s)
    requireRole(s, e.actor, "officers")
    Check(s.tier and not s.tier.locked, "Classification is fixed after tier lock")
    Integer(d.item, "Item ID", 1)
    Check(prices[d.category], "Category must be normal, trinket, token or weapon")
    Integer(d.rankOneSpecs, "Number of specs ranked #1 by chosen phase guide", 0)
    Text(d.evidence, "Guide ranking evidence")
    s.tier.items[d.item] = {
        category = d.category, rankOneSpecs = d.rankOneSpecs, evidence = d.evidence
    }
end

function handlers.lock(s, e)
    requireRole(s, e.actor, "leader")
    Check(s.tier and not s.tier.locked and next(s.tier.items), "Configure a nonempty tier list first")
    s.tier.locked = true
end

function handlers.account(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    Text(d.id, "Account ID")
    Text(d.character, "Full character name")
    Text(d.spec, "Raiding class/spec")
    Check(not s.accounts[d.id], "Returning players must reuse their original account")
    Check(not s.characters[d.character], "Character is already registered")
    s.accounts[d.id] = {
        points = addon.Models.PointInfo:New(), needs = {}, credits = {}, departed = false,
        membershipCharacter = s.config.membershipPolicy and d.character or nil
    }
    s.characters[d.character] = d.id
    s.specs[d.character] = d.spec
end

function handlers.rosteradd(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local snapshot = e.data.membershipSnapshot
    Check(snapshot and snapshot.fresh == true and not snapshot.issue
        and type(snapshot.ranks) == "table" and next(snapshot.ranks) ~= nil,
        "Roster registration needs a fresh, complete, non-empty recorded guild read")
    Check(type(snapshot.ranks[d.character]) == "string",
        "Character is not present in the recorded guild roster")
    Text(d.character, "Full character name")
    Text(d.spec, "Manually selected class/spec")
    Text(d.reason, "Roster registration review")
    Check(#d.spec <= 120 and #d.reason <= 240, "Spec or review note is too long")
    Check(d.action == "new" or d.action == "alt", "Choose New, Alt-of or Skip")
    Check(not s.characters[d.character], "Character is already registered")
    if addon.Policy.Active(s) or d.checker ~= nil then
        local _, actorAccount = account(s, e.actor)
        independent(s, d.checker, d.account)
        Check(s.characters[d.checker] ~= actorAccount,
            "The confirming officer must be a different account from the Loot Master")
    end
    if d.action == "new" then
        Check(d.account == d.character, "A new account must use this exact character name")
        Check(not s.accounts[d.account], "Returning players must reuse their original account")
        s.accounts[d.account] = {
            points = addon.Models.PointInfo:New(), needs = {}, credits = {}, departed = false,
            membershipCharacter = s.config.membershipPolicy and d.character or nil
        }
    else
        Text(d.account, "Existing shared account")
        local target = s.accounts[d.account]
        Check(target and not target.departed, "Choose an active existing account for Alt-of")
    end
    s.characters[d.character] = d.account
    s.specs[d.character] = d.spec
end

function handlers.alt(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    Check(s.accounts[d.id], "Unknown account")
    Text(d.character, "Full character name")
    Text(d.spec, "Raiding class/spec")
    Check(not s.characters[d.character], "Cannot relink or merge existing account history")
    s.characters[d.character], s.specs[d.character] = d.id, d.spec
end

function handlers.battletag(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local a = account(s, d.character)
    Text(d.reason, "BattleTag mapping source or correction reason")
    Text(d.tag, "BattleTag")
    Check(d.tag == "-" or d.tag:match("^[^#%s%c|]+#%d+$"),
        "BattleTag must be Name#digits, or - to clear an incorrect mapping")
    a.battletag = d.tag ~= "-" and d.tag or nil
end

function handlers.discord(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local a, id = account(s, d.character)
    Text(d.reason, "Discord mapping source or correction reason")
    Text(d.id, "Discord member ID")
    Check(d.id == "-" or (d.id:match("^%d+$") and #d.id >= 17 and #d.id <= 20),
        "Discord member ID must be 17-20 digits as text, or - to clear")
    for otherID, other in pairs(s.accounts) do
        Check(d.id == "-" or otherID == id or other.discord ~= d.id,
            "Discord member ID is already mapped to another shared account; correct that mapping first")
    end
    a.discord = d.id ~= "-" and d.id or nil
end

function handlers.discordname(s, e, d)
    idle(s)
    requireRole(s,e.actor,"lootmasters")
    local a=account(s,d.character)
    Text(d.name,"Manually confirmed Discord name")
    Text(d.reason,"Discord name source/correction reason")
    Check(#d.name<=80 and not d.name:find("[|%c]"),"Discord name must be readable text, at most 80 bytes")
    a.discordName=d.name~="-" and d.name or nil
end

function handlers.spec(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    member(s, d.character)
    requireRole(s, d.approver, "raidleaders")
    Text(d.spec, "New raiding class/spec")
    Text(d.reason, "Raid Leader approval record")
    s.specs[d.character] = d.spec
end

function handlers.week(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    Integer(d.start, "Actual reset start", 0)
    Integer(d.finish, "Next actual reset", 0)
    Text(d.evidence, "Shared reset boundary verification")
    Check(d.finish - d.start == WEEK and e.time >= d.start and e.time < d.finish,
        "Shared weekly reset boundaries must be seven days apart and contain current server time")
    Check(not s.week or (d.start >= s.week.finish and e.time >= s.week.finish),
        "Cannot reset weekly status early or overlap reset periods")
    if addon.Policy and addon.Policy.Active(s) then
        Text(d.region, "Official game reset region")
        s.weeks = s.weeks or {}
    end
    s.week = { start = d.start, finish = d.finish, region = d.region }
    if s.weeks then s.weeks[d.start] = addon.Copy(s.week) end
    for _, a in pairs(s.accounts) do a.needs, a.credits = {}, {} end
    if addon.Policy and addon.Policy.Active(s) then
        for _, a in pairs(s.accounts) do
            a.creditWeeks = a.creditWeeks or {}
            a.creditWeeks[d.start] = a.credits
        end
    end
    for _, raid in pairs(s.raids) do
        if raid.pending and d.start >= raid.pending.effective then
            raid.farm, raid.pending = raid.pending.farm, nil
        end
    end
    if addon.Auction then addon.Auction.Decay(s, e) end
end

function handlers.farm(s, e, d)
    requireRole(s, e.actor, "leader")
    d.raid = Rules.RaidKey(d.raid)
    Check(s.raids[d.raid], "Unknown raid; use Deeps, Hyjal or Onyxia")
    Integer(d.effective, "Announced effective reset", 0)
    Check(d.effective >= e.time + WEEK, "Farm declaration requires at least one week's public notice")
    Check(type(d.farm) == "boolean", "Farm status must be true or false")
    Text(d.evidence, "Public farm announcement")
    s.raids[d.raid].pending = {
        effective = d.effective, farm = d.farm, evidence = d.evidence
    }
end

function handlers.run(s, e, d)
    idle(s)
    requireRole(s, e.actor, "raidleaders")
    activeWeek(s, e.time)
    d.raid = Rules.RaidKey(d.raid)
    Text(d.id, "Unique run ID")
    Text(d.group, "Weekly group ID")
    Text(d.evidence, "Published boss number mapping (final boss last)")
    Check(s.raids[d.raid] and not s.runs[d.id], "Unknown raid or reused run ID")
    s.runs[d.id] = {
        raid = d.raid, group = d.group, week = s.week.start,
        started = e.time, entry = e.id, bosses = {}, mapping = d.evidence,
        farm = s.raids[d.raid].farm, team = d.team
    }
end

local function currentRun(s, id)
    local run = s.runs[id]
    Check(run and run.week == s.week.start, "Unknown run or wrong weekly period")
    return run
end
Rules.CurrentRun = currentRun

function handlers.boss(s, e, d)
    idle(s)
    if d.encounterName then requireRole(s, e.actor, "officers")
    else requireRole(s, e.actor, "lootmasters") end
    activeWeek(s, e.time)
    local run = currentRun(s, d.run)
    local raid = s.raids[run.raid]
    Integer(d.boss, "Boss number", 1)
    Check(d.boss <= raid.count and not run.bosses[d.boss], "Boss number invalid or already credited in run")
    if d.encounterName then
        Text(d.encounterName, "Officer-confirmed Forever encounter name")
        Check(d.encounterName == Rules.BossName(run.raid, d.boss), "Confirmed encounter does not match run and boss number")
        Integer(d.encounterID, "Forever encounter ID", 1)
        Check(d.killed == d.encounterKilled, "Confirmation must preserve detected encounter time")
        Check(type(d.detectedPresent) == "table" and type(d.detectedPresentComplete) == "boolean",
            "Encounter review must preserve the event-time group snapshot and its completeness")
        local observed = {}
        for _, character in ipairs(d.detectedPresent) do
            Text(character, "Observed group member")
            Check(not observed[character], "Encounter snapshot contains a duplicate group member")
            observed[character] = true
        end
    end
    if addon.Policy.Active(s) then
        local _, actorAccount = account(s, e.actor)
        independent(s, d.checker, actorAccount)
    end
    names(d.present, "Present characters, including dead/disconnected; no bench")
    Text(d.evidence, "Presence verification")
    local seen = {}
    for _, character in ipairs(d.present) do
        local a, id = member(s, character)
        Check(not seen[id], "An account may receive only one credit per kill")
        seen[id] = true
        local credit = a.credits[run.raid]
        if not credit then
            credit = { group = run.group, bosses = {}, raw = 0 }
            a.credits[run.raid] = credit
        end
        if credit.group == run.group and not credit.bosses[d.boss] then
            local raw = d.boss == raid.count and 10 or 5
            local amount = raw
            if raid.farm then
                amount = math.ceil((credit.raw + raw) / 2) - math.ceil(credit.raw / 2)
            end
            credit.raw = credit.raw + raw
            credit.bosses[d.boss] = true
            points(a):Credit(amount, Rules.Cap(s, a))
            local complete = true
            for boss = 1, raid.count do
                if not credit.bosses[boss] then complete = false end
            end
            if complete and not credit.bonus and not raid.farm then
                points(a):Credit(5, Rules.Cap(s, a))
                credit.bonus = true
            end
        end
    end
    run.bosses[d.boss] = e.id
end

function handlers.drops(s, e, d)
    Rules.RequireOverview(s,e.actor)
    activeWeek(s,e.time)
    local run=addon.Policy and addon.Policy.Active(s) and s.runs[d.run] or currentRun(s,d.run)
    Check(run,"Unknown run")
    Integer(d.boss,"Boss number",1)
    Check(run.bosses[d.boss],"Credit this boss before recording its loot; confirm the correct source")
    Check(d.source=="manual" or d.source=="loot-window","Drop source must be manual or loot-window")
    Text(d.evidence,"Drop observation and duplicate check")
    Check(type(d.items)=="table" and #d.items>0 and #d.items<=100,"Record 1-100 item rows per batch")
    local count=0
    for _, row in ipairs(d.items) do
        Integer(row.item,"Dropped item ID",1)
        Integer(row.quantity,"Observed quantity",1)
        count=count+row.quantity
        Check(count<=200,"Batch exceeds 200 copies; split verified drops into smaller batches")
    end
    count=0
    for _, row in ipairs(d.items) do
        for _=1,row.quantity do
            local id=e.id.."-"..(count+1)
            -- IDs are independent of item/slot so identical item copies stay distinct.
            count=count+1
            s.drops[id]={id=id,item=row.item,run=d.run,boss=d.boss,source=d.source,
                entry=e.id,ordinal=count,void=false,tier=s.tier and s.tier.name}
        end
    end
end

function handlers.drop(s, e, d)
    handlers.drops(s,e,{run=d.run,boss=d.boss,source="manual",evidence=d.evidence,
        items={{item=d.item,quantity=d.quantity}}})
end

local function availableDrop(s, id)
    local drop=s.drops[id]
    Check(drop and not drop.void,"Unknown or voided drop")
    Check(not drop.banked, "Drop already disposed to the guild bank")
    for _, award in pairs(s.awards) do
        Check(award.drop~=id or award.reversed,"Drop already has an active recorded award")
    end
    return drop
end

function handlers.dropvoid(s, e, d)
    Rules.RequireOverview(s,e.actor)
    local drop=availableDrop(s,d.id)
    Check(not s.loot or s.loot.drop~=d.id,"Cancel the open item before voiding this drop")
    Text(d.reason,"Duplicate/mistaken drop observation correction")
    drop.void=true
end

function handlers.open(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    activeWeek(s, e.time)
    local v2 = addon.Policy and addon.Policy.Active(s)
    local run = v2 and s.runs[d.run] or currentRun(s, d.run)
    Check(run, "Unknown run")
    Check(run.bosses[d.boss], "Credit this boss before opening its loot")
    local info, need, greed
    if addon.Rulesets and addon.Rulesets.PWB(s) then
        Integer(d.item, "Item ID", 1)
        need, greed = 0, 0
    elseif d.price ~= nil then
        Integer(d.item, "Item ID", 1)
        Check(autoPrices[d.price], "Price must be weapon, trinket, token or normal (read from the item type)")
        need, greed = Rules.AutoPrice(d.price,s)
    else
        info = item(s, d.item)
        need, greed = costs(info,s)
    end
    if d.drop then
        local drop=availableDrop(s,d.drop)
        Check(drop.item==d.item and drop.run==d.run and drop.boss==d.boss,"Drop/open context mismatch")
    end
    Text(d.order, "Publicly announced item order")
    Check(d.major == nil or type(d.major) == "boolean", "Major upgrade must be yes or no")
    if v2 then
        Check(d.kind == "gear" or d.kind == "nongear", "Confirm actual item type: gear or nongear")
        Check(d.method == "master" or d.method == "equivalent",
            "Attest actual Master Loot/equivalent; if unavailable, pause for an approved process")
        Check(d.price ~= nil or not d.drop or not s.drops[d.drop].tier or s.drops[d.drop].tier == s.tier.name,
            "Drop belongs to a different tier; do not silently reclassify it")
        Text(d.order, "Before claims: game loot-window order, item-ID fallback")
        if d.kind == "nongear" then need, greed = 0, 0 end
    end
    -- The Loot Master's major-upgrade mark replaces the published matrix's major/catch-up row for priced gear.
    Check(not d.major or v2 and d.price ~= nil and d.kind == "gear",
        "Only gear with an item-type price can be marked a major upgrade")
    Check(d.needResolution==nil or d.needResolution=="balance-v1","Unsupported Need resolution policy")
    s.loot = {
        run = d.run, boss = d.boss, item = d.item, need = need, greed = greed, price = d.price,
        major = d.major, opened = e.id,
        tier = s.tier and s.tier.name, order = d.order, claims = {}, stage = "collect", drop=d.drop,
        needResolution=d.needResolution,
        greedPriority=d.greedPriority,
        ruleset = s.config.ruleset, kind = d.kind, method = d.method,
        matrixEntry = d.drop and s.drops[d.drop].entry or e.id,
        membershipPolicy=s.config.membershipPolicy,
        rotEligible=info and s.tier.rotItems and s.tier.rotItems[d.item] == true or false
    }
    if addon.Auction then addon.Auction.Open(s, s.loot) end
end

function handlers.opendrop(s, e, d)
    local drop=availableDrop(s,d.id)
    handlers.open(s,e,{run=drop.run,boss=drop.boss,item=drop.item,order=d.order,drop=d.id,
        needResolution=d.needResolution, greedPriority=d.greedPriority, kind=d.kind, method=d.method,
        price=d.price, major=d.major})
end

function handlers.claim(s, e, d)
    requireRole(s, e.actor, "lootmasters")
    activeWeek(s, e.time)
    local loot = s.loot
    Check(loot and loot.stage == "collect", "Claims are accepted only before the roll call")
    Check(not loot.auction, "This item is sold by blind auction: take bids, not Need or Greed claims")
    local _, id = member(s, d.character)
    Check(not loot.claims[id], "One claim/roll per person, including all alts")
    Check(d.mode == "need" or d.mode == "greed", "Claim must be need or greed")
    Check(type(d.mainSpecNeed) == "boolean" and type(d.duplicateTier) == "boolean",
        "Explicit main-spec and duplicate-tier checks are required")
    Text(d.evidence, "Published class/spec eligibility check and announcement")
    if d.mode == "need" then
        Check(Rules.CanNeed(s, s.accounts[id]), "Trials cannot claim Need; configure the designated character's guild rank")
        Check(d.mainSpecNeed and not d.duplicateTier, "Need requires a legitimate nonduplicate main-spec upgrade")
    else
        Check(not d.mainSpecNeed, "A legitimate main-spec upgrade cannot be claimed as Greed")
    end
    checkedRecipient(s, id, d.checker)
    local floorException = false
    if addon.Policy and addon.Policy.Active(s) then
        if loot.need > 0 or loot.greed > 0 then addon.Policy.RequirePaid(s, id, loot.run) end
        Check(not addon.Policy.Suspended(s, id, loot.run), "Account suspended from this raid's loot")
        if recipientIsLM(s, id) then
            independent(s, d.checker, s.characters[e.actor])
            independent(s, d.checker, id)
        end
        if loot.kind == "nongear" then
            Check(d.mode == "greed" and not d.mainSpecNeed, "Non-gear uses zero-cost /roll, not Need")
        elseif d.mode == "need" then
            if loot.price ~= nil and loot.major ~= nil then
                -- Opened with the Loot Master's yes/no major-upgrade mark: no published list applies and the mark
                -- alone sets the -200 floor. Items opened before the mark existed keep the matrix rules below.
                floorException = loot.major
            else
                local row = addon.Policy.Matrix(s, loot.item, s.specs[d.character], loot.matrixEntry)
                -- Auto-priced items have no published row by design; the explicit main-spec check above decides.
                if row or not loot.price then
                    Check(row and row.kind ~= "ineligible", "Published matrix must authorize this linked character/spec's Need")
                    floorException = row.kind == "major" or row.kind == "catchup"
                end
            end
        end
    end
    loot.claims[id] = {
        character = d.character, spec = s.specs[d.character], mode = d.mode,
        active = true, evidence = d.evidence, checker = d.checker,
        mainSpecNeed = d.mainSpecNeed, duplicateTier = d.duplicateTier,
        floorException = floorException
    }
end

function handlers.offer(s, e, d)
    -- Validate exactly the claim that an approved popup response will record.
    handlers.claim(addon.Copy(s), e, d)
    local _, id = account(s, d.character)
    s.loot.offers = s.loot.offers or {}
    s.loot.offers[id] = addon.Copy(d)
end

local function awardRecord(s, e, d, id, mode, cost, needStatus, loot)
    local a = s.accounts[id]
    points(a):AddSpent(cost)
    if needStatus then a.needs[e.id] = true end
    local involved = { [id] = true }
    for _, character in pairs({
        actor = e.actor, checker = d.checker, approval = d.approval,
        claimChecker = loot.claims[id] and loot.claims[id].checker
    }) do
        local _, person = account(s, character)
        involved[person] = true
    end
    s.awards[e.id] = {
        item = loot.item, account = id, cost = cost, need = needStatus, mode = mode,
        needPrice = loot.need, greedPrice = loot.greed, actor = e.actor, time = e.time,
        week = s.week.start, weekEnd = s.week.finish, tradeUntil = d.tradeUntil,
        run = loot.run, tier = loot.tier, checker = d.checker, reason = d.evidence,
        reversed = false, approval = d.approval, involved = involved, drop=loot.drop,
        matrixEntry = loot.matrixEntry, price = loot.price, major = loot.major
    }
end

Rules.AwardRecord = awardRecord

local function receipt(d, time)
    Text(d.evidence, "Actual in-game award confirmation (not a reservation)")
    Integer(d.tradeUntil, "Actual trade-window expiry (0 if not tradable)", 0)
    Check(d.tradeUntil == 0 or d.tradeUntil >= time, "Trade expiry must be current/future, or 0")
end

function handlers.award(s, e, d)
    requireRole(s, e.actor, "lootmasters")
    activeWeek(s, e.time)
    local loot = s.loot
    Check(loot and loot.stage == "ready" and loot.winner, "Resolve all roll calls first")
    local _, id = member(s, d.character)
    Check(loot.winner == id, "Only the resolved winner may receive this award")
    local claim = loot.claims[id]
    if loot.auction and loot.auction.profile == "pwb" then
        Check(claim.character == d.character, "Award the exact character whose bid was reviewed")
    end
    checkedRecipient(s, id, d.checker)
    receipt(d, e.time)
    if loot.auction then
        local cost, need = addon.Auction.AwardCost(s, loot, id)
        if addon.Policy and addon.Policy.Active(s) then
            addon.Policy.RequirePaid(s, id, loot.run)
            independent(s, d.checker, s.characters[e.actor])
            Check(s.characters[d.checker] ~= id, "Award checker must be uninvolved with the recipient")
        end
        loot.need, loot.greed = cost, cost
        awardRecord(s, e, d, id, "auction", cost, need, loot)
        s.awards[e.id].auction = {price = cost, bid = claim.bid, spec = claim.bidSpec, rule = loot.auction.rule}
        s.loot = nil
        return
    end
    if claim.mode == "greed" then
        Check(d.mainSpecNeed == false, "Repeat the award-time main-spec check; legitimate Need is refused as Greed")
    end
    local cost = claim.mode == "need" and loot.need or loot.greed
    if claim.mode == "greed" and not loot.fallback and loot.kind ~= "nongear" then
        Check(balance(s.accounts[id]) >= cost, "Ordinary Greed must be affordable")
    end
    if claim.mode == "need" then Check(Rules.CanNeed(s, s.accounts[id]), "Trials cannot receive Need") end
    if addon.Policy and addon.Policy.Active(s) then
        if cost > 0 then addon.Policy.RequirePaid(s, id, loot.run) end
        Check(not addon.Policy.Suspended(s, id, loot.run), "Account suspended from this raid's loot")
        independent(s, d.checker, s.characters[e.actor])
        Check(s.characters[d.checker] ~= id, "Award checker must be uninvolved with the recipient")
        Check(claim.mode == "need" and addon.Policy.NeedEligible(s, loot, id)
            or claim.mode == "greed" and (loot.kind == "nongear" or Rules.WithinFloor(s, s.accounts[id], cost)),
            "Award crosses normal floor or the hard -200 Need minimum")
    else
        Check(loot.rot and claim.mode == "need" and loot.rotEligible
            or Rules.WithinFloor(s, s.accounts[id], cost), "Award would cross the applicable debt floor")
    end
    awardRecord(s, e, d, id, claim.mode, cost, claim.mode == "need", loot)
    s.loot = nil
end

function handlers.enchanter(s, e, d)
    idle(s)
    requireRole(s, e.actor, "leader")
    local _, id = member(s, d.character)
    s.config.enchanter = id
end

function handlers.disenchant(s, e, d)
    requireRole(s, e.actor, "lootmasters")
    activeWeek(s, e.time)
    local loot = s.loot
    Check(not (addon.Policy and addon.Policy.Active(s)), "Use bank to log DE/vendor destination and proceeds under the adopted guild rules")
    Check(loot and loot.stage == "disenchant", "Resolve awardable Need, Greed and qualifying rot Need first")
    local _, id = member(s, d.character)
    Check(id == s.config.enchanter, "Recipient must be the designated guild enchanter")
    receipt(d, e.time)
    awardRecord(s, e, d, id, "disenchant", 0, false, loot)
    s.loot = nil
end

function handlers.cancel(s, e, d)
    requireRole(s, e.actor, "lootmasters")
    Check(s.loot, "No current item")
    Text(d.reason, "Cancellation reason")
    s.loot = nil
end

function handlers.plan(s, e, d)
    requireRole(s, e.actor, "leader")
    activeWeek(s, e.time)
    Text(d.id, "Unique progression plan ID")
    Check(not s.plans[d.id], "Plan ID already exists")
    local _, recipient = member(s, d.character)
    Check(Rules.CanNeed(s, s.accounts[recipient]), "Trials cannot receive either Progression Exception")
    local _, leader = account(s, e.actor)
    Check(recipient ~= leader, "Guild Raid Leader cannot allocate to their own account")
    independent(s, d.approval, leader)
    if addon.Policy and addon.Policy.Active(s) then
        independent(s, d.approval, recipient)
        Text(d.requirement, "Documented encounter/role requirement and public item/recipient announcement before award")
    end
    if s.tier and s.tier.locked then item(s, d.item) else Integer(d.item, "Item ID", 1) end
    Check(type(d.legitimate) == "boolean" and type(d.duplicateTier) == "boolean",
        "Explicit legitimate Need and duplicate-tier checks required")
    Check(not (d.legitimate and d.duplicateTier), "Duplicate tier pieces are not legitimate Need")
    Text(d.reason, "Public announcement: recipient, item and progression purpose")
    if d.late then
        Check(s.config.membershipPolicy, "Late-drop plans require current membership policy")
        local drop = availableDrop(s, d.drop)
        Check(drop.item == d.item, "Late announcement must identify this observed drop")
    end
    s.plans[d.id] = {
        item = d.item, recipient = recipient, legitimate = d.legitimate,
        approval = d.approval, leader = leader, announced = e.time, entry = e.id, week = s.week.start,
        reason = d.reason, tier = s.tier and s.tier.name, used = false,
        late = d.late, drop = d.drop, requirement = d.requirement, ruleset = s.config.ruleset
    }
end

function handlers.lateplan(s, e, d)
    d.late = true
    handlers.plan(s, e, d)
end

function handlers.progression(s, e, d)
    requireRole(s, e.actor, "leader")
    activeWeek(s, e.time)
    local loot, plan = s.loot, s.plans[d.plan]
    Check(loot and loot.stage == "collect" and plan and not plan.used, "Open item and unused plan required")
    Check(plan.item == loot.item and plan.week == s.week.start, "Plan item/week mismatch")
    Check(plan.tier == loot.tier, "Progression plan belongs to a different tier classification")
    local run = currentRun(s, loot.run)
    Check(plan.entry < run.entry or plan.late and plan.drop == loot.drop and plan.entry < e.id,
        "Announce before the raid, or announce the unknown item/recipient/reason in raid chat after its recorded drop")
    local _, leader = account(s, e.actor)
    Check(leader ~= plan.recipient, "Guild Raid Leader cannot allocate to themselves")
    independent(s, plan.approval, leader)
    if addon.Policy and addon.Policy.Active(s) then
        Check(plan.ruleset == s.config.ruleset and plan.requirement,
            "Publish a new documented encounter/role plan under the adopted policy")
        independent(s, plan.approval, plan.recipient)
        independent(s, plan.approval, plan.leader)
        addon.Policy.RequirePaid(s, plan.recipient, loot.run)
        Check(loot.kind == "gear", "Non-gear is zero-cost /roll or a preannounced bank rule, never paid progression")
        independent(s, d.checker, leader)
        independent(s, d.checker, plan.recipient)
        if plan.legitimate then
            local character = s.characters[d.character] == plan.recipient and d.character
            local row = character and addon.Policy.Matrix(s, loot.item, s.specs[character], loot.matrixEntry)
            local marked = loot.price ~= nil and loot.major ~= nil
            Check(character and (marked or row and row.kind ~= "ineligible" or not row and loot.price ~= nil),
                "Identify the legitimate recipient's linked raid character/spec in the matrix")
        end
    end
    local a = s.accounts[plan.recipient]
    Check(a and not a.departed, "Recipient is not active")
    Check(Rules.CanNeed(s, a), "Trials cannot receive either Progression Exception")
    checkedRecipient(s, plan.recipient, d.checker)
    receipt(d, e.time)
    d.approval = plan.approval
    local cost = plan.legitimate and loot.need or math.ceil(loot.need / 2)
    if s.config.membershipPolicy then
        local floor = plan.legitimate and (addon.Policy and addon.Policy.Active(s) and -200 or Rules.Floor(s, a)) or -150
        Check(balance(a) - cost >= floor, "Progression charge would cross its applicable minimum")
    end
    awardRecord(s, e, d, plan.recipient,
        plan.legitimate and "progression-need" or "allocation",
        cost, plan.legitimate, loot)
    plan.used = true
    s.loot = nil
end

local function previousAward(s, d)
    Integer(d.award, "Award journal ID", 1)
    local award = s.awards[d.award]
    Check(award, "Unknown award")
    return award, s.accounts[award.account]
end

local function changeAward(s, e, award, id, newCost, need)
    local a = s.accounts[award.account]
    local oldCost = award.cost
    points(a):AddSpent(newCost - award.cost)
    if newCost < oldCost then
        Check(not (addon.Policy and addon.Policy.Active(s)) or addon.Policy.Known(a),
            "Verify membership before reconciling a capped refund")
        local refund = oldCost - newCost
        local cap = Rules.Cap(s, a)
        local forfeited = math.max(0, balance(a) - cap)
        points(a):ForfeitRefund(forfeited)
        e.refund = {
            account = award.account, award = id, previousCost = oldCost, correctedCost = newCost,
            refund = refund, credited = refund - forfeited, forfeited = forfeited,
            cap = cap == math.huge and "unlimited" or cap, balance = balance(a)
        }
    end
    award.cost, award.need = newCost, need
    if s.week and s.week.start == award.week then
        a.needs[id] = need and true or nil
    end
    local _, actor = account(s, e.actor)
    award.involved[actor] = true
    if e.data.checker then
        local _, checker = account(s, e.data.checker)
        award.involved[checker] = true
    end
end

function handlers.improper(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local award = previousAward(s, d)
    Check(award.mode == "greed" and not award.reversed and not award.corrected,
        "Only an uncorrected Greed award can be reported")
    Check(not (addon.Policy and addon.Policy.Active(s)) or award.needPrice > 0, "Non-gear cannot become paid Need")
    Check(e.time < award.weekEnd, "Improper Greed report deadline has passed")
    Text(d.reason, "Published criteria ruling: legitimate main-spec Need")
    checkedRecipient(s, award.account, d.checker)
    if addon.Policy and addon.Policy.Active(s) then
        independent(s, d.checker, award.account)
        independent(s, d.checker, s.characters[e.actor])
    end
    changeAward(s, e, award, d.award, award.needPrice, true)
    award.corrected = true
end

function handlers.reverse(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local award = previousAward(s, d)
    Check(not (addon.Policy and addon.Policy.Active(s)) or e.kind == "tradeaward",
        "Use tradeaward: link the mistaken-award reversal to the intended winner's new charge/status")
    Check(not award.reversed and award.tradeUntil > 0 and e.time <= award.tradeUntil,
        "Reversal requires an unexpired, attested in-game trade window")
    Check(d.traded == true, "Confirm the mistaken item was actually traded in the game")
    Text(d.reason, "Loot Master mistake (no other refunds/trades permitted)")
    checkedRecipient(s, award.account, d.checker)
    changeAward(s, e, award, d.award, 0, false)
    award.reversed = true
end

function handlers.tradeaward(s, e, d)
    Check(addon.Policy and addon.Policy.Active(s), "Linked trade requires the adopted guild rules")
    idle(s); requireRole(s, e.actor, "lootmasters"); activeWeek(s, e.time)
    local old = previousAward(s, d)
    local a, id = member(s, d.character)
    Check(id ~= old.account, "Identify a different intended recipient")
    addon.Policy.RequirePaid(s, id, old.run)
    independent(s, d.checker, s.characters[e.actor])
    independent(s, d.checker, old.account)
    independent(s, d.checker, id)
    Check(d.mode == "need" or d.mode == "greed", "Intended award mode must be need/greed")
    Check(type(d.mainSpecNeed) == "boolean" and type(d.duplicateTier) == "boolean",
        "Confirm intended recipient's main-spec and tier-duplicate checks")
    local row = addon.Policy.Matrix(s, old.item, s.specs[d.character], old.matrixEntry or d.award)
    local cost = d.mode == "need" and old.needPrice or old.greedPrice
    local legitimate = d.mainSpecNeed and not d.duplicateTier
    -- An item opened with the yes/no major-upgrade mark keeps that mark; no published list applies to it.
    local marked = old.price ~= nil and old.major ~= nil
    if old.auction then
        -- An auction item keeps its auction price; the intended winner must afford it without debt.
        Check(balance(a) >= cost, "Intended winner cannot afford the auction price")
        Check(old.auction.spec ~= "ms" or Rules.CanNeed(s, a), "Trials can win off-spec bids only")
    elseif d.mode == "need" then
        Check(Rules.CanNeed(s, a) and legitimate
            and (marked or row and row.kind ~= "ineligible" or not row and old.price ~= nil),
            "Intended Need requires Full membership and the published linked character/spec row")
        Check(balance(a) - cost >= -100
            or balance(a) - cost >= -200 and (marked and old.major
                or not marked and row and (row.kind == "major" or row.kind == "catchup")),
            "Intended winner's Need crosses its applicable hard floor")
    else
        Check(not d.mainSpecNeed and Rules.WithinFloor(s, a, cost), "Intended Greed fails main-spec/floor check")
    end
    Text(d.evidence, "Actual trade to the intended resolved winner and independent award-record verification")
    d.replacement = e.id
    handlers.reverse(s, e, d)
    old.replacement = e.id
    local loot = {item = old.item, need = old.needPrice, greed = old.greedPrice, price = old.price, major = old.major,
        run = old.run, tier = old.tier, drop = old.drop, claims = {}, matrixEntry = old.matrixEntry}
    -- The trade already happened; retain the original absolute expiry, not a fresh trade window.
    d.tradeUntil = old.tradeUntil
    if old.auction then
        awardRecord(s, e, d, id, "auction", cost, old.auction.spec == "ms", loot)
        s.awards[e.id].auction = addon.Copy(old.auction)
    else
        awardRecord(s, e, d, id, d.mode, cost, d.mode == "need", loot)
    end
    s.awards[e.id].reversalOf = d.award
end

function handlers.repair(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local award = previousAward(s, d)
    Text(d.reason, "Mistaken ruling/entry being corrected; not a discretionary refund")
    checkedRecipient(s, award.account, d.checker)
    if addon.Policy and addon.Policy.Active(s) then
        independent(s, d.checker, s.characters[e.actor])
        independent(s, d.checker, award.account)
    end
    Check(d.cost == 0 or d.cost == award.needPrice or d.cost == award.greedPrice
        or award.mode == "allocation" and d.cost == math.ceil(award.needPrice / 2),
        "Correction must use a fixed table price or the explicit zero-cost exceptions")
    Check(type(d.need) == "boolean", "Corrected weekly Need status must be explicit")
    Check(type(d.reversed) == "boolean", "Corrected reversal status must be explicit")
    Check(not d.reversed or (d.cost == 0 and not d.need), "A reversed award has zero cost and no Need status")
    changeAward(s, e, award, d.award, d.cost, d.need)
    award.reversed = d.reversed
    award.corrected = award.mode == "greed" and d.need
end

function handlers.adjust(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local a = account(s, d.character)
    Integer(d.amount, "Signed correction")
    Text(d.reason, "Approved GitHub-ledger entry reference and explanation")
    Check(balance(a) + d.amount <= Rules.Cap(s, a), "Correction would exceed adopted cap")
    points(a):AddReceived(d.amount)
end

function handlers.creditrepair(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    activeWeek(s, e.time)
    local a = account(s, d.character)
    d.raid = Rules.RaidKey(d.raid)
    local raid = s.raids[d.raid]
    Check(raid, "Unknown raid")
    Text(d.group, "Correct weekly group")
    Check(type(d.bosses) == "table", "Correct boss number list required (may be empty)")
    Text(d.reason, "Attendance error, historical cap forfeitures and balance reconciliation")
    Integer(d.amount, "Signed reconciled balance correction")
    Integer(d.forfeited, "Signed reconciled cap-forfeiture correction")
    Check(d.firstRaidPolicy == nil or d.firstRaidPolicy == "repair-v1", "Unsupported first-raid policy; update the addon")
    Check(balance(a) + d.amount <= Rules.Cap(s, a), "Correction would exceed adopted cap")
    Check(a.points.blocked + d.forfeited >= 0, "Forfeited total cannot become negative")
    local credit = { group = d.group, bosses = {}, raw = 0 }
    for _, boss in ipairs(d.bosses) do
        Integer(boss, "Boss number", 1)
        Check(boss <= raid.count and not credit.bosses[boss], "Invalid/duplicate boss number")
        credit.bosses[boss] = true
        local options = addon.Rulesets and addon.Rulesets.Options(s)
        credit.raw = credit.raw + (options and (boss == raid.count and options.finalBoss or options.boss)
            or addon.Rulesets and addon.Rulesets.PWB(s) and 2 or boss == raid.count and 10 or 5)
    end
    credit.bonus = not raid.farm and #d.bosses == raid.count
    a.credits[d.raid] = credit
    if addon.Policy and addon.Policy.Active(s) then
        credit.groupBosses = {[d.group] = addon.Copy(credit.bosses)}
        -- Accounts registered after the week started have no week table until their first boss credit.
        a.creditWeeks = a.creditWeeks or {}
        a.creditWeeks[s.week.start] = a.creditWeeks[s.week.start] or a.credits
        a.creditWeeks[s.week.start][d.raid] = credit
    end
    -- Corrections recorded before repair-v1 replay as they were: their listed bosses never used the allowance.
    if d.firstRaidPolicy == "repair-v1" and #d.bosses > 0 then a.firstRaidEntry = a.firstRaidEntry or e.id end
    points(a):AddReceived(d.amount)
    points(a):AddBlocked(d.forfeited)
end

function handlers.depart(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local a, id = member(s, d.character)
    Text(d.reason, "Departure record")
    local before, reserve = balance(a), a.points.reserve or 0
    -- Removing the reserve must not make its previously nonspendable DKP active.
    points(a):AddSpent(math.max(0, before) + reserve)
    a.points.reserve = 0
    a.departed = true
    a.lastDeparture = e.id
    e.departure = {
        account = id, previousBalance = before, positiveReset = math.max(0, before),
        previousReserve = reserve, reserveReset = reserve, balance = balance(a), reserve = 0
    }
end

function handlers.returned(s, e, d)
    idle(s)
    requireRole(s, e.actor, "lootmasters")
    local a = account(s, d.character)
    Check(a.departed, "Account has not departed")
    Text(d.reason, "Return record")
    Check(balance(a) <= 0, "Departed account cannot retain a positive balance")
    a.departed = false
end

function handlers.appeal(s, e, d)
    requireRole(s, e.actor, "lootmasters")
    local award = previousAward(s, d)
    Check(e.time <= award.time + WEEK and not award.appealed, "Appeal deadline passed or already ruled")
    local _, first = account(s, d.first)
    local _, second = account(s, d.second)
    independent(s, d.first, second)
    requireRole(s, d.second, "officers")
    Check(not award.involved[first] and not award.involved[second], "Appeal requires two uninvolved officers")
    Text(d.reason, "Appeal and final ruling (apply any correction as a new entry)")
    award.appealed = true
end

-- Moves the single recording client to another loot master. Journals without a handover behave exactly as
-- before; once one is recorded, Rules.Apply only accepts events recorded by the writer's account, except that
-- the leader's account may always record a handover so a lost or unreachable writer cannot freeze the ledger.
-- Only the leader may do so while an item is open: a lost writer cannot finish it, and the new writer then
-- cancels or completes it.
function handlers.handover(s, e, d)
    local leader = role(s, e.actor, "leader")
    Check(d.takeover == nil or d.takeover == true, "Takeover must be true or absent")
    Check(leader or role(s, e.actor, "lootmasters"), "Required role: lootmasters or leader")
    -- A takeover is a Loot Master claiming the ledger for itself after the recorder dropped, so it may happen
    -- mid-item and before any writer is recorded. Whether the recorder really dropped is checked by the client.
    if d.takeover then
        Check(d.to == e.actor, "A takeover hands the ledger to the character that records it")
    elseif not leader then
        idle(s)
    end
    Text(d.to, "New writer character")
    local target, id = account(s, d.to)
    Check(not target.departed, "The new writer's account has departed")
    Check(role(s, d.to, "lootmasters") or role(s, d.to, "leader"),
        "The new writer must be a loot master or the leader")
    if d.takeover then
        Check(not (s.writer and s.writer.account == id), "Choose a different account; this one already records")
    else
        Check(id ~= (s.writer and s.writer.account or s.characters[e.actor]),
            "Choose a different account; this one already records")
    end
    Text(d.reason, "Handover reason")
    s.writer = {account = id, character = d.to, since = e.id}
end

local function sameValue(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    for key, value in pairs(a) do if not sameValue(value, b[key]) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

-- Two guild-rank reads are interchangeable when everything except the read time is identical.
function Rules.SameRankRead(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or type(a.ranks) ~= "table" or type(b.ranks) ~= "table" then
        return false
    end
    for key, value in pairs(a) do
        if key ~= "readAt" and not sameValue(value, b[key]) then return false end
    end
    for key in pairs(b) do
        if key ~= "readAt" and a[key] == nil then return false end
    end
    return true
end

-- compact-v1 stores an unchanged read as {same=<entry>, readAt=<time>}; replay restores the full read.
local function resolveSnapshot(s, e)
    local storage = e.data.storage
    Check(storage == nil or storage == "compact-v1",
        "Unsupported journal storage format; update the addon or restore a backup")
    local snapshot = e.data.membershipSnapshot
    if type(snapshot) ~= "table" then return end
    if snapshot.same ~= nil then
        local last = s.lastSnapshot
        for key in pairs(snapshot) do
            Check(key == "same" or key == "readAt", "Compact rank-read reference has unexpected fields")
        end
        Check(snapshot.readAt == nil or type(snapshot.readAt) == "number", "Invalid compact rank-read time")
        Check(storage == "compact-v1" and last and snapshot.same == last.entry,
            "Compact rank-read reference must point to the latest full read; restore a backup")
        local resolved = addon.Copy(last.snapshot)
        resolved.readAt = snapshot.readAt
        e.data.membershipSnapshot = resolved
    elseif type(snapshot.ranks) == "table" then
        s.lastSnapshot = {entry = e.id, snapshot = addon.Copy(snapshot)}
    end
end

function Rules.Apply(s, e)
    Check(e.time >= s.lastTime, "Server clock moved backwards; reconcile clock before writing")
    Text(e.actor, "Recording character")
    if s.writer and not (e.kind == "handover" and (role(s, e.actor, "leader")
            or type(e.data) == "table" and e.data.takeover == true and role(s, e.actor, "lootmasters"))) then
        Check(s.characters[e.actor] == s.writer.account, "Only the current ledger writer (" .. s.writer.character
            .. " and linked characters) may record events; hand the ledger over first")
    end
    resolveSnapshot(s, e)
    local decayRules = s.config and s.config.lootRules
    -- A frozen legacy ledger must be adoptable before any new balance writes are allowed.
    local adoptingLegacy = s.config and not s.config.membershipPolicy and (e.kind == "policy" or e.kind == "adopt")
    if addon.Auction and decayRules and decayRules.decayPolicy == addon.Auction.DECAY_POLICY
        and not adoptingLegacy and e.kind ~= "decay" and e.kind ~= "cancel" and e.kind ~= "handover" then
        Check(not addon.Auction.ResetDue(s, e.time), "Apply due server reset decay before recording new changes")
    end
    local v2 = addon.Policy and addon.Policy.Active(s)
    s.pendingOrder = v2 and (e.data.pendingOrder == "hold-v1" or e.data.pendingOrder == "hold-v2")
    if s.pendingOrder then addon.Policy.Before(s, e) end
    local prospective = addon.Policy and addon.Policy.handlers[e.kind]
    local handler = (addon.Rulesets and addon.Rulesets.handlers[e.kind])
        or ((v2 or e.kind == "adopt") and prospective)
        or handlers[e.kind] or (addon.Rolls and addon.Rolls.handlers[e.kind])
        or (addon.Teams and addon.Teams.handlers[e.kind])
        or (addon.Auction and addon.Auction.handlers[e.kind])
    Check(handler, "Unknown event kind: " .. tostring(e.kind))
    local policy = s.config and s.config.membershipPolicy
    local membershipChange = e.kind == "policy" or e.kind == "rankmap" or e.kind == "membership"
        or e.kind == "cap" or e.kind == "account" or e.kind == "rosteradd" or e.kind == "adopt" or e.kind == "ruleset"
        or e.kind == "lootmode" or e.kind == "lootsetting"
    if policy and e.kind ~= "cancel" and e.kind ~= "decay" then
        Check(e.data.membershipSnapshot, "Missing recorded membership snapshot; preserve and reconcile the journal")
        if not membershipChange and e.kind ~= "verifyrank" then membershipSnapshot(s, e) end
    end
    syncRoles(s, e)
    if s.pendingOrder then addon.Policy.Before(s, e) end
    if addon.Teams then addon.Teams.Scope(s, e) end
    if addon.Rulesets then addon.Rulesets.Before(s, e) end
    handler(s, e, e.data)
    if addon.Rulesets then addon.Rulesets.After(s, e) end
    if s.config and s.config.membershipPolicy and not s.loot and membershipChange then
        membershipSnapshot(s, e)
    end
    syncRoles(s, e)
    local assigned={}
    for _, award in pairs(s.awards) do
        if award.drop and not award.reversed then
            local drop=s.drops[award.drop]
            Check(drop and not drop.void and not drop.banked and drop.item==award.item and drop.run==award.run,
                "Active award must reference a valid matching, nonvoid drop")
            Check(not assigned[award.drop],"Drop already has an active recorded award; reconcile the other award first")
            assigned[award.drop]=true
        end
    end
    s.lastTime = e.time
end

addon.Rules = Rules
