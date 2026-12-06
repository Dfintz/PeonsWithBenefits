-- SPDX-License-Identifier: Apache-2.0
local _, addon = ...
local Console = {}
local schemas = {
    setup = "cap:number leader:text officers:list lootmasters:list raidleaders:list",
    roles = "role:text character:optional names:list reason:text",
    cap = "value:number reason:text",
    policy = "reason:text",
    rankmap = "rank:text status:text reason:text",
    rolemap = "role:text ranks:list reason:text",
    membership = "character:text main:text reason:text",
    guildrefresh = "",
    tier = "name:text guide:text phase:text criteria:text",
    classify = "item:number category:text rankOneSpecs:number evidence:text",
    rotlist = "items:numbers evidence:text",
    lock = "",
    account = "id:text character:text spec:text",
    rosteradd = "character:text action:text account:text spec:text checker:optional reason:text",
    alt = "id:text character:text spec:text",
    battletag = "character:text tag:text reason:text",
    discord = "character:text id:text reason:text",
    discordname = "character:text name:text reason:text",
    spec = "character:text spec:text approver:text reason:text",
    week = "start:number finish:number evidence:text",
    farm = "raid:text farm:boolean effective:number evidence:text",
    run = "id:text raid:text group:text evidence:text",
    boss = "run:text boss:number present:list evidence:text checker:optional",
    encounterconfirm = "run:text present:list evidence:text checker:optional",
    open = "run:text boss:number item:number order:text price:tail",
    drop = "run:text boss:number item:number quantity:number evidence:text",
    dropvoid = "id:text reason:text",
    opendrop = "id:text order:text price:tail",
    claim = "character:text mode:text mainSpecNeed:boolean duplicateTier:boolean evidence:text checker:optional",
    offer = "character:text mode:text mainSpecNeed:boolean duplicateTier:boolean evidence:text checker:optional",
    start = "",
    roll = "character:text value:number evidence:text",
    rollrepair = "character:text value:number reason:text",
    pass = "character:text evidence:text",
    close = "",
    award = "character:text mainSpecNeed:boolean tradeUntil:number evidence:text checker:optional",
    enchanter = "character:text",
    disenchant = "character:text tradeUntil:number evidence:text",
    cancel = "reason:text",
    plan = "id:text item:number character:text legitimate:boolean duplicateTier:boolean approval:text reason:text",
    lateplan = "id:text item:number character:text legitimate:boolean duplicateTier:boolean approval:text reason:text drop:text",
    progression = "plan:text tradeUntil:number evidence:text checker:optional",
    improper = "award:number reason:text checker:optional",
    reverse = "award:number traded:boolean reason:text checker:optional",
    repair = "award:number cost:number need:boolean reversed:boolean reason:text checker:optional",
    adjust = "character:text amount:number reason:text",
    creditrepair = "character:text raid:text group:text bosses:numbers amount:number forfeited:number reason:text",
    depart = "character:text reason:text",
    returned = "character:text reason:text",
    appeal = "award:number first:text second:text reason:text",
    category = "character:text category:text role:optional reason:text",
    team = "id:text name:text size:number parent:optional leads:list lootmasters:list reason:text",
    teamretire = "id:text reason:text",
    teammember = "team:text character:text action:text reason:text",
    lootrules = "method:text price:text minimum:number window:number decay:number reason:text",
    bidopen = "",
    bids = "bids:bidlist"
}
local confirmedSchemas = {
    adopt = "region:text reason:text",
    verifyrank = "character:text rank:text evidence:text",
    matrix = "item:number spec:text kind:text evidence:text",
    amend = "item:number spec:text kind:text evidence:text approval:optional reason:text",
    settlecredit = "character:text reason:text",
    reassign = "character:text raid:text group:text approval:text reason:text",
    shadow = "start:number evidence:text",
    cutover = "discrepancies:number snapshot:text evidence:text approval:optional readonly:text",
    bank = "method:text proceeds:text evidence:text bankrule:optional",
    misclaim = "character:text panel:list run:optional evidence:text",
    penaltyappeal = "penalty:number panel:list overturn:list reason:text",
    appealfile = "penalty:number reason:text",
    tradeaward = "award:number traded:boolean character:text mode:text mainSpecNeed:boolean duplicateTier:boolean checker:text reason:text evidence:text",
    week = "start:number finish:number evidence:text region:text",
    boss = "run:text boss:number present:list evidence:text killed:number checker:optional",
    open = "run:text boss:number item:number order:text kind:text method:text price:tail major:flag",
    opendrop = "id:text order:text kind:text method:text price:tail major:flag",
    plan = "id:text item:number character:text legitimate:boolean duplicateTier:boolean approval:text reason:text requirement:text",
    lateplan = "id:text item:number character:text legitimate:boolean duplicateTier:boolean approval:text reason:text drop:text requirement:text",
    progression = "plan:text tradeUntil:number evidence:text checker:optional character:text"
}

