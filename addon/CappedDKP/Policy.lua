-- SPDX-License-Identifier: Apache-2.0
-- Original prospective policy. Legacy events continue through the original reducer.
local _, addon = ...
local P = {version = "confirmed-v2", handlers = {}}
local R, Check, Text, Integer = addon.Rules, addon.Check, addon.Text, addon.Integer
local DAY = 86400

function P.Active(s) return s.config and s.config.ruleset == P.version end
local function points(a) return addon.Models.PointInfo.Attach(a.points) end
local function idle(s) Check(not s.loot, "Finish or cancel the current item first") end
local function officer(s, actor) R.RequireRole(s, actor, "officers") end
local function person(s, character) local _, id = R.Account(s, character); return id end
local function independent(s, checker, ...)
    officer(s, checker)
    local id = person(s, checker)
    for i = 1, select("#", ...) do
        Check(id ~= select(i, ...), "Approver must be an uninvolved, different account")
    end
    return id
end

function P.Known(a)
    local verified = a.verifiedMembership
    if verified and verified.character == a.membershipCharacter then return verified end
end

function P.Pending(s, id)
    for _, record in pairs(s.pendingCredits or {}) do
        if record.account == id and not record.settled then return true end
    end
    return false
end

local function settled(s, id)
    Check(not (id and P.Pending(s, id)),
        "Pending earnings must settle first: cancel any item involving this account, then officer settlecredit before paid loot or balance changes")
end
P.Settled = settled

function P.Before(s, e)
    local kind, d = e.kind, e.data
    if kind == "cap" or kind == "rankmap" then
        for id, a in pairs(s.accounts) do
            if P.Known(a) then settled(s, id) end
        end
    elseif kind == "adjust" or kind == "creditrepair" or kind == "depart" then
        local id = s.characters[d.character]
        if id and (d.pendingOrder == "hold-v2" or P.Known(s.accounts[id])) then settled(s, id) end
    elseif kind == "membership" then
        local id = s.characters[d.character]
        if id and P.Known(s.accounts[id]) then settled(s, id) end
    elseif kind == "verifyrank" then
        local id = s.characters[d.character]
        if id and P.Known(s.accounts[id]) then settled(s, id) end
    elseif kind == "repair" or kind == "improper" or kind == "reverse" or kind == "tradeaward" then
        local award = s.awards[d.award]
        if award then settled(s, award.account) end
        if kind == "tradeaward" then settled(s, s.characters[d.character]) end
    end
    local loot = s.loot
    if loot and (loot.need > 0 or loot.greed > 0)
        and (kind == "start" or kind == "close" or kind == "award" or kind == "progression") then
        for id, claim in pairs(loot.claims) do if claim.active then settled(s, id) end end
    end
end

function P.Snapshot(s, e)
    local snapshot = e.data.membershipSnapshot
    Check(type(snapshot) == "table" and type(snapshot.ranks) == "table", "Recorded rank snapshot required")
    e.membership = {}
    for id, a in pairs(s.accounts) do
        local before = R.Balance(a)
        local rank = a.membershipCharacter and snapshot.ranks[a.membershipCharacter]
        Check(rank == nil or type(rank) == "string", "Invalid guild rank")
        local status = rank and s.config.rankMappings[rank]
        local known = P.Known(a)
        local held = s.pendingOrder and P.Pending(s, id) and (known or s.loot)
        if held then
            status = nil
        end
        local limit = addon.Rulesets and addon.Rulesets.CapForStatus(s,status)
            or math.min(s.config.cap,status == "full" and 280 or 100)
        local unlimited = limit == math.huge
        local cap = status and (unlimited and 0 or limit)
        Check(not s.loot or not status or (R.Status(s, a) == status and (unlimited or R.Cap(s, a) == cap)),
            "Verified membership changed during this item; cancel and reopen")
        if status then
            a.verifiedMembership = {character = a.membershipCharacter, rank = rank,
                status = status, cap = cap, time = e.time, entry = e.id}
            a.membershipStatus, a.membershipRank, a.activeCap = status, rank, cap
            a.membershipIssue = nil
        else
            a.membershipIssue = held and "Pending earnings: verification/rank changes deferred during loot or until settlement; last verified rank/cap retained"
                or snapshot.issue or "Rank unavailable/unconfirmed; last verified rank AND cap retained"
            if known then
                a.membershipStatus, a.membershipRank, a.activeCap = known.status, known.rank, known.cap
            else
                a.membershipStatus, a.membershipRank, a.activeCap = "unverified", nil, nil
            end
        end
        local forfeited = status and not unlimited and math.max(0, before - cap) or 0
        if forfeited > 0 then
            points(a):AddSpent(forfeited)
            a.points.capForfeited = (a.points.capForfeited or 0) + forfeited
        end
        e.membership[id] = {character = a.membershipCharacter or "", rank = a.membershipRank or "",
            status = a.membershipStatus, cap = a.activeCap or "", previousBalance = before,
            balance = R.Balance(a), capForfeited = forfeited, issue = a.membershipIssue or ""}
    end
