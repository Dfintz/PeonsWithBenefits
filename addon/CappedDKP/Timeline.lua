-- SPDX-License-Identifier: Apache-2.0
-- Read-only branch-and-merge style projection of raid weeks, runs, kills and wipes.
-- Journal rows are authoritative; wipes, Raid-Helper events and facts are labelled outside observations.
local _, addon = ...
local Timeline = {}

local MAX_LANES, MAX_ROWS, MAX_MEMBERS = 6, 400, 40
local WIPE_WINDOW, HINT_WINDOW, FACT_GRACE = 12 * 3600, 6 * 3600, 3600
Timeline.maxLanes, Timeline.maxRows = MAX_LANES, MAX_ROWS

-- Higher rank sorts lower in a newest-first list at equal times, so a branch row sits below its kills.
local rank = {MERGE = 1, KILL = 2, WIPE = 2, FACT = 2, SIGNUP = 2, RUN = 3, WEEK = 4}

local function text(value, limit)
    if type(value) == "number" then value = tostring(value) end
    if type(value) ~= "string" then return nil end
    value = value:gsub("[%c]", " "):gsub("|", "||")
    if limit and #value > limit then value = value:sub(1, limit) end
    return value
end

function Timeline.Format(time)
    if type(time) ~= "number" then return "unknown time" end
    local formatter = rawget(_G, "date") or (os and os.date)
    if formatter then
        local ok, value = pcall(formatter, "%Y-%m-%d %H:%M", time)
        if ok and type(value) == "string" then return value end
    end
    return "t=" .. tostring(time)
end

local function raidName(key)
    local names = addon.Rules.RaidNames()
    return names[addon.Rules.RaidKey(key)] or text(key, 40) or "Unknown raid"
end

local function killTime(event, data)
    local killed = data.killed
    if type(killed) == "number" and killed <= event.time and killed >= event.time - 7 * 86400 then
        return killed
    end
    return event.time
end

