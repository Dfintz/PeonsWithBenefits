-- SPDX-License-Identifier: Apache-2.0
-- Original disposable fixtures. Never attaches practice events to SavedVariables.
local _, addon = ...
local Practice = {}
local Check = addon.Check
local evidence = "TEST MODE: fictional practice evidence; no live kill, roll or handover"
local names = {
    leader = "Trainer-Practice", officer = "Checker-Practice",
    alpha = "Alpha-Practice", bravo = "Bravo-Practice", charlie = "Charlie-Practice"
}
-- The fictional stand-in item has no client data; practice windows show this name for it.
local ITEM, ITEM_NAME = 100, "Practice item"
Practice.ITEM, Practice.ITEM_NAME = ITEM, ITEM_NAME
-- Fictional classes so practice names are class-coloured like live ones. Display only, never journaled.
local classes = {
    ["Trainer-Practice"] = "PALADIN", ["Checker-Practice"] = "PRIEST", ["Alpha-Practice"] = "WARRIOR",
    ["AlphaAlt-Practice"] = "HUNTER", ["Bravo-Practice"] = "MAGE", ["Charlie-Practice"] = "ROGUE"
}
local scenarios = {
    need = "Unique Need winner",
    tie = "Three-way Need tie at cap",
    debt = "Least-negative Need winner",
    missed = "Missing rolls and second call",
    greed = "Unaffordable Greed fallback tie",
    progression = "Half-price non-Need progression",
    refund = "Capped refund forfeiture",
    group = "Group test in a real party or raid"
}

-- Group test: a disposable ledger built only from the parameters the host broadcasts, so every client in the
-- group builds the same starting journal (same events, times and hashes) and sync carries only later changes.
-- The checker is fictional; a hyphenated "-GroupTest" name can never be a real character on either naming mode.
local GROUP_CHECKER, GROUP_ITEM, GROUP_RUN = "Checker-GroupTest", 6948, "group-test"
local GROUP_RANK, GROUP_SPEC = "Group test member", "Group test main spec"
local GROUP_LIMIT, GROUP_STEP = 40, 5
Practice.GROUP_CHECKER, Practice.GROUP_ITEM, Practice.GROUP_RUN = GROUP_CHECKER, GROUP_ITEM, GROUP_RUN
Practice.GROUP_MODES = {tie = "Tie test", clear = "Clear winner"}

