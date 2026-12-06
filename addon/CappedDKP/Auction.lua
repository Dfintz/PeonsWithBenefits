-- SPDX-License-Identifier: Apache-2.0
-- Original CappedDKP code: switchable loot rules, blind-auction bidding and weekly decay.
-- Records without a lootrules event replay exactly as before: PwB Loot (fixed prices) and no decay.
local _, addon = ...
local Check, Text, Integer, R = addon.Check, addon.Text, addon.Integer, addon.Rules
local A = {handlers = {}}
local WEEK = 7 * 24 * 60 * 60
A.DECAY_POLICY = "server-reset-v1"
-- Decay entries carrying a held-decay marker also decay held (pending) earnings; unmarked entries replay unchanged.
-- held-v1 entries decay them as if paid in; held-v2 entries (written now) also take what would go over the cap.
A.HELD_DECAY, A.HELD_DECAY_V1 = "held-v2", "held-v1"
A.LATE_CREDIT_DECAY = "reset-v1"
A.GUILD_LATE_DECAY = "guild-reset-v1"

A.DEFAULTS = {method = "capped", price = "second", minimum = 10, window = 30, decay = 0}
A.LIMITS = {minimum = {1, 1000}, window = {10, 120}, decay = {0, 50}}
A.METHOD_NAMES = {capped = "PwB Loot: Fixed prices", auction = "Blind auction"}
A.PRICE_NAMES = {full = "the full bid", second = "the second-highest bid + 1"}
A.SOURCES = {whisper = true, popup = true, manual = true}

local function points(a) return addon.Models.PointInfo.Attach(a.points) end

-- The recorded rules, or the defaults when the guild has never changed them.
function A.Config(s)
    local c = s and s.config and s.config.lootRules
    local result = addon.Copy(A.DEFAULTS)
    if c then for key, value in pairs(c) do result[key] = value end end
    return result
end

function A.Active(s) return A.Config(s).method == "auction" end

local function after(anchor, time)
    if anchor > time then return anchor end
    return anchor + (math.floor((time - anchor) / WEEK) + 1) * WEEK
end

function A.NextReset(s)
    local c = s and s.config and s.config.lootRules
    if not c or (c.decay or 0) <= 0 then return end
    if c.nextDecay then return c.nextDecay end
    if s.week then return after(s.week.finish, c.time) end
end

function A.ResetDue(s, time)
    Integer(time, "Server time", 0)
    local first = A.NextReset(s)
    if not first or time < first then return end
    local count = math.floor((time - first) / WEEK) + 1
    return {firstReset = first, lastReset = first + (count - 1) * WEEK, resets = count}
end