local function collect(ledger, wipes)
    local state = ledger.state
    local items, runs, order = {}, {}, {}
    local seq = 0
    local function add(item)
        seq = seq + 1
        item.seq = seq
        items[#items + 1] = item
        return item
    end
    for _, event in ipairs(ledger.database.events) do
        local data = type(event.data) == "table" and event.data or {}
        if event.kind == "week" and type(data.start) == "number" then
            add({time = data.start, tag = "WEEK", title = "Raid week starts",
                detail = "Reset window saved in the guild records.", source = "journal"})
        elseif event.kind == "run" and type(data.id) == "string" and state.runs[data.id] then
            local record = state.runs[data.id]
            local run = {id = data.id, raid = record.raid, start = event.time, last = event.time,
                kills = 0, wipes = 0, children = 0, group = text(record.group, 40)}
            runs[run.id] = run
            order[#order + 1] = run
            run.item = add({time = event.time, tag = "RUN", run = run.id, source = "journal",
                title = "Run started: " .. raidName(record.raid),
                detail = "Run " .. text(run.id, 40) .. (run.group and (" | group " .. run.group) or "")})
        elseif type(data.run) == "string" and runs[data.run] then
            local run = runs[data.run]
            if event.time > run.last then run.last = event.time end
            if event.kind == "boss" then
                local ordinal = type(data.boss) == "number" and data.boss or nil
                local boss = ordinal and addon.Rules.BossName(run.raid, ordinal) or nil
                local members = {}
                for _, name in ipairs(type(data.present) == "table" and data.present or {}) do
                    if type(name) == "string" and #members < MAX_MEMBERS then members[#members + 1] = text(name, 60) end
                end
                run.kills = run.kills + 1
                run.children = run.children + 1
                add({time = killTime(event, data), tag = "KILL", run = run.id, boss = boss or ("Boss " .. tostring(ordinal)),
                    ordinal = ordinal, members = members, memberTotal = type(data.present) == "table" and #data.present or 0,
                    source = "journal", title = (boss or ("Boss " .. tostring(ordinal))) .. " killed"})
            end
        end
    end
    local unattached = {}
    for _, wipe in ipairs(wipes or {}) do
        local owner
        for _, run in ipairs(order) do
            if addon.Rules.RaidKey(run.raid) == wipe.raid and run.start <= wipe.time
                and wipe.time - run.start <= WIPE_WINDOW then
                owner = run
            end
        end
        local item = add({time = wipe.time, tag = "WIPE", boss = wipe.name, ordinal = wipe.boss,
            run = owner and owner.id or nil, source = "observed",
            raid = wipe.raid, title = wipe.name .. " wipe"})
        if owner then
            owner.wipes = owner.wipes + 1
            owner.children = owner.children + 1
            if wipe.time > owner.last then owner.last = wipe.time end
        else
            unattached[#unattached + 1] = item
        end
    end
    return items, runs, order
end

local function attempts(items)
    table.sort(items, function(a, b)
        if a.time ~= b.time then return a.time < b.time end
        return a.seq < b.seq
    end)
    local counts = {}
    for _, item in ipairs(items) do
        if item.tag == "WIPE" or item.tag == "KILL" then
            local key = tostring(item.run or ("raid:" .. tostring(item.raid))) .. ":" .. tostring(item.boss)
            local before = counts[key] or 0
            if item.tag == "WIPE" then
                counts[key] = before + 1
                item.detail = "Attempt " .. (before + 1) .. " | observed by this client, not in the journal"
            else
                item.detail = (before > 0 and ("After " .. before .. " observed wipe" .. (before == 1 and "" or "s"))
                    or "First observed attempt") .. " | " .. item.memberTotal .. " recorded present"
                    .. (item.run and (" | run " .. text(item.run, 40)) or "")
            end
        end
    end
end

local function assignLanes(order)
    local ends = {}
    for _, run in ipairs(order) do
        local lane
        for candidate = 1, MAX_LANES do
            if not ends[candidate] or ends[candidate] < run.start then lane = candidate; break end
        end
        run.lane = lane or MAX_LANES
        ends[run.lane] = math.max(ends[run.lane] or 0, run.last)
    end
end

local function externalItems(items, runs, order, bundle)
    if not bundle then return end
    for _, event in ipairs(bundle.events or {}) do
        local hint, best
        for _, run in ipairs(order) do
            local gap = math.abs(run.start - event.start)
            if gap <= HINT_WINDOW and (not best or gap < best) then hint, best = run, gap end
        end
        local detail = "Raid-Helper event | " .. (event.signupTotal or #event.signups)
            .. " sign-ups are Discord intentions, not attendance"
        if hint then detail = detail .. " | possible run " .. text(hint.id, 40) .. " (time hint, not a link)" end
        items[#items + 1] = {time = event.start, tag = "SIGNUP", title = event.title, detail = detail,
            source = "Raid-Helper snapshot", seq = #items + 1,
            members = (function()
                local names = {}
                for _, signup in ipairs(event.signups) do
                    if #names < MAX_MEMBERS then names[#names + 1] = signup.name end
                end
                return names
            end)(), memberTotal = event.signupTotal or #event.signups, signedUp = true}
    end
    for _, fact in ipairs(bundle.facts or {}) do
        local owner
        for _, run in ipairs(order) do
            if fact.time >= run.start and fact.time <= run.last + FACT_GRACE then owner = run end
        end
        items[#items + 1] = {time = fact.time, tag = "FACT", run = owner and owner.id or nil,
            title = fact.text, boss = fact.encounter, source = fact.source .. " (unverified external)",
            detail = fact.source .. " fact from the snapshot; not checked against the guild records" .. (fact.encounter and (" | " .. fact.encounter) or ""),
            seq = #items + 1}
        if owner then owner.children = owner.children + 1 end
    end
end

local function haystack(item, runs)
    local parts = {item.tag, item.title, item.detail, item.boss, item.source, item.run}
    local run = item.run and runs[item.run]
    if run then parts[#parts + 1] = raidName(run.raid) end
    for _, name in ipairs(item.members or {}) do parts[#parts + 1] = name end
    return table.concat(parts, " "):lower()
end

function Timeline.Build(ledger, options)
    options = options or {}
    addon.Rules.RequireOverview(ledger.state, ledger.actor)
    local query = options.query or ""
    addon.Check(type(query) == "string" and #query <= 120, "Timeline search must be at most 120 characters")
    local runID, accountID = options.runID, options.accountID
    addon.Check(runID == nil or type(runID) == "string" and #runID <= 40, "Timeline run filter is invalid")
    addon.Check(accountID == nil or type(accountID) == "string" and #accountID <= 128,
        "Timeline account filter is invalid")
    query = query:lower()
    local practice = ledger.practice and true or false
    local wipes = (not practice) and options.wipes or nil
    local bundle = (not practice) and options.bundle or nil

    local items, runs, order = collect(ledger, wipes)
    assignLanes(order)
    externalItems(items, runs, order, bundle)
    attempts(items)
    local accountCharacters, accountRuns = {}, {}
    if accountID then
        for character, id in pairs(ledger.state.characters or {}) do
            if id == accountID then accountCharacters[#accountCharacters + 1] = character end
        end
        for _, item in ipairs(items) do
            if item.tag == "KILL" then
                for _, member in ipairs(item.members or {}) do
                    for _, character in ipairs(accountCharacters) do
                        if addon.Rules.SameCharacter(member, character) then
                            accountRuns[item.run] = true
                            break
                        end
                    end
                    if accountRuns[item.run] then break end
                end
            end
        end
    end

    for _, run in ipairs(order) do
        if run.children > 0 and run.last > run.start then
            items[#items + 1] = {time = run.last, tag = "MERGE", run = run.id, source = "journal", seq = #items + 1,
                title = "Run ended: " .. raidName(run.raid),
                detail = "Last activity | " .. run.kills .. " kill" .. (run.kills == 1 and "" or "s")
                    .. ", " .. run.wipes .. " observed wipe" .. (run.wipes == 1 and "" or "s")}
        end
    end
    table.sort(items, function(a, b)
        if a.time ~= b.time then return a.time > b.time end
        if rank[a.tag] ~= rank[b.tag] then return rank[a.tag] < rank[b.tag] end
        return a.seq > b.seq
    end)

    local rows, killsMatched = {}, 0
    local total = 0
    for _, item in ipairs(items) do
        local inContext = not runID and not accountID
            or (not runID or item.run == runID)
                and (not accountID or accountRuns[item.run]
                    or (function()
                        for _, member in ipairs(item.members or {}) do
                            for _, character in ipairs(accountCharacters) do
                                if addon.Rules.SameCharacter(member, character) then return true end
                            end
                        end
                        return false
                    end)())
        if inContext and (query == "" or haystack(item, runs):find(query, 1, true)) then
            total = total + 1
            if #rows < MAX_ROWS then
                item.lane = item.run and runs[item.run] and runs[item.run].lane or 0
                item.connect = (item.tag == "RUN" or item.tag == "MERGE") and item.lane > 0 or false
                item.when = Timeline.Format(item.time)
                rows[#rows + 1] = item
            end
            if item.tag == "KILL" then killsMatched = killsMatched + 1 end
        end
    end

    local first, last = {}, {}
    for index, row in ipairs(rows) do
        if row.run and runs[row.run] then
            first[row.run] = first[row.run] or index
            last[row.run] = index
        end
    end
    local maxLane = 0
    for index, row in ipairs(rows) do
        row.active = {[0] = true}
        for id, from in pairs(first) do
            if index >= from and index <= last[id] then
                row.active[runs[id].lane] = true
                if runs[id].lane > maxLane then maxLane = runs[id].lane end
            end
        end
    end
    return rows, {total = total, shown = #rows, truncated = total > #rows, lanes = maxLane,
        runs = #order, kills = killsMatched, practice = practice,
        external = bundle ~= nil, wipes = wipes ~= nil and #wipes or 0}
end

-- Plain ASCII graph for copying into chat, a document or an issue.
function Timeline.Text(rows, lanes)
    local lines = {}
    lanes = lanes or 0
    for _, row in ipairs(rows) do
        local cells = {}
        for lane = 0, lanes do
            if lane == row.lane then cells[#cells + 1] = "*"
            elseif row.active[lane] then cells[#cells + 1] = "|"
            else cells[#cells + 1] = " " end
        end
        local line = table.concat(cells, " ") .. "  " .. row.when .. "  [" .. row.tag .. "] " .. row.title
        if row.members and #row.members > 0 and not row.signedUp then
            line = line .. " (" .. table.concat(row.members, ", ") .. (row.memberTotal > #row.members and ", ..." or "") .. ")"
        end
        lines[#lines + 1] = line .. "  - " .. (row.source or "")
    end
    return table.concat(lines, "\n")
end

addon.Timeline = Timeline