end

function P.handlers.adopt(s, e, d)
    idle(s)
    R.RequireRole(s, e.actor, "leader")
    Check(not P.Active(s), "Confirmed policy already adopted; migration cannot repeat")
    Text(d.reason, "Published adoption and permanent legacy-reserve forfeiture decision")
    Text(d.region, "Official game weekly reset region; verify recorded boundaries against the game")
    s.config.ruleset, s.config.membershipPolicy, s.config.cap = P.version, "membership-v1", 280
    s.config.rankMappings = s.config.rankMappings or {Trial = "trial", Newcomer = "trial"}
    s.config.sourceOfTruth = "approved-github-ledger"
    s.migration, s.penalties, s.pendingCredits = {}, {}, {}
    s.weeks = s.weeks or {}
    if s.week then
        s.week.region = d.region
        s.weeks[s.week.start] = addon.Copy(s.week)
    end
    for id, a in pairs(s.accounts) do
        local reserve, before = a.points.reserve or 0, R.Balance(a)
        -- Clearing the old reserve offset requires the same debit, not an active-DKP loss.
        points(a):AddSpent(reserve)
        a.points.reserve = 0
        a.points.capForfeited = (a.points.capForfeited or 0) + reserve
        s.migration[id] = {archiveForfeited = reserve, previousBalance = before, balance = R.Balance(a)}
        local status = a.membershipRank and s.config.rankMappings[a.membershipRank]
        if status and a.membershipCharacter then
            a.verifiedMembership = {character = a.membershipCharacter, rank = a.membershipRank,
                status = status, cap = a.activeCap or math.min(280, status == "full" and 280 or 100),
                time = e.time, entry = e.id, source = "preserved readable legacy rank"}
        end
        a.creditWeeks = {}
        for _, c in pairs(a.credits) do
            c.groupBosses = c.groupBosses or {[c.group] = addon.Copy(c.bosses)}
        end
        if s.week then a.creditWeeks[s.week.start] = a.credits end
    end
    e.result = {migration = addon.Copy(s.migration), sourceOfTruth = "approved-github-ledger"}
end

function P.handlers.verifyrank(s, e, d)
    idle(s); officer(s, e.actor)
    local a = R.Account(s, d.character)
    Text(d.rank, "Actual designated membership character's guild rank")
    Text(d.evidence, "Officer's readable in-game guild-rank verification; not a promotion override")
    Check(a.membershipCharacter, "Designate a registered membership character first")
    Check(s.config.rankMappings[d.rank], "Configure this exact guild rank first")
    local snapshot = addon.Copy(d.membershipSnapshot)
    snapshot.ranks[a.membershipCharacter] = d.rank
    local copy = {id = e.id, time = e.time, data = {membershipSnapshot = snapshot}}
    P.Snapshot(s, copy)
    e.membership = copy.membership
end

function P.NeedEligible(s, loot, id)
    local a, claim = s.accounts[id], loot.claims[id]
    if not P.Known(a) or not R.CanNeed(s, a) then return false end
    local post = R.Balance(a) - loot.need
    return post >= -100 or post >= -200 and claim and claim.floorException == true
end

function P.Suspended(s, id, run)
    for _, penalty in pairs(s.penalties or {}) do
        if penalty.account == id and not penalty.overturned and penalty.run == run then return true end
    end
    return false
end

function P.RequirePaid(s, id, run)
    Check(P.Known(s.accounts[id]), "Membership unverified: preserve balance, hold earnings pending and pause DKP-paid awards")
    if s.pendingOrder then settled(s, id) end
    Check(not P.Suspended(s, id, run), "Account is suspended from loot for this recorded raid")
