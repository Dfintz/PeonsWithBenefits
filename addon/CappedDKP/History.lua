-- SPDX-License-Identifier: Apache-2.0
-- Read-only projection of the append-only journal for searchable audit history.
local _, addon = ...
local History = {}

History.sortKeys = {id = true, time = true, kind = true, action = true, actor = true, summary = true}

local actionLabels = {
    setup="Guild setup recorded", roles="Roles changed", cap="DKP cap changed", policy="Rules adopted",
    rankmap="Ranks mapped", membership="Membership changed", guildrefresh="Roster refreshed",
    rolemap="Rank roles mapped", rotlist="ROT list changed", tier="Loot guide changed",
    classify="Item classified", lock="Loot guide locked", account="Player added", rosteradd="Roster players added",
    alt="Alt linked", battletag="BattleTag changed", discord="Discord ID changed",
    discordname="Discord name changed", spec="Class or spec changed", week="Raid week started",
    farm="Farm status changed", run="Raid run started", boss="Boss kill confirmed",
    drops="Loot drops recorded", drop="Loot drop recorded", dropvoid="Loot drop voided",
    open="Loot item opened", opendrop="Observed drop opened", claim="Loot choice recorded",
    offer="Loot offer recorded", pass="Pass recorded", roll="Roll recorded", award="DKP award recorded",
    enchanter="Enchanter recorded", disenchant="Item disenchanted", cancel="Loot call cancelled",
    plan="Progression award planned", lateplan="Late progression award planned",
    progression="Progression award recorded", improper="Improper award recorded",
    reverse="Award reversed", tradeaward="Trade award recorded", repair="DKP repaired",
    adjust="DKP adjusted", creditrepair="Credit repaired", depart="Player departed",
    returned="Player returned", appeal="Appeal recorded", adopt="Rules adopted",
    category="Member category set", team="Team created or edited", teamretire="Team retired",
    teammember="Team membership changed", lootrules="Loot rules changed", bidopen="Bidding opened",
    bids="Bids recorded", decay="Weekly decay recorded", ruleset="Ruleset selected",
    raidtier="Raid tier declared", flex="Flex designation reviewed", raidnight="Raid night planned",
    nightend="Raid night finished", raidpenalty="Raid incident reviewed",
    assignment="Special assignment announced", specialaward="Special assignment awarded",
    bidreceipt="Private bid receipt", confirmbids="Locked bids checked",
    lootmethod="Loot method changed", lootmode="Loot method defaults selected",lootsetting="Guild rule changed",
    councilanswer="Council answer recorded",
    councilaward="Council award recorded"
}

function History.ActionLabel(kind)
    return actionLabels[kind] or ("Recorded " .. tostring(kind or "event"))
end

local summaryFields = {
    "character", "account", "run", "raid", "boss", "drop", "item", "mode", "cost",
    "amount", "action", "status", "rank", "role", "spec", "main", "group", "category", "team", "name", "size",
    "present", "items", "source", "method", "proceeds", "effective", "start",
    "finish", "profile", "allowance", "night", "offence", "charged", "waived", "assignment",
    "checker", "approval", "evidence", "reason"
}

