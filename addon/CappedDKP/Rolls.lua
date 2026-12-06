-- SPDX-License-Identifier: Apache-2.0
-- Original manual-roll state machine; no random winner generation or chat parsing.
local _, addon = ...
local Check, Rules = addon.Check, addon.Rules
local Rolls = { handlers = {} }

local function context(s, e)
    Rules.RequireRole(s, e.actor, "lootmasters")
    Rules.ActiveWeek(s, e.time)
    Check(s.loot, "No current item")
    return s.loot
end

local function pool(s, loot, mode)
    local ids = {}
    for id, claim in pairs(loot.claims) do
        local a = s.accounts[id]
        local eligible = mode ~= "need" or Rules.CanNeed(s, a)
            and (loot.rot and loot.rotEligible or Rules.WithinFloor(s, a, loot.need))
        if loot.ruleset == "confirmed-v2" then
            eligible = mode ~= "need" or addon.Policy.NeedEligible(s, loot, id)
            eligible = eligible and not addon.Policy.Suspended(s, id, loot.run)
                and (loot.need == 0 and loot.greed == 0 or addon.Policy.Known(a))
        end
        if claim.active and claim.mode == mode and eligible then ids[#ids + 1] = id end
    end
    table.sort(ids)
    if mode == "greed" and loot.greedPriority == "full-first-v1" and loot.kind ~= "nongear" then
        local full, trial = {}, {}
        for _, id in ipairs(ids) do
            if Rules.WithinFloor(s, s.accounts[id], loot.greed) then
                local list = Rules.Status(s, s.accounts[id]) == "full" and full or trial
                list[#list + 1] = id
            end
        end
        return #full > 0 and full or trial
    end
    return ids
end

local function window(loot, ids, time, tie)
    loot.round = (loot.round or 0) + 1
    loot.stage, loot.pending, loot.roundRolls = "rolling", {}, {}
    loot.deadline, loot.secondCall, loot.tie = time + 30, false, tie
    for _, id in ipairs(ids) do loot.pending[id] = true end
end
Rolls.Window = window

local rot
local function greed(s, loot, time)
    local ids = pool(s, loot, "greed")
    if #ids == 0 then rot(s, loot, time); return end
    if loot.greedPriority == "full-first-v1" then loot.greedTier = Rules.Status(s, s.accounts[ids[1]]) end
    local affordable = {}
    for _, id in ipairs(ids) do
        if loot.kind == "nongear" or Rules.Balance(s.accounts[id]) >= loot.greed then affordable[#affordable + 1] = id end
    end
    loot.mode, loot.rolls = "greed", {}
    loot.fallback = #affordable == 0
    if not loot.fallback then window(loot, affordable, time); return end
    local highest, tied = -math.huge, {}
    for _, id in ipairs(ids) do
        local value = Rules.Balance(s.accounts[id])
        if value > highest then highest, tied = value, {id}
        elseif value == highest then tied[#tied + 1] = id end
    end
    if #tied == 1 then
        if Rules.WithinFloor(s, s.accounts[tied[1]], loot.greed) then
            loot.stage, loot.winner = "ready", tied[1]
        else rot(s, loot, time) end
    else
        window(loot, tied, time, true)
    end
end

local function needCandidates(s,loot)
    local group,highest,ids=6,-math.huge,{}
    for _,id in ipairs(pool(s,loot,"need")) do
        local priority,value=Rules.Priority(s.accounts[id],loot.need)
        if priority<group or priority==group and value>highest then
            group,highest,ids=priority,value,{id}
        elseif priority==group and value==highest then ids[#ids+1]=id end
    end
    return ids
end

local function hybrid(s,loot,time)
    local ids=needCandidates(s,loot)
    loot.mode,loot.fallback,loot.rolls="need",nil,{}
    loot.pending,loot.roundRolls,loot.tie,loot.winner={}, {},nil,nil
    if #ids==0 and loot.rot then loot.stage,loot.winner="disenchant",nil
    elseif #ids==0 then greed(s,loot,time)
    elseif #ids==1 then loot.stage,loot.winner="ready",ids[1]
    else window(loot,ids,time,true) end
end

rot = function(s, loot, time)
    loot.winner, loot.pending, loot.roundRolls = nil, {}, {}
    if loot.ruleset ~= "confirmed-v2" and loot.membershipPolicy and loot.rotEligible then
        loot.rot = true
        hybrid(s, loot, time)
    else loot.stage = "disenchant" end
end

local function resolve(s, loot, time)
    if loot.auction then addon.Auction.Resolve(s, loot, time); return end
    local ids = pool(s, loot, loot.mode)
    if loot.mode == "greed" and loot.greedPriority == "full-first-v1" and #ids > 0
        and loot.greedTier ~= Rules.Status(s, s.accounts[ids[1]]) and loot.kind ~= "nongear" then
        greed(s, loot, time); return
    end
    if #ids == 0 then
        if loot.mode == "need" and not loot.rot then greed(s, loot, time)
        elseif loot.mode == "greed" then rot(s, loot, time)
        else loot.stage, loot.winner = "disenchant", nil end
        return
    end
    local candidates = {}
    if loot.tie then
        for _, id in ipairs(ids) do
            if loot.pending[id] then candidates[#candidates + 1] = id end
        end
        if #candidates == 0 then
            if loot.mode=="need" and loot.needResolution=="balance-v1" then hybrid(s,loot,time); return end
            loot.tie = nil
            if loot.fallback then greed(s, loot, time); return end
            resolve(s, loot, time)
            return
        end
    elseif loot.mode == "need" then
        local group = 6
        for _, id in ipairs(ids) do
            local priority = Rules.Priority(s.accounts[id], loot.need)
            if priority < group then group, candidates = priority, {id}
            elseif priority == group then candidates[#candidates + 1] = id end
        end
    else
        for _, id in ipairs(ids) do
            if loot.kind == "nongear" or Rules.Balance(s.accounts[id]) >= loot.greed then candidates[#candidates + 1] = id end
        end
        if #candidates == 0 then greed(s, loot, time); return end
    end
    local best, tied = -1, {}
    local values = loot.tie and loot.roundRolls or loot.rolls
    for _, id in ipairs(candidates) do
        local value = values[id]
        Check(value, "A claimant is missing a roll; finish both shared roll calls")
        if value > best then best, tied = value, {id}
        elseif value == best then tied[#tied + 1] = id end
    end
    if #tied == 1 then
        if loot.mode == "greed" and loot.kind ~= "nongear"
            and not Rules.WithinFloor(s, s.accounts[tied[1]], loot.greed) then
            rot(s, loot, time)
        else loot.stage, loot.winner = "ready", tied[1] end
    else
        window(loot, tied, time, true)
    end
end

function Rolls.handlers.start(s, e)
    local loot = context(s, e)
    Check(not loot.auction, "This item is sold by blind auction: open bidding instead of a roll call")
    Check(loot.stage == "collect", "Roll call already started")
    for id, offer in pairs(loot.offers or {}) do
        Check(loot.claims[id], "Awaiting popup choice from " .. offer.character
            .. "; record their actual choice manually if delivery is unavailable")
    end
    loot.rolls = {}
    local need = pool(s, loot, "need")
    if #need > 0 and loot.needResolution=="balance-v1" then hybrid(s,loot,e.time)
    elseif #need > 0 then loot.mode = "need"; window(loot, need, e.time)
    else greed(s, loot, e.time) end
end

-- What Start call would decide right now. It runs the same branch on a copy, so the live item never changes.
-- Nil while Start call would refuse (an offered player has not answered), so nothing is predicted early.
function Rolls.Preview(s, loot)
    if not (s and loot and loot.stage == "collect") or loot.auction then return nil end
    for id in pairs(loot.offers or {}) do
        if not loot.claims[id] then return nil end
    end
    local copy = addon.Copy(loot)
    copy.rolls = {}
    local need = pool(s, copy, "need")
    if #need > 0 and copy.needResolution=="balance-v1" then hybrid(s,copy,0)
    elseif #need > 0 then copy.mode = "need"; window(copy, need, 0)
    else greed(s, copy, 0) end
    return {stage = copy.stage, winner = copy.winner, mode = copy.mode, tie = copy.tie == true,
        fallback = copy.fallback == true, called = copy.pending or {}}
end

function Rolls.handlers.roll(s, e, d)
    local loot = context(s, e)
    Check(loot.stage == "rolling" and e.time < loot.deadline,
        "No open roll call (deadline is exclusive)")
    local _, id = Rules.Member(s, d.character)
    local claim = loot.claims[id]
    Check(claim and claim.active and loot.pending[id], "This account is not called in this roll window")
    addon.Integer(d.value, "/roll 1-100 result", 1)
    Check(d.value <= 100, "Only /roll 1-100 is valid")
    addon.Text(d.evidence, "Loot Master's observed /roll 1-100 result")
    Check(not loot.roundRolls[id], "One roll per account per call; existing valid rolls stand")
    loot.roundRolls[id] = d.value
    if not loot.tie or loot.mode=="need" and loot.needResolution=="balance-v1" and loot.round==1 then
        loot.rolls[id] = d.value
    end
end

function Rolls.handlers.rollrepair(s, e, d)
    local loot = context(s, e)
    Check(loot.stage == "rolling" or loot.stage == "ready", "Only the current item's recorded rolls can be corrected")
    local _, id = Rules.Member(s, d.character)
    Check(loot.claims[id] and loot.claims[id].active and loot.roundRolls[id],
        "Correction requires an existing valid roll from this round")
    addon.Integer(d.value, "Correct observed /roll 1-100 result", 1)
    Check(d.value <= 100, "Only /roll 1-100 is valid")
    addon.Text(d.reason, "Original roll-entry mistake and observed correct value (not a fresh roll)")
    loot.roundRolls[id] = d.value
    if not loot.tie or loot.mode=="need" and loot.needResolution=="balance-v1" and loot.round==1 then
        loot.rolls[id] = d.value
    end
    if loot.stage == "ready" then loot.winner = nil; resolve(s, loot, e.time) end
end

function Rolls.handlers.pass(s, e, d)
    local loot = context(s, e)
    Check(not (loot.auction and loot.auction.profile == "pwb"),
        "Silent bids cannot be withdrawn after the deadline; use the bid inbox to pass before it")
    Check(loot.stage ~= "disenchant", "All claims already withdrawn")
    local _, id = Rules.Account(s, d.character)
    addon.Text(d.evidence, "Explicit pass confirmation")
    Check(not (loot.auction and (loot.stage == "collect" or loot.stage == "bidding")),
        "Before bidding closes, a pass is simply not bidding")
    if not loot.claims[id] and loot.stage == "collect" then
        loot.claims[id] = {character = d.character, mode = "pass", active = false, evidence = d.evidence}
        return
    end
    Check(loot.claims[id] and loot.claims[id].active, "No active claim")
    loot.claims[id].active = false
    if loot.stage == "ready" then
        loot.winner = nil
        if loot.auction then addon.Auction.Resolve(s, loot, e.time)
        elseif loot.mode=="need" and loot.needResolution=="balance-v1" and not loot.tie then hybrid(s,loot,e.time)
        elseif loot.fallback then greed(s, loot, e.time)
        else resolve(s, loot, e.time) end
    end
end

function Rolls.handlers.close(s, e)
    local loot = context(s, e)
    Check(e.data.tieRollPolicy == nil or e.data.tieRollPolicy == "standing-v1", "Unsupported tie-roll policy")
    Check(loot.stage == "rolling" and e.time >= loot.deadline, "Wait until the shared 30-second deadline")
    local missing = {}
    for id in pairs(loot.pending) do
        if loot.claims[id].active and not loot.roundRolls[id] then missing[#missing + 1] = id end
    end
    if #missing > 0 and not loot.secondCall then
        loot.secondCall, loot.deadline = true, e.time + 30
        loot.pending = {}
        for _, id in ipairs(missing) do loot.pending[id] = true end
        -- Preserve the tied participants as well as their standing first-call rolls.
        if loot.tie then
            for id in pairs(loot.roundRolls) do loot.pending[id] = true end
        end
        return
    end
    if #missing > 0 and loot.auction and loot.auction.profile == "pwb" and loot.tie then
        if e.data.tieRollPolicy == "standing-v1" then
            loot.deadline = e.time + 30
            return
        end
        local tied = {}
        for id in pairs(loot.pending) do
            if loot.claims[id] and loot.claims[id].active then tied[#tied + 1] = id end
        end
        table.sort(tied)
        window(loot, tied, e.time, true)
        return
    end
    Check(not (loot.auction and loot.auction.profile == "pwb") or #missing == 0,
        "Locked bids cannot be removed for a missing roll; obtain the tied rolls or record a checked cancellation")
    -- Derived (replayed, never stored) so the finished copy's story can say why these claims ended.
    local missed
    if loot.opened and #missing > 0 then
        s.missedRolls = s.missedRolls or {}
        missed = s.missedRolls[loot.opened] or {}
        s.missedRolls[loot.opened] = missed
    end
    for _, id in ipairs(missing) do
        loot.claims[id].active = false
        if missed then missed[id] = true end
    end
    resolve(s, loot, e.time)
end

addon.Rolls = Rolls