end

function P.Matrix(s, itemID, spec, observed)
    local info = s.tier and s.tier.items[itemID]
    local rows = info and info.matrix
    for i = #(s.tier and s.tier.amendments or {}), 1, -1 do
        local amendment = s.tier.amendments[i]
        if amendment.item == itemID and observed and amendment.entry > observed then rows = amendment.previous end
    end
    return rows and rows[spec]
end

function P.handlers.matrix(s, e, d)
    idle(s); officer(s, e.actor)
    Check(s.tier and not s.tier.locked, "Matrix frozen; use a public prospective amendment")
    local info = s.tier.items[d.item]
    Check(info, "Classify the item first")
    Text(d.spec, "Exact linked character class/spec")
    Text(d.evidence, "Published class/spec matrix row; Wowhead WoW: Forever baseline")
    Check(d.kind == "major" or d.kind == "catchup" or d.kind == "minor" or d.kind == "ineligible",
        "Matrix kind: major, catchup, minor or ineligible")
    info.matrix = info.matrix or {}
    info.matrix[d.spec] = {kind = d.kind, evidence = d.evidence, entry = e.id}
end

function P.handlers.amend(s, e, d)
    idle(s); R.RequireRole(s, e.actor, "leader")
    Check(s.tier and s.tier.locked, "Lock the original matrix first")
    Text(d.reason, "Public prospective amendment reference and effective announcement")
    if d.approval then independent(s, d.approval, person(s, e.actor)) end
    local info = s.tier.items[d.item]
    Check(info, "Amend a classified item; no inferred item data")
    s.tier.amendments = s.tier.amendments or {}
    s.tier.amendments[#s.tier.amendments + 1] = {
        entry = e.id, item = d.item, previous = addon.Copy(info.matrix or {}), reason = d.reason}
    s.tier.locked = false
    P.handlers.matrix(s, e, d)
    s.tier.locked = true
end

local function credit(s, e, a, id, amount, run, boss)
    local retained, decayed, capped, steps = amount, 0, 0, nil
    local capAware = e.data.lateCreditDecay == addon.Auction.GUILD_LATE_DECAY
    if e.data.lateCreditDecay then
        retained,decayed,capped,steps = addon.Auction.LateCredit(s,id,amount,e.data.killed,capAware)
    end
    if P.Known(a) and not (s.pendingOrder and P.Pending(s, id)) then
        local credited = points(a):Credit(capAware and retained or amount, R.Cap(s, a))
        if capped > 0 then points(a):AddBlocked(capped) end
        if decayed > 0 then
            if capAware then points(a):AddReceived(decayed) end
            points(a):AddSpent(decayed)
            a.points.decayed = (a.points.decayed or 0) + decayed
        end
        if capAware then
            return {credited=credited,forfeited=capped+retained-credited,pending=0,
                earned=(decayed+capped)>0 and amount or nil,decayed=decayed>0 and decayed or nil}
        end
        return {credited = credited - decayed, forfeited = amount - credited, pending = 0,
            earned = decayed > 0 and amount or nil, decayed = decayed > 0 and decayed or nil}
    end
    local token = e.id .. ":" .. id
    local record = s.pendingCredits[token]
    local previous = record and record.amount or 0
    if record then record.amount = record.amount + retained
    else
        record = {account = id, amount = retained, run = run, boss = boss, killed = e.data.killed,
            entry = e.id, settled = false}
        if steps and #steps > 0 then record.held2 = {base=amount, steps=steps} end
        s.pendingCredits[token] = record
    end
    if decayed > 0 or capped > 0 or record.earned then
        record.earned = (record.earned or previous) + amount
        record.decayed = (record.decayed or 0) + decayed
        if capped > 0 then record.capped = (record.capped or 0) + capped end
    end
    return {credited = 0, forfeited = capped, pending = retained, token = token,
        earned = decayed+capped > 0 and amount or nil, decayed = decayed > 0 and decayed or nil}
end