local function displayValue(value)
    if type(value) == "string" then
        return value:gsub("[%c]", " "):gsub("|", "||")
    end
    if type(value) == "number" or type(value) == "boolean" then return tostring(value) end
    if type(value) ~= "table" then return nil end
    local values = {}
    for index, item in ipairs(value) do
        if index > 8 then values[#values + 1] = "..."; break end
        if type(item) == "string" or type(item) == "number" then
            values[#values + 1] = displayValue(item)
        end
    end
    return #values > 0 and table.concat(values, ", ") or nil
end

local function bossCredit(event, credit)
    return "Boss " .. event.data.boss .. ": +" .. credit.credited .. " DKP"
        .. ((credit.allowance or 0)>0 and (" ("..credit.allowance.." first-raid allowance included in earnings)") or "")
        .. ((credit.pending or 0)>0 and (" | "..credit.pending.." DKP awaiting rank verification") or "")
        .. ((credit.decayed or 0)>0 and (" | "..credit.decayed.." DKP lost to earlier weekly decay") or "")
        .. ((credit.forfeited or 0)>0 and (" | "..credit.forfeited.." DKP over cap") or "")
end

-- Personal home view: use amounts actually recorded for this account, never private notes or bids.
function History.RecentDKP(ledger, accountID)
    local events = ledger.database.events
    for i = #events, 1, -1 do
        local event = events[i]
        local result = event.result
        if result then
            if event.kind == "boss" and result[accountID] then
                return bossCredit(event, result[accountID])
            elseif event.refund and event.refund.account == accountID then
                local refund = event.refund
                local reversed = result.reversed or event.kind == "tradeaward"
                return "Item #" .. result.item .. ": " .. (reversed and "award reversed" or "charge corrected")
                    .. "; " .. refund.credited .. " DKP returned"
                    .. (refund.forfeited > 0 and ("; " .. refund.forfeited .. " DKP over cap") or "")
            elseif event.data.award and not ledger.state.awards[event.id]
                and result.account == accountID and result.cost then
                return "Item #" .. result.item .. ": " .. (result.reversed and "award reversed"
                    or ("charge corrected to " .. result.cost .. " DKP"))
            elseif ledger.state.awards[event.id] and result.account == accountID then
                return "Item #" .. result.item .. ": " .. result.cost .. " DKP paid"
            elseif event.kind == "decay" and result.decay and result.decay[accountID] then
                return "Weekly decay: -" .. result.decay[accountID].decayed .. " DKP"
            elseif event.kind == "settlecredit" and result.account == accountID then
                return "Pending earnings released: +" .. result.credited .. " DKP"
            end
        end
    end
end

local function summarize(event, nameOf, character)
    local data = event.data or {}
    if event.kind == "lootrules" then
        local c = addon.Auction.Config({config = {lootRules = data}})
        return "method: " .. displayValue(tostring(c.method)) .. " | pays: " .. displayValue(tostring(c.price))
            .. " | minimum: " .. displayValue(tostring(c.minimum)) .. " | seconds: " .. displayValue(tostring(c.window))
            .. " | decay: " .. displayValue(tostring(c.decay)) .. "%"
            .. (type(data.reason) == "string" and (" | reason: " .. displayValue(data.reason)) or "")
    elseif event.kind == "bids" then
        return "bids: " .. (type(data.bids) == "table" and #data.bids or 0)
    elseif event.kind == "decay" then
        return tostring(event.result.decayPercent) .. "% per server reset | resets: " .. tostring(data.resets)
            .. " | first: " .. addon.FormatTime(data.firstReset) .. " | last: " .. addon.FormatTime(data.lastReset)
    end
    local parts = {}
    for _, key in ipairs(summaryFields) do
        local raw = event.data and event.data[key] or event.result and event.result[key]
        if key == "character" and raw == nil then raw = character end
        local value = displayValue(raw)
        if key == "item" and nameOf and type(raw) == "number" then value = displayValue(nameOf(raw)) .. " #" .. raw end
        if value and value ~= "" then parts[#parts + 1] = key .. ": " .. value end
    end
    return #parts > 0 and table.concat(parts, " | ") or "No summary fields"
end

local modeLabels = {need = "Need", greed = "Greed", disenchant = "Disenchanted", ["progression-need"] = "Progression",
    allocation = "Allocation", auction = "Auction", progression = "Progression",
    resistance = "Required resistance", legendary = "Legendary council"}
function History.ModeLabel(mode)
    return modeLabels[mode] or tostring(mode or "-")
end

local function ordered(rows, sort, descending)
    table.sort(rows, function(a, b)
        local left, right = a[sort], b[sort]
        if type(left) == "string" then left, right = left:lower(), right:lower() end
        if left == right then
            if descending then return a.id > b.id end
            return a.id < b.id
        end
        if descending then return left > right end
        return left < right
    end)
    return rows
end

-- Special and progression awards name their character on the assignment or plan they carry out, not on the event.
local function plannedCharacter(ledger, event)
    local data, s, name = event.data or {}, ledger.state, nil
    if event.kind == "specialaward" then
        local plan = s.assignments and s.assignments[data.assignment]
        name = plan and plan.character
    elseif event.kind == "progression" then
        local plan = s.plans and s.plans[data.plan]
        local source = plan and ledger.database.events[plan.entry]
        name = source and source.data and source.data.character
    end
    return type(name) == "string" and name or nil
end

-- The character who received an award; the shared account only when no character was recorded.
function History.Recipient(ledger, id, award)
    local event = ledger.database.events[id]
    local data = event and event.data or {}
    if type(data.character) == "string" then return data.character end
    local planned = event and plannedCharacter(ledger, event)
    if planned then return planned end
    local result = event and event.result
    if type(result) == "table" and type(result.character) == "string" then return result.character end
    return tostring(award.account)
end

-- Handed-out items as a list, newest first: the rows share Build's fields, so the same table and sorting apply
-- (action = item, actor = winner, summary = result).
function History.Loot(ledger, options)
    options = options or {}
    addon.Rules.RequireOverview(ledger.state, ledger.actor)
    local sort = options.sort or "id"
    local descending = options.descending
    if descending == nil then descending = true end
    addon.Check(History.sortKeys[sort], "Unknown history sort")
    local query = options.query or ""
    addon.Check(type(query) == "string" and #query <= 120, "History search must be at most 120 characters")
    query = query:lower()
    local nameOf = options.nameOf or function(id) return "Item #" .. tostring(id) end
    local rows = {}
    for id, award in pairs(ledger.state.awards) do
        local event = ledger.database.events[id]
        local winner = History.Recipient(ledger, id, award)
        if (not options.runID or award.run == options.runID) and (not options.accountID or award.account == options.accountID) then
            local row = {
                id = id, time = award.time or event and event.time or 0, kind = event and event.kind or "award",
                action = displayValue(nameOf(award.item)) or ("Item #" .. tostring(award.item)),
                actor = displayValue(winner), character = displayValue(winner), account = award.account,
                run = award.run or "-", item = award.item, award = id, reversed = award.reversed == true,
                summary = History.ModeLabel(award.mode) .. ", " .. tostring(award.cost) .. " DKP"
                    .. (award.reversed and " | REVERSED" or "") .. (award.run and (" | run " .. award.run) or "")
            }
            local haystack = table.concat({row.action, row.actor, row.summary, tostring(award.item)}, " "):lower()
            if query == "" or haystack:find(query, 1, true) then rows[#rows + 1] = row end
        end
    end
    return ordered(rows, sort, descending)
end

function History.Build(ledger, options)
    options = options or {}
    addon.Rules.RequireOverview(ledger.state, ledger.actor)
    local sort = options.sort or "id"
    local descending = options.descending
    if descending == nil then descending = true end
    local query = options.query or ""
    local kind = options.kind or ""
    local runID, accountID = options.runID, options.accountID
    addon.Check(History.sortKeys[sort], "Unknown history sort")
    addon.Check(type(query) == "string" and #query <= 120, "History search must be at most 120 characters")
    addon.Check(type(kind) == "string" and #kind <= 40, "History event filter must be at most 40 characters")
    query, kind = query:lower(), kind:lower()

    if runID ~= nil then addon.Check(type(runID)=="string" and ledger.state.runs[runID],
        "Unknown recorded run; no timeline inferred") end
    if accountID ~= nil then addon.Check(type(accountID)=="string" and ledger.state.accounts[accountID],
        "Unknown recorded account; no timeline inferred") end
    local rows = {}
    for _, event in ipairs(ledger.database.events) do
        local data=event.data or {}
        local character=type(data.character)=="string" and data.character or plannedCharacter(ledger, event)
        local account=data.account
        if not account and event.kind=="account" then account=data.id end
        if not account and character then account=ledger.state.characters[character] end
        local result = event.kind == "decay" and event.result or nil
        local decay = accountID and result and result.decay and result.decay[accountID]
        local held = accountID and result and result.held and result.held[accountID]
        local credit = accountID and event.kind == "boss" and event.result and event.result[accountID]
        if decay or held or credit then account = accountID end
        if type(account)~="string" or not ledger.state.accounts[account] then account=nil end
        local recordedRun=data.run
        if not recordedRun and event.kind=="run" then recordedRun=data.id end
        if type(recordedRun)~="string" or not ledger.state.runs[recordedRun] then recordedRun=nil end
        local scopedRun=not runID or recordedRun==runID
        local scopedAccount=not accountID or account==accountID
        local row = {
            id = event.id,
            time = event.time,
            kind = tostring(event.kind or "unknown"),
            action = History.ActionLabel(event.kind),
            actor = displayValue(event.actor) or "-",
            character=displayValue(character) or "-",
            account=displayValue(account) or "-",
            run=displayValue(recordedRun) or "-",
            summary = summarize(event, options.nameOf, character)
        }
        if decay then
            row.summary = row.summary .. " | DKP: " .. decay.previousBalance .. " -> " .. decay.balance
                .. " (-" .. decay.decayed .. ")"
        end
        if held then
            local capped = held.capped or 0
            row.summary = row.summary .. " | held: " .. held.previousHeld .. " -> " .. held.held
                .. (capped > 0 and (" (" .. (held.decayed > 0 and ("-" .. held.decayed .. " decay, ") or "")
                    .. "-" .. capped .. " over the cap)") or (" (-" .. held.decayed .. ")"))
        end
        if credit then
            row.summary = bossCredit(event,credit)
                .. (credit.reason and (" | "..displayValue(credit.reason)) or "")
        end
        local haystack = table.concat({row.id, row.time, row.kind, row.action,row.actor,row.character,
            row.account,row.run,row.summary}, " "):lower()
        if scopedRun and scopedAccount and (kind == "" or row.kind:lower() == kind)
            and (query == "" or haystack:find(query, 1, true)
            or ledger:EventJSON(event.id):lower():find(query,1,true)) then
            rows[#rows + 1] = row
        end
    end

    return ordered(rows, sort, descending)
end

addon.History = History