function Practice.Scenarios()
    local result = {}
    for _, key in ipairs({"need", "tie", "debt", "missed", "greed", "progression", "refund"}) do
        result[#result + 1] = {key = key, title = scenarios[key]}
    end
    return result
end

-- These scenarios rehearse the historical fixed-price rules, including old auction commands.
local function historicalSetup(ledger, data)
    Check(ledger.practice and #ledger.database.events==0, "Historical setup is only for empty practice fixtures")
    local entry={version=1,id=1,kind="setup",actor=ledger.actor,time=ledger.clock(),data=addon.Copy(data)}
    entry.data.membershipPolicy="membership-v1"
    local candidate=addon.Copy(ledger.state)
    addon.Rules.Apply(candidate,entry)
    ledger:Commit(entry,candidate,addon.Copy(entry))
end

function Practice.Build(scenario, clock)
    Check(scenarios[scenario] and scenario ~= "group",
        "Unknown practice scenario; use need, tie, debt, missed, greed, progression or refund")
    local now = clock()
    addon.Integer(now, "Practice time", 0)
    local ledger = addon.Ledger.New({version = 1, events = {}}, names.leader, clock)
    ledger.practice = scenario
    local function practiceRank(name)
        return (name == names.leader or name == names.officer) and "Practice officer" or "Practice member"
    end
    -- Fictional, always-fresh roster so rank-to-role mapping can be rehearsed without the live guild.
    ledger.rankProvider = function()
        local ranks = {}
        for _, name in pairs(names) do ranks[name] = practiceRank(name) end
        return {ranks = ranks, fresh = true, readAt = clock()}
    end
    ledger.rosterProvider = function()
        local members = {}
        for _, name in pairs(names) do
            members[#members + 1] = {name = name, rank = practiceRank(name), online = true}
        end
        members[#members + 1] = {name = "AlphaAlt-Practice", rank = "Practice member", online = false}
        table.sort(members, function(a, b) return a.name < b.name end)
        return {members = members, fresh = true, readAt = clock(), practice = true,
            ranks = {{name = "Practice officer", index = 0}, {name = "Practice member", index = 1}}}
    end
    local function record(kind, data) return ledger:Execute(kind, data) end
    historicalSetup(ledger, {cap = 100, leader = names.leader, officers = {names.leader, names.officer},
        lootmasters = {names.leader}, raidleaders = {names.leader}})
    record("rankmap", {rank = "Practice member", status = "full", reason = evidence})
    record("rankmap", {rank = "Practice officer", status = "full", reason = evidence})
    for _, id in ipairs({"leader", "officer", "alpha", "bravo", "charlie"}) do
        record("account", {id = id, character = names[id], spec = "Fictional practice main spec"})
    end
    record("alt", {id = "alpha", character = "AlphaAlt-Practice", spec = "Fictional practice alt"})
    record("adopt", {region = "FICTIONAL TEST REGION", reason = evidence})
    record("cap", {value = 100, reason = "TEST MODE fixture cap, not a live rules change"})
    record("tier", {name = "Practice only", guide = "TEST FIXTURE - not a guild-adopted guide",
        phase = "Practice", criteria = evidence})
    record("classify", {item = ITEM, category = "normal", rankOneSpecs = 0, evidence = evidence})
    record("matrix", {item = ITEM, spec = "Fictional practice main spec", kind = "minor", evidence = evidence})
    record("matrix", {item = ITEM, spec = "Fictional practice alt", kind = "minor", evidence = evidence})
    record("lock")
    record("week", {start = now, finish = now + 604800, region = "FICTIONAL TEST REGION", evidence = evidence})
    if scenario == "progression" then
        record("plan", {id = "practice-plan", item = ITEM, character = names.alpha,
            legitimate = false, duplicateTier = false, approval = names.officer, reason = evidence,
            requirement = "TEST public encounter/role requirement"})
    end
    record("run", {id = "practice-run", raid = "Deeps", group = "practice-group", evidence = evidence})
    record("boss", {run = "practice-run", boss = 1,
        present = {names.alpha, names.bravo, names.charlie}, evidence = evidence, killed = now,
        checker = names.officer})
    local targets = scenario == "tie" and {100, 100, 100}
        or scenario == "debt" and {-10, -20, -30}
        or scenario == "greed" and {-10, -10, -30}
        or scenario == "missed" and {100, 100, 100}
        or scenario == "refund" and {100, 60, 30}
        or scenario == "progression" and {0, 0, 0}
        or {90, 60, 30}
    for i, id in ipairs({"alpha", "bravo", "charlie"}) do
        record("adjust", {character = names[id],
            amount = targets[i] - addon.Rules.Balance(ledger.state.accounts[id]), reason = evidence})
    end
    record("drop", {run = "practice-run", boss = 1, item = ITEM, quantity = 1, evidence = evidence})
    local drop
    for id in pairs(ledger.state.drops) do drop = id end
    record("opendrop", {id = drop, order = evidence, kind = "gear", method = "master"})
    if scenario ~= "progression" then
        for _, id in ipairs({"alpha", "bravo", "charlie"}) do
            record("claim", {character = names[id], mode = scenario == "greed" and "greed" or "need",
                mainSpecNeed = scenario ~= "greed", duplicateTier = false, evidence = evidence})
        end
        if scenario == "refund" then
            record("start")
            local award = record("award", {character = names.alpha, mainSpecNeed = true,
                tradeUntil = now + 3600, evidence = evidence, checker = names.officer})
            record("adjust", {character = names.alpha, amount = 50, reason = evidence})
            ledger.practiceAward = award
        end
    end
    if addon.Client and addon.Client.RememberClass then
        for character, token in pairs(classes) do addon.Client.RememberClass(character, token) end
    end
    return ledger
end

-- The host's broadcast parameters, checked and normalized; the same input must give the same journal anywhere.
function Practice.GroupParams(params)
    Check(type(params) == "table", "Group test parameters are missing")
    local id, host, mode, start, list = params.id, params.host, params.mode, params.start, params.roster
    Check(type(id) == "string" and #id <= 40 and id:match("^%d+%-%d+$") ~= nil, "Invalid group test id")
    Check(Practice.GROUP_MODES[mode], "Group test mode must be tie or clear")
    addon.Integer(start, "Group test start time", 0)
    Check(type(list) == "table" and #list >= 1 and #list <= GROUP_LIMIT,
        "A group test needs 1 to " .. GROUP_LIMIT .. " characters")
    local roster, seen, keys = {}, {}, 0
    for _ in pairs(list) do keys = keys + 1 end
    Check(keys == #list, "The group test roster must be a plain list")
    for index = 1, #list do
        local name = list[index]
        Check(type(name) == "string" and #name <= 64 and name:match("%S") ~= nil and not name:find("[%c|]"),
            "Invalid group test character name")
        Check(name ~= GROUP_CHECKER and not seen[name], "The group test roster repeats a name or uses the test checker's")
        seen[name], roster[index] = true, name
    end
    table.sort(roster)
    Check(type(host) == "string" and seen[host], "The group test host must be in its roster")
    return {id = id, host = host, mode = mode, start = start, roster = roster}
end

-- Fictional, always-fresh rank and roster reads for the test's characters, taken at time().
local function groupProviders(roster, time)
    local everyone = {GROUP_CHECKER}
    for _, name in ipairs(roster) do everyone[#everyone + 1] = name end
    table.sort(everyone)
    local function ranks()
        local result = {}
        for _, name in ipairs(everyone) do result[name] = GROUP_RANK end
        return {ranks = result, fresh = true, readAt = time()}
    end
    local function members()
        local result = {}
        for _, name in ipairs(everyone) do result[#result + 1] = {name = name, rank = GROUP_RANK, online = true} end
        return {members = result, fresh = true, readAt = time(), practice = true,
            ranks = {{name = GROUP_RANK, index = 0}}}
    end
    return ranks, members, everyone
end

local function groupInfo(p, genesis)
    return {id = p.id, host = p.host, mode = p.mode, start = p.start, roster = addon.Copy(p.roster), genesis = genesis}
end

-- Builds the starting journal as the host at the fixed start time, then hands the ledger to this client's own
-- character and the real clock. Rank snapshots read the fixed time only while building.
function Practice.BuildGroup(params, actor, clock)
    local p = Practice.GroupParams(params)
    local now = p.start
    local time = function() return now end
    local ledger = addon.Ledger.New({version = 1, events = {}}, p.host, function() return time() end)
    ledger.practice = "group"
    local everyone
    ledger.rankProvider, ledger.rosterProvider, everyone = groupProviders(p.roster, function() return time() end)
    local evidence = "GROUP TEST " .. p.id .. ": throwaway test DKP, not a live record"
    local function record(kind, data) return ledger:Execute(kind, data) end
    historicalSetup(ledger, {cap = 100, leader = p.host, officers = everyone, lootmasters = p.roster, raidleaders = {p.host}})
    record("rankmap", {rank = GROUP_RANK, status = "full", reason = evidence})
    for _, name in ipairs(everyone) do record("account", {id = name, character = name, spec = GROUP_SPEC}) end
    record("adopt", {region = "GROUP TEST REGION", reason = evidence})
    record("cap", {value = 100, reason = "GROUP TEST fixture cap, not a live rules change"})
    record("tier", {name = "Group test", guide = "TEST FIXTURE - not a guild-adopted guide",
        phase = "Group test", criteria = evidence})
    record("classify", {item = GROUP_ITEM, category = "normal", rankOneSpecs = 0, evidence = evidence})
    record("matrix", {item = GROUP_ITEM, spec = GROUP_SPEC, kind = "minor", evidence = evidence})
    record("lock")
    record("week", {start = now, finish = now + 604800, region = "GROUP TEST REGION", evidence = evidence})
    record("run", {id = GROUP_RUN, raid = "Deeps", group = GROUP_RUN, evidence = evidence})
    record("boss", {run = GROUP_RUN, boss = 1, present = p.roster, evidence = evidence, killed = now,
        checker = GROUP_CHECKER})
    for index, name in ipairs(p.roster) do
        local target = p.mode == "tie" and 100 or 100 - GROUP_STEP * (index - 1)
        local amount = target - addon.Rules.Balance(ledger.state.accounts[name])
        if amount ~= 0 then record("adjust", {character = name, amount = amount, reason = evidence}) end
    end
    ledger.groupTest = groupInfo(p, #ledger.database.events)
    time = clock or time
    ledger.actor, ledger.clock = actor or p.host, time
    return ledger
end

-- An empty test copy for a client whose addon builds a different starting journal: it downloads the host's.
function Practice.EmptyGroup(params, actor, clock)
    local p = Practice.GroupParams(params)
    Check(type(actor) == "string" and type(clock) == "function", "An empty group test copy needs its owner and clock")
    local ledger = addon.Ledger.New({version = 1, events = {}}, actor, clock)
    ledger.practice = "group"
    ledger.rankProvider, ledger.rosterProvider = groupProviders(p.roster, clock)
    ledger.groupTest = groupInfo(p, 0)
    return ledger
end

-- The chain head after the starting journal: equal heads mean two clients built the same test.
function Practice.GroupHead(ledger)
    Check(ledger and ledger.groupTest and addon.Chain, "Group test hashing is unavailable")
    local events = {}
    for index = 1, ledger.groupTest.genesis do events[index] = ledger.database.events[index] end
    return (addon.Chain.Extend(addon.Chain.ZERO, events))
end

-- Balances in a new test, by name, so the host can say who wins a Clear winner test.
function Practice.GroupBalances(ledger)
    local result = {}
    for _, name in ipairs(ledger.groupTest and ledger.groupTest.roster or {}) do
        result[#result + 1] = {name = name, balance = addon.Rules.Balance(ledger.state.accounts[name])}
    end
    return result
end

function Practice.CheckEntry(ledger)
    Check(ledger, "A readable local ledger is required for practice mode")
    Check(ledger.practice or not ledger.state.loot, "Finish or cancel the live item before entering practice mode")
    local live = ledger.liveContext or (not ledger.practice and ledger)
    if live and addon.Policy.Active(live.state) and live.state.week
        and addon.Client and addon.Client.WeeklyResetCheck then
        local check = addon.Client.WeeklyResetCheck(live.state.week)
        Check(not (check.available and not check.matches),
            "Live weekly reset API disagrees with the recorded boundary; practice blocked. Reconcile with officers before continuing")
    end
end

function Practice.Enter(ledger, candidate)
    Practice.CheckEntry(ledger)
    Check(candidate and scenarios[candidate.practice] and candidate.database ~= ledger.database,
        "Build a separate practice scenario before entering test mode")
    if not ledger.practice then
        ledger.liveContext = {
            database = ledger.database, state = ledger.state, actor = ledger.actor, clock = ledger.clock,
            rankProvider = ledger.rankProvider, rosterProvider = ledger.rosterProvider
        }
    end
    ledger.database, ledger.state = candidate.database, candidate.state
    ledger.actor, ledger.clock = candidate.actor, candidate.clock
    ledger.rankProvider, ledger.rosterProvider = candidate.rankProvider, candidate.rosterProvider
    ledger.practice, ledger.practiceAward = candidate.practice, candidate.practiceAward
    ledger.groupTest = candidate.practice == "group" and candidate.groupTest or nil
    if ledger.InvalidateExports then ledger:InvalidateExports() end
    ledger.contextRevision = (ledger.contextRevision or 0) + 1
end

function Practice.Exit(ledger)
    Check(ledger and ledger.practice and ledger.liveContext, "Practice mode is not active")
    local live = ledger.liveContext
    ledger.database, ledger.state = live.database, live.state
    ledger.actor, ledger.clock = live.actor, live.clock
    ledger.rankProvider, ledger.rosterProvider = live.rankProvider, live.rosterProvider
    ledger.practice, ledger.practiceAward, ledger.liveContext, ledger.groupTest = nil, nil, nil, nil
    if ledger.InvalidateExports then ledger:InvalidateExports() end
    ledger.contextRevision = (ledger.contextRevision or 0) + 1
end

-- True only while this ledger runs a group test: its popups, roll hints, capture and sync then really work,
-- on separate test channels. Every other practice scenario stays fully offline.
function Practice.Networked(ledger)
    return type(ledger) == "table" and ledger.practice == "group" and ledger.groupTest ~= nil
end

-- True for any practice that must stay offline.
function Practice.Offline(ledger)
    return type(ledger) == "table" and ledger.practice ~= nil and not Practice.Networked(ledger)
end

-- The scenario's extra step as a form name and prefilled fields, so it is rehearsed with buttons, not typed commands.
function Practice.Step(ledger)
    if not (ledger and ledger.practice) then return nil end
    if ledger.practice == "progression" then
        return {command = "progression", prefill = {"practice-plan", "0", "TEST fictional allocation",
            names.officer, names.alpha}}
    elseif ledger.practice == "refund" and ledger.practiceAward then
        return {command = "tradeaward", prefill = {tostring(ledger.practiceAward), "yes", names.bravo, "need", "yes", "no",
            names.officer, "TEST LM mistake", "TEST actual trade to intended winner"}}
    end
end

function Practice.Report(ledger)
    Check(ledger and ledger.practice, "Practice mode is not active")
    local scenario = ledger.practice
    if scenario == "group" then
        local info = ledger.groupTest or {}
        local lines = {
            "GROUP TEST - " .. (Practice.GROUP_MODES[info.mode] or "test") .. " | host " .. tostring(info.host),
            "Throwaway test DKP for the real group. Your saved ledger and sync are set aside; End test, Leave test",
            "or a reload discards every test change.",
            "Popups, roll reading, loot capture and ledger sync really run, but only on separate TEST channels.",
            "Fixed test item: Hearthstone (#" .. GROUP_ITEM .. "). Real boss loot is priced from its item type.",
            "Test checker: " .. GROUP_CHECKER .. " (fictional); its records save at once. Pick a joined player",
            "instead to try the real one-tap approval.",
            "Nothing here certifies Forever behaviour by itself: watch what actually reaches each player.",
            "",
            "Test DKP now:"
        }
        for _, row in ipairs(Practice.GroupBalances(ledger)) do
            lines[#lines + 1] = "  " .. row.name .. ": " .. row.balance
        end
        return table.concat(lines, "\n")
    end
    local lines = {
        "TEST MODE - " .. scenarios[scenario],
        "Made-up, temporary records. /reload or Exit test throws the practice away.",
        "The cap of 100 and the Full ranks are made up for practice. Real caps: Full 280, Trial 100.",
        ITEM_NAME .. " is a made-up item. Full members can go down to -100; a progression allocation down to -150.",
        "Sync and loot capture are off. Nobody really rolls and no item is handed over.",
        "The practice week isn't checked against the game's real weekly reset.",
        "Use Raid night, Loot & attendance and Settings as usual. Under Evidence, write practice notes, not real ones.",
        "Run: practice-run. You are: " .. names.leader,
        "Players: Alpha-Practice, Bravo-Practice, Charlie-Practice. AlphaAlt-Practice shares Alpha's DKP.",
        ""
    }
    if scenario == "need" or scenario == "debt" then
        lines[#lines + 1] = "Press Start call: Alpha wins without a roll. Then record the award to practise charging 50 DKP."
    elseif scenario == "tie" or scenario == "missed" then
        lines[#lines + 1] = "Press Start call: all three are called. Type their scores with Enter score; write TEST as evidence."
        lines[#lines + 1] = scenario == "tie"
            and "For a three-way tie enter 80 for all three, wait 30 s, then Close call. Only the tied players roll again."
            or "Enter only Alpha's score, wait 30 s, then Close call. Players who didn't roll get one more call; missing it again takes them out."
    elseif scenario == "greed" then
        lines[#lines + 1] = "Press Start call: only Alpha and Bravo roll, tied on the most DKP in the Greed fallback."
    elseif scenario == "progression" then
        lines[#lines + 1] = "Next: Support > Practice step opens the progression award form, already filled in."
        lines[#lines + 1] = "Expected: 25 DKP charged, DKP -25, weekly Need unchanged. Open this scenario again to retry."
    elseif scenario == "refund" then
        lines[#lines + 1] = "A made-up Need award is recorded and Alpha is back at the cap of 100."
        lines[#lines + 1] = "Next: Support > Practice step opens the trade form (Alpha -> Bravo), already filled in."
        lines[#lines + 1] = "Expected: Alpha's 50 DKP refund is lost at the cap of 100 and their Need is removed; Bravo pays 50 and gets the Need."
    end
    lines[#lines + 1] = "\nPick another scenario in the test chooser. /cdkp testreport copies these steps; Exit test brings back your real records."
    lines[#lines + 1] = addon.Policy.Report(ledger)
    lines[#lines + 1] = "Practice doesn't prove the addon works in the game: sync, saving, real rolls and trades aren't tested here."
    return table.concat(lines, "\n")
end

addon.Practice = Practice