function P.handlers.boss(s, e, d)
    idle(s)
    if d.encounterName then officer(s, e.actor)
    else R.RequireRole(s, e.actor, "lootmasters") end
    independent(s, d.checker, person(s, e.actor))
    Integer(d.killed, "Actual boss-death server timestamp", 0)
    Check(d.killed <= e.time, "Boss-death time cannot be in the future")
    local run = s.runs[d.run]
    Check(d.lateCreditDecay == nil or d.lateCreditDecay == addon.Auction.LATE_CREDIT_DECAY
        and run and run.profile == "pwb" or d.lateCreditDecay == addon.Auction.GUILD_LATE_DECAY
        and run and run.guildOptions, "Unsupported late-credit decay policy")
    local week = run and s.weeks[run.week]
    Check(week and d.killed >= week.start and d.killed < week.finish,
        "Boss-death time must belong to this run's official regional reset week")
    local raid = s.raids[run.raid]
    Integer(d.boss, "Boss number", 1)
    Check(d.boss <= raid.count and not run.bosses[d.boss], "Boss number invalid or already credited")
    if d.encounterName then
        Text(d.encounterName, "Officer-confirmed Forever encounter name")
        Check(d.encounterName == R.BossName(run.raid, d.boss), "Confirmed encounter does not match run and boss number")
        Integer(d.encounterID, "Forever encounter ID", 1)
        Check(d.killed == e.data.encounterKilled, "Confirmation must preserve detected encounter time")
    end
    Check(type(d.present) == "table" and #d.present > 0, "Verified active group presence list required")
    Text(d.evidence, "At death: active group roster IN INSTANCE, disconnect exceptions, no bench; late arrivals next kill")
    e.result = {}
    local seen = {}
    for _, character in ipairs(d.present) do
        local a, id = R.Member(s, character)
        Check(not seen[id], "One credit per account per kill")
        seen[id] = true
        a.creditWeeks = a.creditWeeks or {}
        a.creditWeeks[run.week] = a.creditWeeks[run.week] or {}
        local credits = a.creditWeeks[run.week]
        if s.week and run.week == s.week.start then a.credits = credits end
        local c = credits[run.raid]
        if not c then c = {group = run.group, bosses = {}, raw = 0}; credits[run.raid] = c end
        local pwb = run.profile == "pwb"
        if c.group == run.group or pwb then
            local options = run.guildOptions
            local earning = options and (d.boss == raid.count and options.finalBoss or options.boss)
                or (pwb and 2 or d.boss == raid.count and 10 or 5)
            local raw = not c.bosses[d.boss] and earning or 0
            local amount = not pwb and run.farm and math.ceil((c.raw + raw) / 2) - math.ceil(c.raw / 2) or raw
            c.raw, c.bosses[d.boss] = c.raw + raw, true
            c.groupBosses = c.groupBosses or {}
            c.groupBosses[run.group] = c.groupBosses[run.group] or {}
            c.groupBosses[run.group][d.boss] = true
            local complete = true
            for boss = 1, raid.count do
                if not (pwb and c.bosses[boss] or not pwb and c.groupBosses[run.group][boss]) then complete = false end
            end
            if complete and not c.bonus and (pwb or not run.farm) then
                amount,c.bonus = amount + (options and options.fullClear or pwb and 2 or 5),true
            end
            local allowance = not a.firstRaidEntry and (run.allowance or 0) or 0
            amount = amount + allowance
            local result = amount > 0 and credit(s, e, a, id, amount, d.run, d.boss)
                or {credited = 0, forfeited = 0, pending = 0}
            if allowance > 0 then result.allowance = allowance; a.firstRaidAllowance = allowance end
            result.raw, result.group, result.fullClearBonus = c.raw, c.group, c.bonus == true
            e.result[id] = result
        else
            e.result[id] = {credited = 0, forfeited = 0, pending = 0, group = c.group,
                reason = "Locked to first earning group"}
        end
    end
    run.bosses[d.boss] = e.id
end

function P.handlers.settlecredit(s, e, d)
    idle(s); officer(s, e.actor)
    local a, id = R.Member(s, d.character)
    local verified = P.Known(a)
    Check(verified, "Membership unverified: verify the designated main's rank before releasing earnings")
    Text(d.reason, "Approved GitHub-ledger reconciliation and subsequently verified status assumption for the whole pending period")
    local pending = {}
    for token, record in pairs(s.pendingCredits) do
        if record.account == id and not record.settled then
            Check(d.pendingOrder ~= "hold-v2" or not a.lastDeparture or record.entry > a.lastDeparture,
                "Historical pre-departure pending earnings: approved GitHub-ledger reconciliation required; do not restore these credits after return")
            pending[#pending + 1] = {token = token, record = record}
        end
    end
    Check(#pending > 0, "No unsettled pending earnings for this account")
    table.sort(pending, function(left, right)
        local a, b = left.record, right.record
        if a.killed ~= b.killed then return a.killed < b.killed end
        if a.entry ~= b.entry then return a.entry < b.entry end
        return left.token < right.token
    end)
    local result = {account = id, membershipCharacter = verified.character, rank = verified.rank,
        status = verified.status, cap = verified.cap, verifiedEntry = verified.entry,
        verifiedTime = verified.time, historicalRankAssumed = true,
        previousBalance = R.Balance(a), credited = 0, forfeited = 0, credits = {}}
    local cap = R.Cap(s, a)
    -- Weekly decay charges recorded on held earnings are applied under the verified cap before release.
    if addon.Auction then addon.Auction.ReplayHeld(pending, cap, verified.status) end
    for _, item in ipairs(pending) do
        local record = item.record
        local before = R.Balance(a)
        local credited = points(a):Credit(record.amount, cap)
        local capped = record.capped or 0
        if capped > 0 then points(a):AddBlocked(capped) end
        record.settled, record.settlement = true, e.id
        local row = {token = item.token, entry = record.entry, run = record.run, boss = record.boss,
            killed = record.killed, amount = record.amount, previousBalance = before,
            credited = credited, forfeited = record.amount - credited, balance = R.Balance(a)}
        -- Only earnings a reset charge reduced carry these, so other release records keep their shape.
        if record.earned ~= nil then row.earned, row.decayed = record.earned, record.decayed or 0 end
        if capped > 0 then row.capped, result.capped = capped, (result.capped or 0) + capped end
        result.credits[#result.credits + 1] = row
        result.credited, result.forfeited = result.credited + credited, result.forfeited + row.forfeited
    end
    result.balance = R.Balance(a)
    e.result = result
end

function P.handlers.reassign(s, e, d)
    idle(s); officer(s, e.actor)
    officer(s, d.approval); person(s, d.approval)
    local a = R.Account(s, d.character)
    local current = s.week and a.creditWeeks and a.creditWeeks[s.week.start]
    local c = current and current[d.raid]
    Check(c and c.group ~= d.group, "Current-week earning group must actually change")
    Text(d.group, "Approved replacement group")
    Text(d.reason, "Public approved-GitHub-ledger reassignment; earned account DKP transfers unchanged, no combined clear")
    Check(c.raw == 0 or c.groupBosses, "Legacy group kills need approved GitHub-ledger reconciliation before reassignment")
    c.group = d.group
    a.credits = current
    e.result = {account = person(s, d.character), group = d.group, balance = R.Balance(a),
        previousKillsRetained = addon.Copy(c.bosses), fullClearNeverCombinesGroups = true}
end

function P.handlers.shadow(s, e, d)
    idle(s); R.RequireRole(s, e.actor, "leader")
    Check(not s.config.shadowStart, "Shadow pilot already started")
    Check(s.week and d.start == s.week.start, "Attest the shadow pilot started at this official regional reset, not mid-week")
    Text(d.evidence, "Approved GitHub-ledger source-of-truth, replay reconciliation and shadow start")
    s.config.shadowStart = s.week.start
end

function P.handlers.cutover(s, e, d)
    idle(s); R.RequireRole(s, e.actor, "leader")
    Check(not s.config.cutover, "Cutover already declared")
    Check(s.config.shadowStart and e.time >= s.config.shadowStart + 7 * DAY,
        "Complete a full reset-to-reset shadow week first")
    Check(d.discrepancies == 0, "Resolve all unexplained discrepancies before cutover")
    Text(d.snapshot, "Previously exported snapshot reference/hash")
    Text(d.evidence, "Public declared cutover date and discrepancy-free spreadsheet reconciliation")
    Text(d.readonly, "Attest the old public spreadsheet has been made read-only; addon cannot verify it")
    if d.approval then independent(s, d.approval, person(s, e.actor)) end
    s.config.cutover = {time = e.time, snapshot = d.snapshot, evidence = d.evidence,
        approval = d.approval, readonly = d.readonly}
    s.config.sourceOfTruth = "declared-cutover"
end

-- A membership-v1 journal keeps its history, but new DKP and loot wait until the guild leader adopts the guild rules.
function P.Paused(s)
    return s ~= nil and s.config ~= nil and s.config.membershipPolicy ~= nil and not P.Active(s)
end

P.ADOPT_STEP = "cancel any open item, export a backup, then use Settings > Guild rules > Switch to new rules"
P.PAUSED_MESSAGE = "New DKP and loot are paused: this journal uses Old rules. The guild leader must "
    .. P.ADOPT_STEP .. "."

-- What a paused journal still records: the adoption itself, clearing an open item, the recorder handover, the due
-- reset decay that adoption waits for, and roster, role and team upkeep that never changes DKP. Everything else,
-- including kinds added later, waits for the adoption.
P.PAUSED_KINDS = {
    setup = true, policy = true, adopt = true, cancel = true, handover = true, decay = true,
    roles = true, rolemap = true, rankmap = true, membership = true, guildrefresh = true,
    account = true, rosteradd = true, alt = true, battletag = true, discord = true, discordname = true,
    spec = true, returned = true, category = true, team = true, teamretire = true, teammember = true
}

-- Names the rules in force. The ledger summary and Settings share it so they can't disagree.
function P.RulesLine(s)
    if P.Active(s) then return "Rules: New rules." end
    if not s.config then return "Rules: no guild setup recorded on this PC." end
    if s.config.membershipPolicy then
        return "Rules: Old rules. New DKP and loot are paused"
            .. " until the guild leader switches to the new rules: " .. P.ADOPT_STEP .. "."
    end
    return "Old rules: kept only to read old records. Cancel any open item, export a backup, then switch to the new rules."
end

function P.Report(ledger)
    local s, lines = ledger.state, {}
    if addon.Rulesets and addon.Rulesets.PWB(s) then
        lines[#lines+1]=addon.Rulesets.Describe(s)
        lines[#lines+1]="Verified guild membership and a declared raiding spec are required. Full and Trial can participate when eligible."
        lines[#lines+1]="Unverified rank: earnings wait until independently verified and released. No automatic penalty for unreadable data."
        lines[#lines+1]="The first-raid allowance is a guild amendment, not an attendance bonus. Only confirmed boss participation qualifies."
        lines[#lines+1]="Special assignments require preannounced recipients/costs and independent, recused officers. Routine loot never changes method after bidding."
        return table.concat(lines,"\n")
    end
    lines[#lines + 1] = P.RulesLine(s)
    if s.config and addon.Auction then lines[#lines + 1] = addon.Auction.Describe(s) end
    if not P.Active(s) then return table.concat(lines, "\n") end
    if addon.Rulesets and addon.Rulesets.Options(s) then
        lines[#lines+1] = "Enabling or lowering a cap is refused while balances exceed it; reconcile them explicitly first."
    else
        lines[#lines + 1] = "Caps: Full 280, Trial 100. When a cap goes down, DKP above it is lost for good. Nothing new is archived or restored."
    end
    lines[#lines + 1] = "Rank can't be read: the last verified rank and cap stay, with a warning. Rank never verified: the balance stays, new earnings wait as pending and paid loot is paused."
    lines[#lines + 1] = "Once the rank is verified, Settle pending DKP (People > select the player > Actions) pays them in kill order, using the verified status and cap for the whole period. The earlier rank is assumed, not checked. DKP lost to the cap stays lost."
    lines[#lines + 1] = "While a player has pending earnings, release them before their paid claims, awards or balance changes. Earnings from later bosses wait behind them; other players carry on. Their verified rank and cap stay frozen until the release. Cancel an open item that involves them first."
    lines[#lines + 1] = "This applies before the first verification too: pending earnings block DKP adjustments, credit fixes and leaving. Fixing an unverified main or rank mapping still works. Pending earnings from before an old departure need an approved fix in the GitHub records; they are never restored automatically."
    if not addon.Auction.Active(s) then
    lines[#lines + 1] = "Need: Full members down to -100. An item the Loot Master marks as a major upgrade when opening it (or a published major-upgrade or catch-up row) allows Need down to a hard -200, ahead of Greed. Trials: Greed only, down to 0; no Need or progression items."
    lines[#lines + 1] = "Greed: eligible Full members go before Trials. If no Full member can afford it, the Full member with the most DKP who stays at -100 or above wins; exact ties roll. Trials only if no Full member can pay, down to 0. Free non-gear items still go by /roll."
    lines[#lines + 1] = "Progression Need: down to -200 and it counts as the weekly Need. Progression allocation: half the Need price rounded up, down to -150, and the weekly Need is unchanged."
    lines[#lines + 1] = "Progression awards name the item, player, boss and role reason in public. The approver can't be the proposer or the player. There is no extra progression limit."
    lines[#lines + 1] = "Need is for the main spec of the character in the raid (bind on pickup; no alts outside the raid); off-spec is Greed. The Loot Master checks it; an uninvolved officer checks the award. Older published matrix rows still apply to items opened without a price."
    lines[#lines + 1] = addon.Rulesets and addon.Rulesets.Options(s)
        and "Items go in loot-window order (item ID if unclear). The configured Need / Greed price is saved when the item opens. Non-gear stays free."
        or "Items go in loot-window order (item ID if unclear). Prices by item type, Need / Greed: weapon 100/20, trinket or tier token 75/15, other gear 50/10. Confirmed non-gear items are free and go by /roll."
    end
    lines[#lines + 1] = "The boss kill time decides the raid week (regional reset). Boss DKP goes to the group in the instance; a disconnect counts only as a logged exception; late arrivals earn from the next kill."
    lines[#lines + 1] = "For each raid and week, a player earns only with the first group they kill a boss with in that raid. An approved reassign keeps their DKP but never combines kills from two full clears."
    lines[#lines + 1] = "Wrong claims: an honest mistake is only corrected. Proven deliberate or repeated: a 3-officer panel gives a warning, then a one-raid suspension within 90 days."
    lines[#lines + 1] = "Appeals: a majority of 3 independent officers, not the claimant or the first judges. Every Loot Master award needs a check by an uninvolved officer."
    lines[#lines + 1] = "Retiring the old spreadsheet (cutover) needs a full reset-to-reset shadow week, no unexplained differences, an exported snapshot first and a public date."
    lines[#lines + 1] = "Not decided yet: sanctions for a third or later offence, what happens without enough independent officers, and how rules are amended."
    lines[#lines + 1] = "Official record: the approved private GitHub ledger. This addon's records are a local copy for review and handoff."
        .. (s.config.cutover and (" The switch from the old spreadsheet was recorded on " .. addon.FormatTime(s.config.cutover.time) .. ".") or "")
    for id, a in pairs(s.accounts) do
        lines[#lines + 1] = id .. ": " .. R.Status(s, a) .. ", cap "
            .. (P.Known(a) and tostring(R.Cap(s, a)) or "not verified")
            .. ", DKP " .. R.Balance(a) .. ", lost when a cap went down or the old archive was cleared: " .. (a.points.capForfeited or 0)
            .. (a.membershipIssue and (". Warning: " .. a.membershipIssue) or "")
    end
    for token, c in pairs(s.pendingCredits or {}) do
        if not c.settled then
            local note = addon.Auction and addon.Auction.HeldNote(c)
            lines[#lines + 1] = "Pending earnings " .. token .. ": " .. c.account .. ", " .. c.amount .. " DKP"
                .. (note and (" (" .. note .. ")") or "")
        end
        local a = s.accounts[c.account]
        if not c.settled and a.lastDeparture and c.entry < a.lastDeparture then
            lines[#lines + 1] = "Reconciliation hold " .. token .. ": earned before the player left, so it is not released automatically after they return."
        end
    end
    for id, finding in pairs(s.penalties or {}) do
        if finding.pendingPolicy and not finding.overturned then
            lines[#lines + 1] = "Policy hold on finding #" .. id .. " (" .. finding.account .. "): " .. finding.pendingPolicy
        end
    end
    return table.concat(lines, "\n")
end

function P.handlers.bank(s, e, d)
    R.RequireRole(s, e.actor, "lootmasters"); R.ActiveWeek(s, e.time)
    local loot = s.loot
    Check(loot, "No current item")
    -- An officer-council item nobody asked for (PWB DKP Rules) is banked straight from collection.
    if loot.stage ~= "disenchant" and not (loot.council and loot.stage == "collect") then
        Check(loot.kind == "nongear" and loot.stage == "collect" and not next(loot.claims),
            "Resolve eligible claims first; never force an item on a player")
        Text(d.bankrule, "Public bank rule announced before the drop/claims")
    end
    Check(d.method == "de" or d.method == "vendor" or d.method == "bank", "Method: de, vendor or bank")
    Text(d.proceeds, "Guild bank materials / vendor proceeds / preannounced bank destination")
    Text(d.evidence, "Actual disposition and guild-bank proceeds record")
    e.result = {item = loot.item, drop = loot.drop, run = loot.run, method = d.method,
        proceeds = d.proceeds, reason = d.evidence, cost = 0}
    s.bank = s.bank or {}; s.bank[e.id] = addon.Copy(e.result)
    if loot.drop then s.drops[loot.drop].banked = e.id end
    s.loot = nil
end

local function panel(s, list, excluded)
    Check(type(list) == "table" and #list == 3, "Exactly three independent officer accounts required")
    local ids = {}
    for _, character in ipairs(list) do
        local id = independent(s, character, unpack(excluded))
        Check(not ids[id], "Three distinct people required, not linked alts")
        ids[id] = true
    end
    return ids
end

function P.handlers.misclaim(s, e, d)
    idle(s); officer(s, e.actor)
    local _, id = R.Account(s, d.character)
    Text(d.evidence, "Three-officer finding: clear evidence/admission of deliberate or repeated misclaim, not an honest mistake")
    local judges = panel(s, d.panel, {id})
    Check(judges[person(s, e.actor)], "Recording officer must be on the finding panel")
    local count, total = 0, 0
    for _, p in pairs(s.penalties) do
        if p.account == id and not p.overturned then
            total = total + 1
            if e.time - p.time <= 90 * DAY then count = count + 1 end
        end
    end
    local record = {account = id, panel = judges, time = e.time, evidence = d.evidence, warning = total == 0}
    if total >= 2 then
        record.pendingPolicy = "Third-or-later consequences undecided; finding logged, no invented sanction"
    elseif total == 1 and count == 0 then
        record.pendingPolicy = "Second incident outside 90 days; no specified automatic sanction"
    elseif count > 0 then
        local run = s.runs[d.run]
        Check(run and run.week == s.week.start, "Identify the one actual raid for the suspension")
        record.run = d.run
    end
    s.penalties[e.id] = record
    e.result = addon.Copy(record)
end

function P.handlers.penaltyappeal(s, e, d)
    idle(s); officer(s, e.actor)
    local penalty = s.penalties[d.penalty]
    Check(penalty and not penalty.appealed, "Unknown penalty or appeal already decided")
    Check(penalty.appealFiled or e.time <= penalty.time + 7 * DAY,
        "Appeal must be filed within one week; record a timely appealfile before a later ruling")
    local excluded = {penalty.account}
    for id in pairs(penalty.panel) do excluded[#excluded + 1] = id end
    local judges = panel(s, d.panel, excluded)
    Check(judges[person(s, e.actor)], "Recorder must belong to the appeal panel")
    Check(type(d.overturn) == "table", "Explicit majority votes required")
    local votes, seen = 0, {}
    for _, character in ipairs(d.overturn) do
        local id = person(s, character)
        Check(judges[id] and not seen[id], "Votes must be unique appeal-panel accounts")
        seen[id], votes = true, votes + 1
    end
    Text(d.reason, "Independent three-officer majority ruling and recorded votes")
    penalty.appealed, penalty.overturned = true, votes >= 2
    e.result = {penalty = d.penalty, panel = judges, overturnVotes = votes, overturned = penalty.overturned}
end

-- Registered at load time; before 0.1.29 it existed only after a penaltyappeal had run.
function P.handlers.appealfile(s, e, d)
    officer(s, e.actor)
    local penalty = s.penalties[d.penalty]
    Check(penalty and not penalty.appealed and not penalty.appealFiled, "Unknown or already filed/decided appeal")
    Check(e.time <= penalty.time + 7 * DAY, "Appeal filing deadline: one week")
    Text(d.reason, "Claimant's timely appeal and public filing reference")
    penalty.appealFiled = {time = e.time, entry = e.id, reason = d.reason}
    e.result = {penalty = d.penalty, filed = addon.Copy(penalty.appealFiled)}
end

addon.Policy = P
