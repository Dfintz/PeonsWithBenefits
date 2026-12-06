-- SPDX-License-Identifier: Apache-2.0
-- Original code. Core/Casual describe raiding commitment; Trial is the DKP membership status, not a second
-- label. Optional teams nest as 10 within 20 within 40 and only narrow who may run a raid started for them.
-- Commitment and team records never change DKP rules; linked alts share their main's balance and membership.
local _, addon = ...
local Check, Text, Integer = addon.Check, addon.Text, addon.Integer
local Rules = addon.Rules
local Teams = {handlers = {}}

local CATEGORIES = {core = true, casual = true}
local LEGACY_CATEGORIES = {social = true, trial = true}
local CORE_ROLES = {tank = true, healer = true, dps = true}
local SIZES = {[10] = true, [20] = true, [40] = true}

Teams.CATEGORIES = {"core", "casual"}
Teams.CORE_ROLES = {"tank", "healer", "dps"}

local function sorted(set)
    local list = {}
    for key in pairs(set) do list[#list + 1] = key end
    table.sort(list)
    return list
end

local function teamsOf(s)
    s.teams = s.teams or {}
    return s.teams
end

local function leaderOrOfficer(s, e)
    Check(Rules.HasRole(s, e.actor, "leader") or Rules.HasRole(s, e.actor, "officers"),
        "Required role: leader or officers")
end

local function leaderOnly(s, e)
    Check(Rules.HasRole(s, e.actor, "leader"), "Required role: leader")
end

local function existing(s, id)
    local team = type(id) == "string" and teamsOf(s)[id] or nil
    Check(team, "Unknown team: " .. tostring(id))
    return team
end

-- Each named character must already hold the guild-wide role, so a team list can only narrow authority.
local function holders(s, list, label, roleName)
    Check(type(list) == "table" and #list > 0, "A team needs at least one " .. label)
    local seen = {}
    for _, name in ipairs(list) do
        Text(name, label)
        Check(not seen[name], "Duplicate " .. label .. ": " .. name)
        seen[name] = true
        Rules.Account(s, name)
        Check(Rules.HasRole(s, name, roleName), name .. " does not hold the guild-wide " .. roleName
            .. " role; the leader grants that first")
    end
    return addon.Copy(list)
end

local function descendants(s, id, result)
    result = result or {}
    for other, team in pairs(teamsOf(s)) do
        if team.parent == id and not result[other] then
            result[other] = true
            descendants(s, other, result)
        end
    end
    return result
end

function Teams.handlers.category(s, e, d)
    leaderOrOfficer(s, e)
    local a = Rules.Member(s, d.character)
    Check(d.categoryPolicy == nil or d.categoryPolicy == "commitment-v1",
        "Unsupported member category policy; update the addon before replaying")
    Check(CATEGORIES[d.category] or d.categoryPolicy == nil and LEGACY_CATEGORIES[d.category],
        "Category must be core or casual. Trial uses Rank: Full/Trial; alts use Link alt")
    if d.category == "core" then
        Check(CORE_ROLES[d.role], "Core raiders need a role: tank, healer or dps")
    else
        Check(d.role == nil, "Only core raiders carry a role; use - for none")
    end
    Text(d.reason, "Category decision record")
    a.category = {name = d.category, role = d.role, entry = e.id}
end

function Teams.handlers.team(s, e, d)
    Rules.Idle(s)
    leaderOnly(s, e)
    local teams = teamsOf(s)
    Text(d.id, "Team ID")
    Check(#d.id <= 24 and d.id:match("^[%w_%-]+$") and d.id ~= "-",
        "Team ID must be 1-24 letters, digits, - or _")
    Text(d.name, "Team name")
    Check(#d.name <= 40 and not d.name:find("%c"), "Team name must be readable text, at most 40 bytes")
    Integer(d.size, "Team size", 10)
    Check(SIZES[d.size], "Team size must be 10, 20 or 40")
    Text(d.reason, "Team decision record")
    local team = teams[d.id]
    local parent
    if d.parent ~= nil then
        Text(d.parent, "Parent team")
        Check(d.parent ~= d.id, "A team cannot contain itself")
        parent = existing(s, d.parent)
        Check(not parent.retired, "Parent team is retired")
        Check(parent.size > d.size, "A parent team must be larger (10 within 20 within 40)")
    end
    local leads = holders(s, d.leads, "team raid lead", "raidleaders")
    local masters = holders(s, d.lootmasters, "team Loot Master", "lootmasters")
    if team then
        Check(team.size == d.size and team.parent == d.parent,
            "Size and parent cannot change; retire this team and create another")
        team.name, team.leads, team.lootmasters = d.name, leads, masters
        team.retired, team.updated = false, e.id
        return
    end
    teams[d.id] = {
        id = d.id, name = d.name, size = d.size, parent = d.parent, leads = leads, lootmasters = masters,
        members = {}, retired = false, created = e.id
    }
end

function Teams.handlers.teamretire(s, e, d)
    Rules.Idle(s)
    leaderOnly(s, e)
    local team = existing(s, d.id)
    Check(not team.retired, "Team is already retired")
    Text(d.reason, "Team retirement record")
    for other, child in pairs(teamsOf(s)) do
        Check(child.parent ~= d.id or child.retired, "Retire sub-team " .. other .. " first")
    end
    team.retired = true
end

function Teams.handlers.teammember(s, e, d)
    Rules.Idle(s)
    leaderOrOfficer(s, e)
    local team = existing(s, d.team)
    Check(d.action == "add" or d.action == "remove", "Action must be add or remove")
    Text(d.reason, "Team membership record")
    if d.action == "add" then
        local _, id = Rules.Member(s, d.character)
        Check(not team.retired, "Team is retired")
        Check(not team.members[id], "Already on this team")
        local parent = team.parent and teamsOf(s)[team.parent]
        Check(not parent or parent.members[id], "Add this player to the " .. (parent and parent.name or "")
            .. " team first")
        team.members[id] = true
    else
        local _, id = Rules.Account(s, d.character)
        Check(team.members[id], "Not on this team")
        team.members[id] = nil
        for other in pairs(descendants(s, d.team)) do teamsOf(s)[other].members[id] = nil end
    end
end

local RUN_KINDS = {boss = true, drops = true, drop = true, open = true}
local DROP_KINDS = {dropvoid = true, opendrop = true}
-- Cancel is left out on purpose: it must stay available to any Loot Master to unblock a stuck item.
local LOOT_KINDS = {
    claim = true, offer = true, start = true, roll = true, rollrepair = true, pass = true, close = true,
    award = true, disenchant = true, bank = true, bidopen = true, bids = true,
    bidreceipt = true, confirmbids = true, councilanswer = true, councilaward = true
}

local function scopeOf(s, e)
    local kind, d = e.kind, e.data
    if kind == "run" then return d.team, true end
    local runID
    if RUN_KINDS[kind] then
        runID = d.run
    elseif DROP_KINDS[kind] then
        local drop = type(d.id) == "string" and s.drops[d.id] or nil
        runID = drop and drop.run
    elseif LOOT_KINDS[kind] then
        runID = s.loot and s.loot.run
    end
    local run = runID ~= nil and s.runs[runID] or nil
    return run and run.team
end

-- Runs before the event's own handler. A run without a team stays whole-guild; for a team's run the
-- guild leader and officers always pass and everyone else must be a lead or Loot Master of that team.
-- The handler's own guild-wide role check still applies afterwards.
function Teams.Scope(s, e)
    local id, starting = scopeOf(s, e)
    if id == nil then return end
    local team = teamsOf(s)[id]
    if starting then
        Check(team, "Unknown team " .. tostring(id) .. "; use - to run for the whole guild")
        Check(not team.retired, "Team " .. id .. " is retired")
    end
    if not team then return end
    if Rules.HasRole(s, e.actor, "leader") or Rules.HasRole(s, e.actor, "officers") then return end
    Check(Rules.Listed(s, team.leads, e.actor) or Rules.Listed(s, team.lootmasters, e.actor),
        "This run belongs to team " .. team.name .. "; only its raid leads, Loot Masters, the leader or an officer can record it")
end

function Teams.Any(s)
    return s ~= nil and s.teams ~= nil and next(s.teams) ~= nil
end

function Teams.ActiveIDs(s)
    local list = {}
    for id, team in pairs(s and s.teams or {}) do
        if not team.retired then list[#list + 1] = id end
    end
    table.sort(list)
    return list
end

function Teams.Label(s, a)
    if not a then return nil end
    local status = Rules.Status(s, a)
    if status == "trial" or status == "unverified" then return status end
    local category = a.category
    -- Preserve old journal labels without letting them override membership or invent a commitment.
    if not category or category.name == "trial" then return nil end
    if category.name == "social" then return "casual" end
    return category.role and (category.name .. " " .. category.role) or category.name
end

-- Teams an account belongs to, ids sorted, retired ones left out.
function Teams.OfAccount(s, accountID)
    local list = {}
    for id, team in pairs(s.teams or {}) do
        if team.members[accountID] and not team.retired then list[#list + 1] = id end
    end
    table.sort(list)
    return list
end

-- The designated membership character is the main; every other linked character is shown as its alt.
function Teams.AltOf(a, character)
    local main = a and a.membershipCharacter
    if main and main ~= character then return main end
    return nil
end

function Teams.CategoryCounts(s)
    local counts = {uncategorised = 0}
    for _, a in pairs(s.accounts) do
        if not a.departed then
            local label = Teams.Label(s, a) or "uncategorised"
            counts[label] = (counts[label] or 0) + 1
        end
    end
    return counts
end

function Teams.Report(s)
    local lines = {}
    local counts = Teams.CategoryCounts(s)
    local parts = {}
    for _, label in ipairs(sorted(counts)) do
        if counts[label] > 0 then
            parts[#parts + 1] = counts[label] .. " " .. (label == "uncategorised" and "with no raid commitment set"
                or label=="unverified" and "with unverified membership" or label)
        end
    end
    lines[#lines + 1] = "Members: "
        .. (#parts > 0 and table.concat(parts, ", ") or "none")
    local teams = s.teams or {}
    if next(teams) == nil then
        lines[#lines + 1] = "Teams: none (whole guild)"
        return lines
    end
    lines[#lines + 1] = "Teams (DKP stays one account-wide balance):"
    local function walk(id, depth)
        local team = teams[id]
        local count = 0
        for _ in pairs(team.members) do count = count + 1 end
        lines[#lines + 1] = string.rep("  ", depth + 1) .. team.name .. " [" .. id .. ", " .. team.size .. "-player"
            .. (team.retired and ", retired" or "") .. "]: leads " .. table.concat(team.leads, ", ")
            .. "; Loot Masters " .. table.concat(team.lootmasters, ", ") .. "; " .. count .. " members"
        local children = {}
        for other, child in pairs(teams) do
            if child.parent == id then children[#children + 1] = other end
        end
        table.sort(children)
        for _, other in ipairs(children) do walk(other, depth + 1) end
    end
    local roots = {}
    for id, team in pairs(teams) do
        if not team.parent then roots[#roots + 1] = id end
    end
    table.sort(roots)
    for _, id in ipairs(roots) do walk(id, 0) end
    return lines
end

addon.Teams = Teams