function Console.Schemas(ledger)
    local result = addon.Copy(schemas)
    result.adopt = confirmedSchemas.adopt
    -- The team field only appears once a team exists, so guilds without teams keep the original run form.
    if ledger and ledger.state and ledger.state.teams and next(ledger.state.teams) ~= nil then
        result.run = result.run .. " team:tail"
    end
    if ledger and addon.Policy.Active(ledger.state) then
        for command, schema in pairs(confirmedSchemas) do result[command] = schema end
    end
    if ledger and addon.Rulesets then return addon.Rulesets.Schemas(ledger.state, result) end
    return result
end

local function split(text, delimiter)
    local parts, start = {}, 1
    while true do
        local position = text:find(delimiter, start, true)
        if not position then
            parts[#parts + 1] = text:sub(start):match("^%s*(.-)%s*$")
            return parts
        end
        parts[#parts + 1] = text:sub(start, position - 1):match("^%s*(.-)%s*$")
        start = position + #delimiter
    end
end

local function parse(value, kind)
    if kind == "number" then
        addon.Check(tonumber(value) ~= nil, "Number required: " .. value)
        return tonumber(value)
    elseif kind == "boolean" then
        addon.Check(value == "yes" or value == "no", "Boolean must be yes or no")
        return value == "yes"
    elseif kind == "optional" or kind == "tail" then
        if value == "-" then return nil end
        return addon.Text(value)
    elseif kind == "flag" then
        if value == "-" then return nil end
        addon.Check(value == "yes" or value == "no", "Use yes, no or - for an optional yes/no field")
        return value == "yes"
    elseif kind == "bidlist" then
        -- NAME:AMOUNT:ms or os, comma-separated; typed bids are recorded as manual entries.
        if value == "-" then return {} end
        local result = {}
        for i, part in ipairs(split(value, ",")) do
            local character, amount, spec = part:match("^(.-)%s*:%s*(%-?%d+)%s*:%s*(%a+)$")
            addon.Check(character and character ~= "", "Write each bid as NAME:AMOUNT:ms or NAME:AMOUNT:os")
            result[i] = {character = addon.Text(character), amount = tonumber(amount),
                spec = spec:lower(), source = "manual"}
        end
        return result
    elseif kind == "list" or kind == "numbers" then
        if value == "-" then return {} end
        local result = split(value, ",")
        for i, part in ipairs(result) do
            result[i] = kind == "numbers" and parse(part, "number") or addon.Text(part)
        end
        return result
    end
    return addon.Text(value)
end

function Console.Help(ledger)
    local schemas = Console.Schemas(ledger)
    local reference = {
        "PwB Loot / CLM-derived. " .. addon.NativeTested,
        "Officers: /cdkp opens Raid night; everyone else gets this console. /cdkp home opens this console; /cdkp command|arg|arg also works.",
        "raidstart opens guided Setup / People / Raid / Diagnostics steps; Next never records a change.",
        "Item prices are automatic from the item type (Need/Greed): weapon 100/20, trinket 75/15, everything else 50/10; tier tokens 75/15 are picked by the Loot Master. open and opendrop take the price next to last: weapon, trinket, token or normal.",
        "Need is for the main spec of the character in the raid; off-spec is Greed. Under the adopted guild rules, the last open/opendrop field marks a major upgrade (yes/no): Need on that item may go down to -200 instead of -100. The second officer checks it with the award.",
        "settings shows current policy and opens only existing journal-backed settings; Need-group order is fixed.",
        "Full-member allocations: ceil(Need / 2), minimum -150; weekly Need unchanged. Trials cannot receive progression.",
        "Membership uses one designated main. The adopted guild rules retain last verified rank/cap; never verified means pending earnings and no paid loot.",
        "Use rankmap, membership and verifyrank; guildrefresh logs changes. Export backup, then switch to the new rules; old events are never rewritten.",
        "roster opens the guild roster. rolemap|ROLE|RANK,RANK|REASON (leader) approves which guild ranks hold officers, lootmasters or raidleaders; - stops syncing that role.",
        "Synced roles add to the recorded lists and update on each recorded entry from a fresh, complete roster read. Stale, partial or empty reads change nothing.",
        "After verification: settlecredit|CHARACTER|RECONCILIATION_REASON releases all account pending earnings in kill order; later verified rank/cap is ASSUMED for that period, overflow logged/forfeited.",
        "Pending earnings HOLD paid participation/balance changes; later boss earnings queue. Settle before claims. New gear Greed: payable Full rolls/fallback before Trials; floors -100/0.",
        "ENCOUNTER_END captures each known boss kill for confirmation: encounterconfirm|RUN|PRESENT_LIST|EVIDENCE|OFFICER (a second officer checks the kill) records the oldest captured kill of the recorded week whose boss is not credited yet. Credit boss by hand only appears when capture fails; boss|... always works from the console.",
        "weekly reset is checked against C_DateAndTime when available; mismatch pauses reset-dependent writes, unavailable is shown as a warning.",
        "Guild ranks use 1-based roster rows; refresh is throttled to 10 seconds, preferring C_GuildInfo.GuildRoster then GuildRoster.",
        "Player identity is the full character name: first name and surname on WoW: Forever (no realm), Name-Realm where the client gives realms; no UnitGUID is required. Popup traffic queues at one outbound message per 1.1 seconds.",
        "Use digest for a read-only non-cryptographic journal comparison; the approved private GitHub ledger is authoritative.",
        "GitHub remains authoritative. Offline tools validate exports and can generate a public page or Discord post; nothing is uploaded or posted without the explicit send command.",
        "Sync is opt-in: after setup, only the configured guild leader starts the first host, then hands to one Loot Master. Replicas are read-only; divergent journals never merge. Use /cdkp sync help.",
        "Addon-message names and remote-approval receipts are not cryptographic proof. Compare forks through GitHub; keep one agreed writer.",
        "snapshot shows journal SHA-256; snapshotcheck|FULL_COMMIT|LAST_EVENT_ID|JOURNAL_SHA256 saves a local manual comparison, NOT remote approval.",
        "handoff uses the last checked snapshot prefix (or all history if never checked); handoff|BASE_EVENT_ID overrides the range. Add |csv for CSV. Never uploads or accepts.",
        "standings and history open read-only searchable rows; characters remains the copyable export.",
        "notes previews opt-in officer-note references (cdkp:NAME -> public page #p-NAME, never a balance); notes|apply|CODE writes up to 10, guild-visible, UNVERIFIED on Forever.",
        "Popup protocol 4 requires the same release; choices have bounded retries and LM-confirmed status. Timeout is never Pass.",
        "Raid names: Barrow Deeps (8), Hyjal Summit (13), Onyxia's Lair (1); legacy Deeps/Hyjal keys remain compatible.",
        "Departure clears positive active DKP and archived reserve; negative debt and historical archive records remain.",
        "lootrules|capped or auction|full or second|MINIMUM|SECONDS|DECAY_PERCENT|REASON (Guild Master, no item open) changes the loot rules from the next item. Weekly decay (0 = off) takes that percent of positive DKP at each fixed server reset; pending earnings decay as if already paid in, losing what decay would have taken and anything over the cap. The recorder catches up offline resets before new records; debt is untouched.",
        "Blind auction: open the item, then bidopen starts the bidding time. Players whisper the Loot Master (50, 50 os, pass) or use the popup. When time is up, bids|NAME:AMOUNT:ms,NAME:AMOUNT:os (or bids|- for none) records them. Main spec beats off spec; equal top bids /roll. Whisper and popup bidding are not yet tested in WoW: Forever; typed bids always work.",
        "Tax and other point modes are not active.",
        "acceptance opens pending native test instructions and copyable build/replay evidence; no automatic certification.",
        "testmode opens a disposable fictional raid; testmode|need/tie/debt/missed/greed/progression/refund resets its scenario.",
        "testreport copies practice instructions/state; testmode|off discards practice data and restores the live ledger.",
        "TEST MODE disables networking/live loot capture; sample rolls and awards are fictional, not native acceptance.",
        "grouptest|tie or grouptest|clear starts a group test with your real party or raid: real popups, /roll reading, loot capture and sync on separate test channels, test DKP only.",
        "Group members with the addon get a Join prompt (grouptest|join or grouptest|decline); grouptest|end or grouptest|leave restores live data.",
        "raidcheck shows who in your party or raid has PwB Loot and whether they carry the flasks, food, elixirs and potions on the list for a 3-4 hour raid; raidcheck|list edits that list on this PC. Only the raid leader or an assistant can ask the group; anyone can check themselves. Players can hide their bags in Settings. Advice only, never part of DKP; unverified in Forever.",
        "All commands are literal data, NOT Lua. Use exact full character names (on WoW: Forever: first name and surname, no realm).",
        "Fields separated by | ; lists by comma ; booleans yes/no. Checker: a second, uninvolved officer; - only where the form allows none.",
        "Full/trial caps: 280/100 (also limited by adopted global cap). Normal floors: -100/0.",
        "Manually attest published criteria, second approvals, actual loot and trade windows.",
        "Need: highest active group, highest current DKP within it (G5 least negative); roll only exact highest-balance ties.",
        "Start resolves unique Need winners immediately. Called ties: observe /roll 1-100, record roll, wait 30s, close.",
        "First missed call opens another shared 30s; valid rolls stand; second misses withdraw.",
        "Ties start a fresh 30s window for the tied accounts only. Repeat until resolved.",
        "Announce item order and roll calls to the raid. A resolved winner can be announced automatically; an announcement is not a handover.",
        "export (human TSV), export|csv (journal rows), export|json (journal JSON); all are copyable local output.",
        "characters (TSV), characters|csv or characters|json exports the roster snapshot separately.",
        "CSV stores each event's nested data/result as JSON text; JSON retains the versioned journal for external processing.",
        "Use state for deadlines/winner, export for the public sheet/log, help for syntax.",
        "characters exports character/BattleTag/shared DKP rows; alts repeat account values.",
        "BattleTags are manual mappings, NOT discovered or verified by WoW; missing tags stay blank.",
        "discord records a manual Discord member ID shared by all linked characters.",
        "discordname records a manually confirmed display name; it is not a verified Discord identity.",
        "overview opens the leader/LM raid dashboard. Drops remain observations, not awards.",
        "Overview headers sort; Filter changes display only; Columns and window layout save locally.",
        "Raid night: Capture loot stages the open loot window; Review loot opens the editable review. Acknowledge duplicates, then Record reviewed journals the drops.",
        "distribution opens the item queue/candidate workspace. Browsing never changes the active call.",
        "Auto capture in Raid night stages LOOT_OPENED items for review; confirm run/boss and duplicate checks before recording.",
        "Use drop for manual observations, opendrop to link loot handling, dropvoid for duplicate corrections.",
        "Use People (Add people, or select a player and press Actions) or Raid night / the home Now action to record a roll instead of typing pipes.",
        "category|CHARACTER|core/casual|tank/healer/dps or -|REASON sets raiding commitment (leader/officers): core = committed, casual = occasional/social. Neither changes DKP priority.",
        "Trial is the DKP membership status from Rank: Full/Trial, not a separate category. Linked alts share their main's status, DKP and weekly Need.",
        "Teams are optional: team|ID|NAME|10/20/40|PARENT or -|LEADS|LOOTMASTERS|REASON (leader), teammember|TEAM|CHARACTER|add/remove|REASON, teamretire|ID|REASON. Leads and Loot Masters must already hold the guild-wide role.",
        "Once a team exists, run takes an optional last field: the team ID, or - for the whole guild. A team run can only be recorded by that team's leads or Loot Masters, the leader or officers.",
        "diagnostics copies client/build checks without account identifiers; hide closes the panel.",
        "minimap hides/shows the minimap button (left-click: Raid night for officers or this panel, right-click: raid start, drag: move).",
        "Player popups (experimental): host, follow|LOOT MASTER'S FULL NAME, invite|character|need/greed|checker-or--|evidence.",
        "Ledger sync is opt-in: /cdkp sync help. One writer; replicas verify and replay the append-only journal. GitHub remains authoritative; no fork is merged.",
        "Game-reported sender names and remote-approval receipts are not cryptographic proof. Keep only one host; use a same-history handover before changing writers.",
        "publish retries current invitations/call status; networkoff disconnects popups without changing DKP.",
        "LM verifies eligibility before inviting; start opens the shared call after responses arrive.",
        "Called popups attempt real /roll 1-100 once per round; LM must record observed scores manually.",
        "\n== COMMAND SYNTAX (command|field|field) =="
    }
    local lines = {
        "== QUICK START ==",
        "Officers open Raid night with /cdkp; its Menu button or /cdkp home opens this console. The Now line shows your next step; Find action searches everything else and Support has Help, Diagnostics and test mode.",
        "raidstart is the guided raid checklist; Next never records a change. settings shows the current rules.",
        "standings and history open read-only searchable rows; state shows deadlines and the winner.",
        "export copies the public sheet/log; diagnostics copies client checks. People and its Actions menu avoid typing pipes.",
        "Commands are literal data, not Lua. Use exact full character names (first name and surname on Forever); fields are separated by |."
    }
    if ledger then
        if ledger.state.config and addon.Policy.Active(ledger.state) then
            table.insert(lines,2,"Loot system: "..addon.Rulesets.Label(ledger.state)..".")
        end
        lines[#lines + 1] = "\n== CURRENT POLICY =="
        lines[#lines + 1] = addon.Policy.Report(ledger)
    end
    lines[#lines + 1] = "\n== REFERENCE =="
    for _, line in ipairs(reference) do lines[#lines + 1] = line end
    local names = {}
    for name in pairs(schemas) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
        local fields = {}
        for field in schemas[name]:gmatch("%S+") do fields[#fields + 1] = field end
        lines[#lines + 1] = name .. (#fields > 0 and "|" .. table.concat(fields, "|") or "")
    end
    return table.concat(lines, "\n")
end

-- In-game text has no tab glyph, so the summary spells balances out; export keeps the tab-separated columns.
local function readableBalances(ledger)
    local s, ids = ledger.state, {}
    for id in pairs(s.accounts) do ids[#ids + 1] = id end
    table.sort(ids)
    local lines = {"== BALANCES (one line per shared account; its characters share this balance) =="}
    if #ids == 0 then lines[2] = "No accounts yet." end
    for _, id in ipairs(ids) do
        local account = s.accounts[id]
        local points = addon.Models.PointInfo.Attach(addon.Copy(account.points))
        local earnings, refunds, overCap = points.blocked, points.refundForfeited or 0, points.capForfeited or 0
        local cap = addon.Rules.Cap(s, account)
        local floor = addon.Rules.Floor(s, account)
        local parts = {
            id .. ": " .. points:Balance() .. " DKP",
            "Need this week " .. (next(account.needs) and "yes" or "no"),
            "membership " .. addon.Rules.Status(s, account),
            addon.Rulesets.CapText(s,account)=="No cap" and "no cap"
                or addon.Policy.Active(s) and not addon.Policy.Known(account) and "cap UNVERIFIED"
                or cap == math.huge and "no cap" or "cap " .. cap,
            floor == -math.huge and "no floor" or "floor " .. floor,
            "forfeited " .. (earnings + refunds + overCap) .. " (earnings " .. earnings .. ", refunds " .. refunds
                .. ", over cap " .. overCap .. ")",
        }
        if (points.reserve or 0) ~= 0 then parts[#parts + 1] = "archived reserve " .. points.reserve end
        if account.membershipCharacter then parts[#parts + 1] = "rank from " .. account.membershipCharacter end
        lines[#lines + 1] = table.concat(parts, ", ")
    end
    return table.concat(lines, "\n")
end

function Console.State(ledger, now)
    local s, lines = ledger:Snapshot(), {}
    if ledger.practice then lines[#lines + 1] = "TEST MODE - fictional temporary ledger: " .. ledger.practice end
    lines[#lines + 1] = "LOCAL APPEND-ONLY JOURNAL; GitHub remains authoritative. In-game sync and officer receipts are not cryptographic proof."
    lines[#lines + 1] = addon.Policy.Report(ledger)
    lines[#lines + 1] = "Server time: " .. now .. "  Journal entries: " .. #ledger.database.events
    if not s.config then
        lines[#lines + 1] = "NOT CONFIGURED. Confirm the cap, then setup. See help."
        return table.concat(lines, "\n")
    end
    local options=addon.Rulesets.Options(s)
    local capText=options and (options.capEnabled
        and ("Balance caps: Full "..options.fullCap..", Trial "..options.trialCap) or "No balance cap")
        or (addon.Rulesets.PWB(s) and "No balance cap" or "Adopted cap: " .. s.config.cap)
    lines[#lines + 1] = capText
        .. "  Guild Raid Leader: " .. s.config.leader
    if s.config.roleRanks then
        for _, role in ipairs({"officers", "lootmasters", "raidleaders"}) do
            local ranks = s.config.roleRanks[role]
            if ranks then
                local synced = s.config.syncedRoles and s.config.syncedRoles[role] or {}
                lines[#lines + 1] = "Rank sync " .. role .. ": ranks " .. table.concat(ranks, ", ")
                    .. " -> " .. (#synced > 0 and table.concat(synced, ", ") or "nobody yet")
            end
        end
        if s.config.roleSyncIssue then lines[#lines + 1] = "Rank sync paused: " .. s.config.roleSyncIssue end
    end
    if s.week then
        lines[#lines + 1] = "Shared week: " .. s.week.start .. " -> " .. s.week.finish
        if ledger.practice or addon.Client and addon.Client.WeeklyResetCheck then
            local check = ledger:WeeklyResetCheck(s.week)
            if not check.available then lines[#lines + 1] = "WEEKLY RESET WARNING: " .. check.reason
            elseif not check.matches then lines[#lines + 1] = "WEEKLY RESET MISMATCH: reset-dependent writes are paused"
            else lines[#lines + 1] = "Weekly reset API agrees with recorded boundary" end
        end
        if now >= s.week.finish then
            lines[#lines + 1] = "RESET DUE: cancel any unfinished item, then record actual week boundaries."
        end
    else lines[#lines + 1] = "Weekly reset boundaries NOT SET." end
    if s.tier then
        lines[#lines + 1] = "Tier: " .. s.tier.name .. "  Guide: " .. s.tier.guide .. "  Phase: " .. s.tier.phase
        lines[#lines + 1] = "List locked: " .. tostring(s.tier.locked) .. "  Criteria: " .. s.tier.criteria
    end
    for _, name in ipairs({"Deeps", "Hyjal", "Onyxia"}) do
        local raid = s.raids[name]
        local displayName = addon.Rules.RaidNames()[name] or name
        lines[#lines + 1] = displayName .. ": " .. (raid.farm and "farm" or "non-farm")
        if raid.pending then
            lines[#lines + 1] = "  Scheduled farm=" .. tostring(raid.pending.farm)
                .. " no earlier than reset " .. raid.pending.effective
        end

    end
    local loot = s.loot
    if loot then
        lines[#lines + 1] = "Item " .. loot.item .. ": " .. loot.stage .. " / " .. (loot.mode or "claims")
            .. (loot.council and "  PwB Loot: Council - officers set the cost"
                or loot.auction and ("  " .. addon.Rulesets.Label(s) .. ": minimum bid " .. loot.auction.minimum .. ", winner pays "
                .. addon.Auction.PRICE_NAMES[loot.auction.rule])
                or ("  Need=" .. loot.need .. " Greed=" .. loot.greed))
        lines[#lines + 1] = "Announced order: " .. loot.order
        if loot.auction and loot.stage == "bidding" then
            lines[#lines + 1] = "Bidding ends: " .. loot.deadline .. " (" .. math.max(0, loot.deadline - now)
                .. "s). Then record the bids."
        end
        if loot.auction and loot.auction.price and loot.winner then
            lines[#lines + 1] = "Auction price: " .. loot.auction.price .. " DKP ("
                .. (loot.auction.group == "all" and "pooled spec" or loot.auction.group == "ms" and "main spec" or "off spec") .. " bids)"
        end
        if not (loot.council or loot.auction) then
            lines[#lines + 1] = "Resolution phase: " .. (loot.rot and "ROT-PREVENTION NEED (published list)" or "ordinary floor-compliant claims")
            for _, group in ipairs({1,2,3,4,5}) do
                local offered, answered = 0, 0
                for id in pairs(loot.offers or {}) do
                    if addon.Rules.Priority(s.accounts[id],loot.need)==group then
                        offered=offered+1
                        if loot.claims[id] then answered=answered+1 end
                    end
                end
                if offered>0 then
                    lines[#lines+1]="Popup group "..group..": "..answered.."/"..offered.." responses recorded"
                end
            end
            for id, offer in pairs(loot.offers or {}) do
                if not loot.claims[id] then lines[#lines+1]="AWAITING popup choice: "..offer.character end
            end
            lines[#lines+1]=loot.needResolution=="balance-v1"
                and "Need policy: group > highest current DKP > exact tied rolls (G5 least negative)"
                or "Need policy: historical group > roll (item opened before hybrid adoption)"
        end
        if loot.stage == "rolling" then
            lines[#lines + 1] = "Deadline: " .. loot.deadline .. " ("
                .. math.max(0, loot.deadline - now) .. "s)  Second call=" .. tostring(loot.secondCall)
                .. "  Tie=" .. tostring(loot.tie == true)
        end
        if loot.winner then
            lines[#lines + 1] = "RESOLVED account: " .. loot.winner .. "  Greed fallback=" .. tostring(loot.fallback == true)
            lines[#lines + 1] = "Award in the game, then record award. This addon does not transfer items."
        end
        local ids = {}
        for id in pairs(loot.claims) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local claim = loot.claims[id]
            local a = s.accounts[id]
            local roll = loot.roundRolls and loot.roundRolls[id]
                or (loot.rolls and loot.rolls[id])
            lines[#lines + 1] = id .. " (" .. claim.character .. ") " .. claim.mode
                .. (claim.mode == "bid" and (" " .. claim.bid .. " " .. claim.bidSpec .. " via " .. claim.source) or "")
                .. " balance=" .. addon.Rules.Balance(a)
                .. (not loot.auction and not loot.council and (" group=" .. addon.Rules.Priority(a, loot.need)) or "")
                .. " active=" .. tostring(claim.active) .. " roll=" .. tostring(roll or "-")
                .. " called=" .. tostring(loot.pending and loot.pending[id] == true)
        end
    end
    lines[#lines + 1] = "\n" .. readableBalances(ledger)
    return table.concat(lines, "\n")
end

function Console.Digest(ledger)
    local journal = ledger:ExportJSON()
    local hash = 146959810
    for index = 1, #journal do hash = (hash * 65599 + journal:byte(index)) % 2147483647 end
    local accounts = {}
    for id, account in pairs(ledger.state.accounts) do
        accounts[#accounts + 1] = {id = id, balance = addon.Rules.Balance(account),
            status = addon.Rules.Status(ledger.state, account)}
    end
    table.sort(accounts, function(a, b) return a.id < b.id end)
    local lines = {"READ-ONLY JOURNAL DIGEST; non-cryptographic comparison only, not authentication.",
        "Share the same ledger snapshot/format before comparing; the approved private GitHub ledger remains authoritative.",
        "Events: " .. #ledger.database.events,
        "Fingerprint: CDKP1-" .. string.format("%08x", hash)}
    for _, account in ipairs(accounts) do
        lines[#lines + 1] = account.id .. ": " .. account.balance .. " DKP, membership " .. account.status
    end
    return table.concat(lines, "\n")
end

function Console.Run(ledger, command, canWrite)
    local parts = split(command, "|")
    local name = table.remove(parts, 1)
    if name == "help" then return Console.Help(ledger) end
    if name == "state" then return Console.State(ledger, ledger.clock()) end
    if name == "export" then
        addon.Check(#parts <= 1, "Syntax: export [tsv|csv|json]")
        local format = parts[1] ~= "" and parts[1] or nil
        return ledger:Export(format)
    end
    if name == "characters" then
        addon.Check(#parts <= 1, "Syntax: characters [tsv|csv|json]")
        local format = parts[1] ~= "" and parts[1] or nil
        return ledger:Characters(format)
    end
    if name == "digest" then
        addon.Check(#parts == 0, "Syntax: digest")
        return Console.Digest(ledger)
    end
    if name == "snapshot" then
        addon.Check(#parts == 0, "Syntax: snapshot")
        return addon.Snapshot.Report(ledger)
    end
    if name == "snapshotcheck" then
        addon.Check(#parts == 3, "Syntax: snapshotcheck|FULL_COMMIT|LAST_EVENT_ID|JOURNAL_SHA256")
        return addon.Snapshot.Check(ledger, parts[1], tonumber(parts[2]), parts[3])
    end
    if name == "handoff" then
        addon.Check(#parts<=2,"Syntax: handoff[|BASE_EVENT_ID][|csv] (0 includes all history)")
        local base,format
        if parts[1]=="csv" and #parts==1 then format="csv"
        elseif #parts>0 then
            base=tonumber(parts[1])
            addon.Integer(base,"Reviewed base event ID",0)
            format=parts[2]
        end
        return addon.Snapshot.Handoff(ledger,base,format)
    end
    if name == "notes" then return addon.OfficerNotes.Command(ledger, parts, canWrite) end
    addon.Check(canWrite ~= false, "Writes disabled: this client does not meet the checked API/interface requirements")
    local schema = Console.Schemas(ledger)[name]
    addon.Check(schema ~= nil, "Unknown command. Use help.")
    local fields = {}
    for field in schema:gmatch("%S+") do fields[#fields + 1] = field end
    local required = #fields
    while required > 0 and (fields[required]:match(":tail$") or fields[required]:match(":flag$")) do
        required = required - 1
    end
    addon.Check(#parts >= required and #parts <= #fields,
        "Wrong field count. Syntax: " .. name .. "|" .. schema:gsub(" ", "|"))
    local data = {}
    for index, field in ipairs(fields) do
        local key, kind = field:match("^(%w+):(%w+)$")
        if parts[index] ~= nil then data[key] = parse(parts[index], kind) end
    end
    local id = ledger:Execute(name, data)
    return "Recorded entry " .. id .. " (" .. name .. ").\n" .. Console.State(ledger, ledger.clock())
end

addon.Console = Console