function A.Describe(s)
    if addon.Rulesets and (addon.Rulesets.PWB(s) or addon.Rulesets.Options(s)) then return addon.Rulesets.Describe(s) end
    local c = A.Config(s)
    local lines = {}
    if c.method == "auction" then
        lines[1] = "Loot rules: Blind auction. Players bid in secret by whisper or in the popup. Minimum bid "
            .. c.minimum .. " DKP, bidding stays open " .. c.window .. " seconds. You can bid up to the DKP you have."
        lines[2] = "Main-spec bids beat off-spec bids. Trials bid off spec only. The highest bid wins and pays "
            .. A.PRICE_NAMES[c.price] .. (c.price == "second" and " (a lone bid pays the minimum)" or "")
            .. ". Equal top bids /roll. Free non-gear items still go by /roll."
    else
        lines[1] = "Loot rules: PwB Loot: Fixed prices (Need and Greed)."
    end
    lines[#lines + 1] = c.decay > 0
        and ("Weekly decay: " .. c.decay .. "% of positive DKP at each fixed server reset. "
            .. "Pending earnings, held until a rank check, decay as if already paid in, losing what decay would have taken and anything over the cap. "
            .. "The recorder catches up missed resets before new records; starting a raid week never charges it twice.")
        or "Weekly decay: off."
    return table.concat(lines, "\n")
end

local function bounded(value, name, label)
    local limit = A.LIMITS[name]
    Integer(value, label, limit[1])
    Check(value <= limit[2], label .. " must be at most " .. limit[2])
end

-- Guild Master only, between items. It applies from the next item that opens.
function A.handlers.lootrules(s, e, d)
    R.Idle(s)
    R.RequireRole(s, e.actor, "leader")
    Check(d.method == "capped" or d.method == "auction", "Loot method must be capped or auction")
    Check(d.price == "full" or d.price == "second", "Price must be full (the bid) or second (second bid + 1)")
    bounded(d.minimum, "minimum", "Minimum bid")
    bounded(d.window, "window", "Bidding time in seconds")
    bounded(d.decay, "decay", "Weekly decay percent")
    Check(d.decayPolicy == nil or d.decayPolicy == A.DECAY_POLICY, "Unsupported weekly decay policy")
    Text(d.reason, "Reason for changing the loot rules")
    s.config.lootRules = {method = d.method, price = d.price, minimum = d.minimum,
        window = d.window, decay = d.decay, entry = e.id, time = e.time,
        decayPolicy = d.decayPolicy,
        nextDecay = d.decayPolicy and s.week and after(s.week.finish, e.time) or nil}
end

-- Called by the open handler. Non-gear stays a free /roll.
function A.Open(s, loot)
    local S = addon.Rulesets
    local pwb = S and S.PWB(s)
    local options = S and S.Options(s)
    if pwb and S.Method(s) == "council" then
        loot.council = {answers = {}, mainSpecFirst=options and options.mainSpecFirst,
            guildPolicy=options and S.CUSTOM_POLICY}
        return
    end
    if not A.Active(s) or loot.kind == "nongear" and not pwb then return end
    local c = A.Config(s)
    loot.auction = {rule = c.price, minimum = c.minimum, window = c.window, profile = pwb and "pwb" or nil,
        version = pwb and S.V2(s) and 2 or nil, guildPolicy=options and S.CUSTOM_POLICY,
        mainSpecFirst=options and options.mainSpecFirst}
end

local function context(s, e)
    R.RequireRole(s, e.actor, "lootmasters")
    R.ActiveWeek(s, e.time)
    Check(s.loot, "No current item")
    return s.loot
end

function A.handlers.bidopen(s, e)
    local loot = context(s, e)
    Check(loot.auction, "This item is not sold by auction")
    Check(loot.stage == "collect", "Bidding is already open or finished for this item")
    local d = e.data
    if loot.auction.version == 2 then
        Text(d.evidence, "Actual loot announcement in raid")
        loot.bidBook, loot.bidPasses = {}, {}
    elseif loot.auction.profile == "pwb" then
        Check(type(d.eligible) == "table", "Review the eligible main-spec characters before announcing bidding")
        Text(d.evidence, "Actual loot announcement and reviewed genuine main-spec upgrades")
        loot.auction.eligibleMS, loot.auction.eligibleMSSpec = {}, {}
        for _, character in ipairs(d.eligible) do
            local a, id = R.Member(s, character)
            addon.Policy.RequirePaid(s, id, loot.run)
            Check(not loot.auction.eligibleMS[id], "List each eligible account once")
            Check(s.specs[character] and s.specs[character] ~= "", "Declare the raiding spec first")
            loot.auction.eligibleMS[id] = character
            loot.auction.eligibleMSSpec[id] = s.specs[character]
        end
        loot.bidBook, loot.bidPasses = {}, {}
    end
    loot.stage = "bidding"
    loot.deadline = e.time + loot.auction.window
    loot.auction.opened = e.time
end

local function eligible(s, loot, id, claim)
    local a = s.accounts[id]
    if not (claim.active and claim.mode == "bid" and a and not a.departed) then return false end
    if R.Balance(a) < claim.bid then return false end
    if claim.bidSpec == "ms" and not R.CanNeed(s, a) then return false end
    if addon.Policy and addon.Policy.Active(s) then
        if not addon.Policy.Known(a) or addon.Policy.Suspended(s, id, loot.run) then return false end
    end
    return true
end

-- Valid bids of the winning group (main spec if any, else off spec), highest first; ties by account.
function A.Ranked(s, loot)
    local ms, os = {}, {}
    for id, claim in pairs(loot.claims) do
        if eligible(s, loot, id, claim) then
            local list = claim.bidSpec == "ms" and ms or os
            list[#list + 1] = id
        end
    end
    local group, spec = ms, "ms"
    if #ms == 0 then group, spec = os, "os" end
    if loot.auction.mainSpecFirst == false then
        group,spec = {}, "all"
        for _, id in ipairs(ms) do group[#group+1] = id end
        for _, id in ipairs(os) do group[#group+1] = id end
    end
    table.sort(group, function(x, y)
        local a, b = loot.claims[x].bid, loot.claims[y].bid
        if a ~= b then return a > b end
        return x < y
    end)
    return group, #group > 0 and spec or nil
end

function A.Price(loot, group, winner)
    local bid = loot.claims[winner].bid
    if loot.auction.rule == "full" then return bid end
    for _, id in ipairs(group) do
        if id ~= winner then return math.min(bid, loot.claims[id].bid + 1) end
    end
    return math.min(bid, loot.auction.minimum)
end

-- Decides the winner from the recorded bids. Equal top bids /roll in the shared roll window; a later
-- call uses that round's rolls, and only reopens the roll when the tied set changed.
function A.Resolve(s, loot, time)
    loot.winner, loot.mode = nil, "auction"
    local group, spec = A.Ranked(s, loot)
    if #group == 0 then
        loot.stage, loot.pending, loot.auction.price, loot.auction.group = "disenchant", {}, nil, nil
        return
    end
    local top, tied = loot.claims[group[1]].bid, {}
    for _, id in ipairs(group) do
        if loot.claims[id].bid == top then tied[#tied + 1] = id end
    end
    local winner = tied[1]
    if #tied > 1 then
        local rolls, pending, best, leaders, called = loot.roundRolls or {}, loot.pending or {}, -1, {}, 0
        for _, id in ipairs(tied) do
            if pending[id] then
                called = called + 1
                local value = rolls[id]
                if not value then called = -math.huge
                elseif value > best then best, leaders = value, {id}
                elseif value == best then leaders[#leaders + 1] = id end
            end
        end
        if called < 1 then addon.Rolls.Window(loot, tied, time, true); return end
        if #leaders > 1 then addon.Rolls.Window(loot, leaders, time, true); return end
        winner = leaders[1]
    end
    loot.stage, loot.winner = "ready", winner
    loot.auction.group, loot.auction.price = spec, A.Price(loot, group, winner)
end

-- Closes bidding with the Loot Master's checked list. Every bid must be valid; the client drops
-- invalid ones and shows why before recording.
function A.handlers.bids(s, e, d)
    local loot = context(s, e)
    Check(loot.auction and loot.stage == "bidding", "Open bidding first")
    Check(e.time >= loot.deadline, "Wait until bidding time is over")
    Check(type(d.bids) == "table", "Bid list required (it may be empty)")
    if loot.auction.profile == "pwb" then
        R.RequireRole(s, d.checker, "officers")
        Check(s.characters[d.checker] and s.characters[d.checker] ~= s.characters[e.actor],
            "A different officer must verify the locked bid list")
        Text(d.evidence, "Reviewed eligibility and locked bids")
        local received = 0
        for _ in pairs(loot.bidBook) do received = received + 1 end
        Check(#d.bids == received, "Record every locked bid exactly as received before the deadline")
        for _, bid in ipairs(d.bids) do
            local old = loot.bidBook[s.characters[bid.character]]
            Check(old and old.character == bid.character and old.amount == bid.amount
                and old.spec == bid.spec and old.source == bid.source,
                "The locked bids cannot be added, changed or withdrawn after the deadline")
        end
    end
    local v2 = addon.Policy and addon.Policy.Active(s)
    local seen, count = {}, 0
    for key in pairs(d.bids) do
        count = count + 1
        Check(type(key) == "number" and d.bids[key] ~= nil, "Bid list must be a plain list")
    end
    Check(count == #d.bids, "Bid list must be a plain list")
    for _, bid in ipairs(d.bids) do
        Check(type(bid) == "table", "Each bid needs a character, amount and spec")
        local a, id = R.Member(s, bid.character)
        Check(not seen[id], "One bid per person, including all alts: " .. bid.character)
        seen[id] = true
        Integer(bid.amount, "Bid from " .. bid.character, 1)
        Check(bid.amount >= loot.auction.minimum,
            bid.character .. " bid below the minimum of " .. loot.auction.minimum .. " DKP")
        Check(bid.amount <= R.Balance(a), bid.character .. " bid more DKP than they have")
        Check(bid.spec == "ms" or bid.spec == "os", "A bid is main spec (ms) or off spec (os)")
        Check(bid.spec == "os" or R.CanNeed(s, a), bid.character .. " is a trial and can bid off spec only")
        Check(A.SOURCES[bid.source], "Bid source must be whisper, popup or manual")
        if v2 then addon.Policy.RequirePaid(s, id, loot.run) end
        loot.claims[id] = {character = bid.character, spec = s.specs[bid.character], mode = "bid",
            bid = bid.amount, bidSpec = bid.spec, source = bid.source, active = true}
    end
    loot.pending, loot.roundRolls, loot.rolls = {}, {}, {}
    loot.auction.closed = e.time
    A.Resolve(s, loot, e.time)
end

-- The award branch for an auction winner. Returns the cost and whether it counts as weekly Need.
function A.AwardCost(s, loot, id)
    local claim = loot.claims[id]
    Check(claim and claim.mode == "bid" and loot.auction.price, "Resolve the bids first")
    local a = s.accounts[id]
    Check(R.Balance(a) >= loot.auction.price, "The winner can no longer afford the auction price")
    return loot.auction.price, loot.auction.profile ~= "pwb" and claim.bidSpec == "ms"
end

-- What a positive amount loses over the resets: each takes percent of what remains, rounded down.
local function compounded(amount, percent, resets)
    if amount <= 0 then return 0 end
    local remaining = amount
    for _ = 1, resets do
        local loss = math.floor(remaining * percent / 100)
        if loss == 0 then break end
        remaining = remaining - loss
    end
    return amount - remaining
end

local function decayBalances(s, percent, resets)
    local rows = {}
    for id, a in pairs(s.accounts) do
        local before = R.Balance(a)
        if not a.departed and before > 0 then
            local loss = compounded(before, percent, resets)
            if loss > 0 then
                points(a):AddSpent(loss)
                a.points.decayed = (a.points.decayed or 0) + loss
                rows[id] = {previousBalance = before, decayed = loss, balance = R.Balance(a)}
            end
        end
    end
    return rows
end

local function guildCaps(s)
    local options = addon.Rulesets and addon.Rulesets.Options(s)
    if options then return {full=options.capEnabled and options.fullCap or 0,
        trial=options.capEnabled and options.trialCap or 0} end
end

-- Keep the effective balance at each reset so backdated earnings share that reset's rounding.
local function rememberResets(s, d, percent, entry)
    local options = addon.Rulesets and addon.Rulesets.Options(s)
    if not (addon.Rulesets and addon.Rulesets.PWB(s) or options) then return end
    local balances,caps = {}, options and {} or nil
    for id, a in pairs(s.accounts) do
        balances[id] = not a.departed and R.Balance(a) or false
        if caps then
            local cap = R.Cap(s,a)
            caps[id] = cap == math.huge and 0 or cap
        end
    end
    local paid = options and addon.Copy(balances)
    if d.heldDecay then
        for _, record in pairs(s.pendingCredits or {}) do
            local a = s.accounts[record.account]
            if a and not a.departed and not record.settled
                and not (a.lastDeparture and record.entry < a.lastDeparture) then
                balances[record.account] = balances[record.account] + record.amount
            end
        end
    end
    s.resetCreditHistory = s.resetCreditHistory or {}
    if caps then
        for id,cap in pairs(caps) do
            if cap > 0 and balances[id] then balances[id] = math.min(balances[id],cap) end
        end
    end
    for index = 1, d.resets do
        local history = s.resetCreditHistory
        history[#history + 1] = {time = d.firstReset + (index - 1) * WEEK, percent = percent,
            balances = addon.Copy(balances), caps=addon.Copy(caps), late = {},
            entry=options and entry or nil, paidBalances=addon.Copy(paid),
            heldDecay=options and d.heldDecay or nil, limits=guildCaps(s)}
        for id, balance in pairs(balances) do
            if balance then balances[id] = balance - compounded(balance, percent, 1) end
        end
        for id, balance in pairs(paid or {}) do
            if balance then paid[id] = balance - compounded(balance, percent, 1) end
        end
    end
end

function A.LateCredit(s, id, amount, killed, capAware)
    local remaining,forfeited,steps = amount,0,{}
    for _, reset in ipairs(s.resetCreditHistory or {}) do
        if reset.time > killed and reset.balances[id] ~= false then
            if capAware and reset.paidBalances and reset.heldDecay == A.HELD_DECAY then
                steps[#steps+1] = {entry=reset.entry, reset=reset.time,
                    balance=reset.paidBalances[id] or 0, percent=reset.percent, resets=1,
                    caps=addon.Copy(reset.limits)}
            end
            local earlier = reset.late[id] or 0
            local balance = (reset.balances[id] or 0) + earlier
            local cap = capAware and reset.caps and reset.caps[id]
            if cap == 0 and reset.limits then
                local known = addon.Policy.Known(s.accounts[id])
                if known then cap = reset.limits[known.status] end
            end
            if cap and cap > 0 then
                local lost = math.max(0,remaining-math.max(0,cap-balance))
                remaining,forfeited = remaining-lost,forfeited+lost
            end
            local loss = compounded(balance + remaining, reset.percent, 1) - compounded(balance, reset.percent, 1)
            reset.late[id] = earlier + remaining
            remaining = remaining - loss
        end
    end
    return remaining, amount - remaining - forfeited, forfeited, steps
end

local function killOrder(left, right)
    local a, b = left.record, right.record
    if (a.killed or 0) ~= (b.killed or 0) then return (a.killed or 0) < (b.killed or 0) end
    if a.entry ~= b.entry then return a.entry < b.entry end
    return left.token < right.token
end

-- One reset charge on an account's held earnings, as if they sat paid in on top of balance. First anything
-- over the cap goes, from the latest kills (paid-in credits fill the cap in kill order); then the kept part
-- loses the decay of balance plus kept, less the decay of the balance alone. Each item bears a share of that
-- by what it keeps; rounding units go to the largest remainders, then the earliest kill. Items carry .amount.
local function heldStep(list, balance, cap, percent, resets)
    table.sort(list, killOrder)
    local held = 0
    for index, item in ipairs(list) do
        item.index, item.share, item.take, item.remainder = index, 0, 0, 0
        held = held + item.amount
    end
    local capped = math.max(0, held - math.max(0, cap - balance))
    local left = capped
    for index = #list, 1, -1 do
        local item = list[index]
        item.take = math.min(item.amount, left)
        left = left - item.take
    end
    local kept = held - capped
    local loss = kept > 0 and compounded(balance + kept, percent, resets) - compounded(balance, percent, resets) or 0
    if loss > 0 then
        local spare = loss
        for _, item in ipairs(list) do
            local rest = item.amount - item.take
            item.share = math.floor(rest * loss / kept)
            item.remainder = rest * loss % kept
            spare = spare - item.share
        end
        local order = {}
        for index, item in ipairs(list) do order[index] = item end
        table.sort(order, function(x, y)
            if x.remainder ~= y.remainder then return x.remainder > y.remainder end
            return x.index < y.index
        end)
        for index = 1, spare do order[index].share = order[index].share + 1 end
    end
    return held, capped, loss
end

-- Departed players and reconciliation holds stay frozen. held-v1 never caps and skips emptied records;
-- held-v2 caps at the account's current cap and records each charge, so settlement can apply the verified cap.
local function decayHeld(s, percent, resets, version, entry, reset)
    local v2, accounts = version == A.HELD_DECAY, {}
    for token, record in pairs(s.pendingCredits or {}) do
        local a = s.accounts[record.account]
        if not record.settled and a and not a.departed and not (a.lastDeparture and record.entry < a.lastDeparture)
            and (v2 or record.amount > 0) then
            Check(v2 or not record.held2, "Held earnings already decay under " .. A.HELD_DECAY .. "; update the addon")
            local list = accounts[record.account]
            if not list then list = {}; accounts[record.account] = list end
            list[#list + 1] = {token = token, record = record, amount = record.amount}
        end
    end
    local rows = {}
    for id, list in pairs(accounts) do
        local a = s.accounts[id]
        local balance = R.Balance(a)
        local held, capped, loss = heldStep(list, balance, v2 and R.Cap(s, a) or math.huge, percent, resets)
        for _, item in ipairs(list) do
            local record = item.record
            if v2 then
                record.held2 = record.held2
                    or {base = record.amount, earned = record.earned, decayed = record.decayed, steps = {}}
                local steps = record.held2.steps
                steps[#steps + 1] = {entry = entry, balance = balance, percent = percent, resets = resets,
                    reset = reset, caps = reset and guildCaps(s) or nil}
            end
            if item.share + item.take > 0 then
                record.earned = record.earned or record.amount
                record.decayed = (record.decayed or 0) + item.share
                if item.take > 0 then record.capped = (record.capped or 0) + item.take end
                record.amount = record.amount - item.share - item.take
            end
        end
        if loss > 0 or capped > 0 then
            rows[id] = {previousHeld = held, decayed = loss, held = held - capped - loss,
                capped = capped > 0 and capped or nil}
        end
    end
    return rows
end

-- Settlement assumes the verified rank for the whole pending period, so it reruns every held-v2 charge on an
-- account's records with the cap at release (or recorded guild limits) and each charge's recorded balance.
-- With the cap unchanged this
-- reproduces the charges exactly; a rank verified after a reset has its cap applied to that reset too.
function A.ReplayHeld(list, cap, status)
    local groups, order, items = {}, {}, {}
    for _, entry in ipairs(list) do
        local held2 = entry.record.held2
        if held2 then
            local item = {token = entry.token, record = entry.record, amount = held2.base, shares = 0, takes = 0}
            items[#items + 1] = item
            for _, step in ipairs(held2.steps) do
                local charges = groups[step.entry]
                if not charges then charges = {}; groups[step.entry] = charges end
                local key = step.reset or 0
                local group = charges[key]
                if not group then
                    group = {step = step, list = {}}
                    charges[key] = group
                    order[#order + 1] = group
                end
                group.list[#group.list + 1] = item
            end
        end
    end
    table.sort(order, function(left,right)
        if left.step.entry ~= right.step.entry then return left.step.entry < right.step.entry end
        return (left.step.reset or 0) < (right.step.reset or 0)
    end)
    for _, group in ipairs(order) do
        local historical = group.step.caps and group.step.caps[status]
        local limit = historical and (historical == 0 and math.huge or historical) or cap
        heldStep(group.list, group.step.balance, limit, group.step.percent, group.step.resets)
        for _, item in ipairs(group.list) do
            item.shares, item.takes = item.shares + item.share, item.takes + item.take
            item.amount = item.amount - item.share - item.take
        end
    end
    for _, item in ipairs(items) do
        local record, held2 = item.record, item.record.held2
        local touched = item.shares + item.takes > 0
        record.amount = item.amount
        record.earned = held2.earned or (touched and held2.base or nil)
        record.decayed = touched and (held2.decayed or 0) + item.shares or held2.decayed
        record.capped = item.takes > 0 and item.takes or nil
    end
end

-- "E earned, D lost to weekly decay, K over the cap" for a held record a reset charge reduced; nil otherwise.
function A.HeldNote(record)
    local parts = {}
    if (record.decayed or 0) > 0 then parts[#parts + 1] = record.decayed .. " lost to weekly decay" end
    if (record.capped or 0) > 0 then parts[#parts + 1] = record.capped .. " over the cap" end
    if #parts > 0 then return record.earned .. " earned, " .. table.concat(parts, ", ") end
end

local function mergeDecayRows(total, rows)
    for id, row in pairs(rows) do
        local previous = total[id]
        if previous then
            previous.decayed = previous.decayed + row.decayed
            previous.balance, previous.held = row.balance, row.held
            if row.capped then previous.capped = (previous.capped or 0) + row.capped end
        else total[id] = row end
    end
end

-- A separate journal entry keeps reset charges independent of manual raid-week setup.
function A.handlers.decay(s, e, d)
    R.RequireRole(s, e.actor, "lootmasters")
    Check(d.heldDecay == nil or d.heldDecay == A.HELD_DECAY or d.heldDecay == A.HELD_DECAY_V1,
        "Unsupported held-earnings decay policy; update the addon")
    local due = A.ResetDue(s, e.time)
    Check(due, "No server reset decay is due")
    Check(d.firstReset == due.firstReset and d.lastReset == due.lastReset and d.resets == due.resets,
        "Decay must cover exactly the due fixed server resets")
    local c = s.config.lootRules
    rememberResets(s, d, c.decay, e.id)
    -- Held earnings are measured against the balance before this charge.
    local held, decay
    if addon.Rulesets and addon.Rulesets.Options(s) then
        held, decay = {}, {}
        -- Individual reset identities let late confirmations join the same historical held charge.
        for index = 1, due.resets do
            if d.heldDecay then
                mergeDecayRows(held, decayHeld(s, c.decay, 1, d.heldDecay, e.id,
                    due.firstReset + (index-1)*WEEK))
            end
            mergeDecayRows(decay, decayBalances(s, c.decay, 1))
        end
    else
        held = d.heldDecay and decayHeld(s, c.decay, due.resets, d.heldDecay, e.id)
        decay = decayBalances(s, c.decay, due.resets)
    end
    e.result = {decayPercent = c.decay, decay = decay,
        firstReset = due.firstReset, lastReset = due.lastReset, resets = due.resets}
    if held and next(held) then e.result.held = held end
    c.decayPolicy, c.nextDecay = A.DECAY_POLICY, due.lastReset + WEEK
end

function A.Decay(s, e)
    local c = s.config and s.config.lootRules
    if not c then return end
    if c.decayPolicy == A.DECAY_POLICY then
        if c.nextDecay then
            Check((s.week.start - c.nextDecay) % WEEK == 0,
                "The raid week must stay on the recorded fixed server reset schedule")
        else
            c.nextDecay = s.week.finish
        end
        return
    end
    -- Historical week entries retain their original results; new writes catch up through "decay".
    if (c.decay or 0) > 0 then
        e.result = {decayPercent = c.decay, decay = decayBalances(s, c.decay, 1)}
    end
end

addon.Auction = A
