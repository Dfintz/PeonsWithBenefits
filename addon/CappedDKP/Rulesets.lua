-- SPDX-License-Identifier: Apache-2.0
-- Original versioned policy profiles. Old journals have no profile event and retain their original rules.
local _, addon = ...
local S = {handlers = {}}
local R, Check, Text, Integer = addon.Rules, addon.Check, addon.Text, addon.Integer
local DAY = 86400
S.NAMES = {capped = "PwB Loot: Fixed prices", auction = "Blind auction", pwb = "PwB Loot: Silent bids (original)"}

function S.Profile(s)
    return s.config and s.config.profile and s.config.profile.name
        or (addon.Auction.Active(s) and "auction" or "capped")
end

function S.PWB(s) return S.Profile(s) == "pwb" end

-- PWB version 2 ("DKP Rules"): open silent bids or an officer council, chosen by the Guild Master.
S.METHODS = {council = "Council", bids = "Silent bids"}
-- Council answers may also come from raid chat: unlike a bid, an answer is not secret.
S.COUNCIL_SOURCES = {popup = true, raid = true, whisper = true, manual = true}
S.CUSTOM_POLICY = "guild-options-v1"
S.MODE_NAMES = {council="Loot Council", capped="DKP Cap", bids="DKP Bid"}
S.OPTION_ORDER = {"boss","finalBoss","fullClear","allowanceEnabled","allowance","capEnabled","fullCap","trialCap",
    "decayEnabled","decay","minimum","window","weaponNeed","weaponGreed","trinketNeed","trinketGreed",
    "otherNeed","otherGreed","penaltiesEnabled","latePenalty","noShowPenalty","consumablesEnabled",
    "consumablesPenalty","specialEnabled","resistanceCost","mainSpecFirst"}
S.OPTION_FIELDS = {
    boss={"Boss DKP",0,1000}, finalBoss={"Final boss DKP",0,1000}, fullClear={"Full-clear bonus",0,1000},
    allowanceEnabled={"First-raid allowance"}, allowance={"First-raid DKP",1,1000},
    capEnabled={"Balance caps"}, fullCap={"Full-member cap",1,100000}, trialCap={"Trial cap",1,100000},
    decayEnabled={"Weekly decay"}, decay={"Weekly decay (%)",1,50},
    minimum={"Minimum bid",1,1000}, window={"Bid window (seconds)",10,120},
    weaponNeed={"Weapon Need",1,10000}, weaponGreed={"Weapon Greed",0,10000},
    trinketNeed={"Trinket / token Need",1,10000}, trinketGreed={"Trinket / token Greed",0,10000},
    otherNeed={"Other gear Need",1,10000}, otherGreed={"Other gear Greed",0,10000},
    penaltiesEnabled={"Late / no-show penalties"}, latePenalty={"Late penalty",1,1000},
    noShowPenalty={"No-show penalty",1,1000}, consumablesEnabled={"Reviewed consumables penalty"},
    consumablesPenalty={"Consumables penalty",1,1000}, specialEnabled={"Special assignments"},
    resistanceCost={"Resistance assignment cost",0,10000},
    mainSpecFirst={"Main spec before off spec"},
}

function S.Options(s)
    local profile = s.config and s.config.profile
    return profile and profile.policy == S.CUSTOM_POLICY and profile.options or nil
end

function S.Defaults(method)
    Check(S.MODE_NAMES[method], "Choose Loot Council, DKP Cap or DKP Bid")
    local capped = method == "capped"
    return {boss=capped and 5 or 2, finalBoss=capped and 10 or 2, fullClear=capped and 5 or 2,
        allowanceEnabled=not capped, allowance=30, capEnabled=capped, fullCap=280, trialCap=100,
        decayEnabled=not capped, decay=20, minimum=10, window=30,
        weaponNeed=100,weaponGreed=20,trinketNeed=75,trinketGreed=15,otherNeed=50,otherGreed=10,
        penaltiesEnabled=not capped,latePenalty=5,noShowPenalty=15,consumablesEnabled=not capped,
        consumablesPenalty=5,specialEnabled=true,resistanceCost=0,mainSpecFirst=true}
end

function S.OptionValue(key, value)
    local field = S.OPTION_FIELDS[key]
    Check(field, "Unknown guild rule")
    if field[2] then
        value = tonumber(value)
        Integer(value, field[1], field[2])
        Check(value <= field[3], field[1] .. " must be at most " .. field[3])
    else
        Check(value == "true" or value == "false" or type(value) == "boolean", field[1] .. " must be on or off")
        value = value == true or value == "true"
    end
    return value
end

function S.PrepareOptions(s, kind, d)
    if kind == "setup" or kind == "lootmode" then return S.Defaults(kind == "setup" and "council" or d.method) end
    local current = S.Options(s)
    Check(current, "Choose a loot method before customizing guild rules")
    local options = addon.Copy(current)
    options[d.key] = S.OptionValue(d.key, d.value)
    return options
end

function S.CapForStatus(s, status, options)
    options = options or S.Options(s)
    if options then return options.capEnabled and (status == "full" and options.fullCap or options.trialCap) or math.huge end
    return S.PWB(s) and math.huge or math.min(s.config.cap, status == "full" and 280 or 100)
end

function S.Specials(s)
    local options = S.Options(s)
    return S.PWB(s) and (not options or options.specialEnabled)
end

function S.AssignmentCost(s, kind)
    local options = S.Options(s)
    if kind == "progression" then
        return options and S.Method(s) == "bids" and options.minimum or 10
    elseif kind == "resistance" then
        return options and options.resistanceCost or 0
    end
end

function S.RaidTools(s) return S.PWB(s) or S.Options(s) ~= nil end

function S.UsesNights(s)
    local options = S.Options(s)
    return S.PWB(s) or options and (options.penaltiesEnabled or options.consumablesEnabled) or false
end

local function configure(s, e, method, options)
    local expected = S.PrepareOptions(s, e.kind, e.data)
    Check(e.data.rulesPolicy == S.CUSTOM_POLICY, "Unsupported guild rules; update the addon")
    Check(type(options) == "table", "Recorded guild options required")
    for key, value in pairs(options) do
        Check(S.OPTION_FIELDS[key] and value == expected[key], "Guild options differ from the requested change")
    end
    for key, value in pairs(expected) do Check(options[key] == value, "Missing recorded guild option: " .. key) end
    Check(method ~= "capped" or options.mainSpecFirst, "DKP Cap keeps its Need/Greed eligibility and priorities")
    for _, a in pairs(s.accounts) do
        Check(method == "capped" or R.Balance(a) >= 0, "Reconcile negative balances before Council or DKP Bid")
        if options.capEnabled then
            local ranks = e.data.membershipSnapshot and e.data.membershipSnapshot.ranks or {}
            local rank = ranks[a.membershipCharacter]
            local status = rank and s.config.rankMappings[rank] or R.Status(s,a)
            Check(R.Balance(a) <= S.CapForStatus(s,status,options),
                "Balance exceeds the new cap; explicitly reconcile it before changing guild rules")
        end
    end
    addon.Auction.handlers.lootrules(s,e,{method=method=="capped" and "capped" or "auction",
        price="full",minimum=options.minimum,window=options.window,decay=options.decayEnabled and options.decay or 0,
        decayPolicy=addon.Auction.DECAY_POLICY,reason=e.data.reason or "New guild defaults"})
    s.config.profile = {name=method=="capped" and "capped" or "pwb",version=3,method=method~="capped" and method or nil,
        mode=method,policy=S.CUSTOM_POLICY,options=addon.Copy(options),
        allowance=options.allowanceEnabled and options.allowance or 0,entry=e.id,time=e.time}
    s.config.cap = options.fullCap
    for _, a in pairs(s.accounts) do
        local known = addon.Policy.Known(a)
        if known then
            local cap = S.CapForStatus(s,known.status)
            known.cap = cap == math.huge and 0 or cap
            a.activeCap = known.cap
        end
    end
    for _, run in pairs(s.runs) do
        if s.week and run.week == s.week.start and not next(run.bosses) then
            run.profile,run.allowance,run.guildOptions = S.Profile(s),s.config.profile.allowance,addon.Copy(options)
        end
    end
    e.result = addon.Copy(s.config.profile)
end

function S.Version(s)
    return s.config and s.config.profile and s.config.profile.version or 1
end

function S.V2(s) return S.PWB(s) and S.Version(s) >= 2 end

function S.Method(s)
    return S.V2(s) and s.config.profile.method or nil
end

function S.Label(s)
    if S.Options(s) then return S.MODE_NAMES[s.config.profile.mode] end
    local method = S.Method(s)
    return method and ("PwB Loot: " .. S.METHODS[method]) or S.NAMES[S.Profile(s)]
end

function S.TierDays(s, time)
    if not (s.pwbTier and time) then return nil end
    return math.max(0, math.floor((time - s.pwbTier.started) / DAY))
end

function S.Allowance(s, a)
    local profile = s.config and s.config.profile
    return not a.firstRaidEntry and profile and profile.allowance or 0
end

function S.CapText(s, a)
    if (S.PWB(s) or S.Options(s)) and S.CapForStatus(s,"full") == math.huge then return "No cap" end
    return addon.Policy.Known(a) and tostring(R.Cap(s, a)) or "Unverified"
end

local function officer(s, character, ...)
    R.RequireRole(s, character, "officers")
    local _, id = R.Member(s, character)
    for i = 1, select("#", ...) do
        Check(id ~= select(i, ...), "An uninvolved officer on a different account must check this record")
    end
    return id
end

local function noActivity(s)
    for _, run in pairs(s.runs) do
        Check(not s.week or run.week ~= s.week.start or not next(run.bosses),
            "Change the ruleset before this week's first confirmed boss; finish this week under its existing rules")
    end
end

local function optionsChange(s, e)
    R.Idle(s)
    R.RequireRole(s,e.actor,"leader")
    Check(addon.Policy.Active(s), "Switch to new rules before choosing a method")
    Text(e.data.reason,"Approved guild rule change")
    noActivity(s)
    for id,a in pairs(s.accounts) do
        Check(not addon.Policy.Pending(s,id), "Settle pending earnings before changing guild rules")
        for _,credit in pairs(a.credits) do
            Check(not next(credit.bosses), "Change guild rules before this week's first confirmed boss credit")
        end
    end
end

function S.ConfigurationBlock(s, actor)
    local ok,reason = pcall(optionsChange,s,{actor=actor,data={reason="Guild settings availability"}})
    return not ok and tostring(reason) or nil
end

function S.handlers.lootmode(s,e,d)
    optionsChange(s,e)
    configure(s,e,d.method,d.options)
end

function S.handlers.lootsetting(s,e,d)
    optionsChange(s,e)
    Check(S.Options(s), "Choose a loot method before customizing guild rules")
    configure(s,e,s.config.profile.mode,d.options)
end

function S.handlers.ruleset(s, e, d)
    R.Idle(s); R.RequireRole(s, e.actor, "leader")
    Check(addon.Policy.Active(s), "Switch to new rules (Settings > Guild rules) before selecting a ruleset")
    Check(S.NAMES[d.profile], "Choose capped, auction or pwb")
    Check(d.method == nil or d.profile == "pwb" and S.METHODS[d.method],
        "Loot method is council or bids, and only for the pwb profile (use - otherwise)")
    Integer(d.allowance, "First-raid allowance (0 disables it)", 0)
    Check(d.allowance <= 1000, "First-raid allowance must be at most 1000 DKP")
    Text(d.reason, "Approved ruleset change")
    Check(d.runPolicy == nil or d.runPolicy == "current-v1", "Unsupported run policy; update the addon")
    noActivity(s)
    for id, a in pairs(s.accounts) do
        Check(not addon.Policy.Pending(s, id), "Settle pending DKP (People > select the player > Actions) before changing the ruleset")
        if d.profile == "pwb" then
            Check(R.Balance(a) >= 0, "Reconcile negative balances before selecting the rules that do not allow negative DKP")
        elseif S.PWB(s) then
            local cap = math.min(s.config.cap, R.Status(s, a) == "full" and 280 or 100)
            Check(R.Balance(a) <= cap, "A balance exceeds the capped rules; reconcile it explicitly before switching")
        end
    end
    if d.profile == "pwb" then
        Check(d.price == "full" and d.minimum == 10 and d.window == 30 and d.decay == 20,
            "Council / Silent bids requires full bid, minimum 10, 30 seconds and 20% decay; choose custom Blind auction for other values")
    end
    addon.Auction.handlers.lootrules(s, e, {
        method = d.profile == "capped" and "capped" or "auction",
        price = d.price, minimum = d.minimum, window = d.window, decay = d.decay,
        decayPolicy = addon.Auction.DECAY_POLICY, reason = d.reason
    })
    s.config.profile = {name = d.profile, version = d.method and 2 or 1, method = d.method,
        allowance = d.allowance, entry = e.id, time = e.time}
    -- This week's runs have no boss yet (noActivity), so they start under the new rules. Changes recorded
    -- before the marker replay as recorded: their runs kept the rules they started under.
    if d.runPolicy and s.week then
        for _, run in pairs(s.runs) do
            if run.week == s.week.start then run.profile, run.allowance = d.profile, d.allowance end
        end
    end
    e.result = addon.Copy(s.config.profile)
end

-- Guild Master only, between items. The DKP Rules start with the council and move to silent bids.
function S.handlers.lootmethod(s, e, d)
    R.Idle(s); R.RequireRole(s, e.actor, "leader")
    Check(S.V2(s), "Choose the council or silent-bid rules with a loot method first")
    Check(S.METHODS[d.method], "Loot method must be council or bids")
    local previous = s.config.profile.method
    Check(d.method ~= previous, "That loot method is already active")
    Text(d.reason, "Approved loot-method change")
    s.config.profile.method = d.method
    e.result = {method = d.method, previous = previous, tierDays = S.TierDays(s, e.time)}
end

function S.Describe(s)
    if not s.config then return "Loot system unknown: no guild records on this PC. Check Loot rules on the guild page." end
    local allowance = s.config and s.config.profile and s.config.profile.allowance or 0
    local lines = {"Loot system: " .. S.Label(s) .. "."}
    local options = S.Options(s)
    if options then
        lines[#lines+1] = "Earn "..options.boss.." per boss, "..options.finalBoss.." for the final boss, plus "
            ..options.fullClear.." for a personal full clear. Bench: 0."
        lines[#lines+1] = options.capEnabled and ("Balance caps: Full "..options.fullCap.."; Trial "..options.trialCap..".")
            or "Balance cap: off."
        if S.Profile(s) == "capped" then
            lines[#lines+1] = "Need / Greed prices: weapon "..options.weaponNeed.." / "..options.weaponGreed
                ..", trinket or token "..options.trinketNeed.." / "..options.trinketGreed
                ..", other gear "..options.otherNeed.." / "..options.otherGreed.."."
            lines[#lines+1] = "The five Need groups, debt floors, Greed eligibility and farm-credit rules stay unchanged."
        elseif S.Method(s) == "council" then
            lines[#lines+1] = "Officers choose the recipient and cost, with an independent check. Cost cannot exceed their DKP."
        else
            lines[#lines+1] = "Silent bids: minimum "..options.minimum.." whole DKP; "..options.window
                .." seconds. Highest eligible bid wins and pays its bid. Ties /roll; no bids: guild bank."
        end
        if S.Profile(s) ~= "capped" then
            lines[#lines+1] = options.mainSpecFirst and "Main spec comes before off spec. No debt."
                or "Main and off spec compete together. No debt."
        end
        lines[#lines+1] = options.decayEnabled and ("Weekly decay: "..options.decay.."% of positive DKP, rounded down.")
            or "Weekly decay: off."
        lines[#lines+1] = options.penaltiesEnabled and ("Reviewed penalties: late "..options.latePenalty
            .."; no-show "..options.noShowPenalty..". Discord notice 60+ minutes before excuses both.")
            or "Late / no-show penalties: off."
        lines[#lines+1] = options.consumablesEnabled and ("Reviewed consumables penalty: "..options.consumablesPenalty
            .." per night. Bag checks never deduct DKP automatically.") or "Consumables penalty: off."
        lines[#lines+1] = "Penalties take only positive DKP; existing debt is never increased."
        lines[#lines+1] = options.specialEnabled and (S.Profile(s)=="capped"
            and "Progression allocation: half the Need price, rounded up, with the existing -150 floor."
            or ("Special assignments: progression "..S.AssignmentCost(s,"progression")
                ..", resistance "..options.resistanceCost.."; no debt. Legendaries by officer council."))
            or "Special assignments: off."
        lines[#lines+1] = "Guild changes are recorded before the week's first confirmed boss; selecting a method loads its defaults."
    elseif S.V2(s) then
        local method = S.Method(s)
        lines[#lines + 1] = "The Guild Master can switch between officer council and silent bids between items."
        lines[#lines + 1] = "Earn 2 DKP per boss and 2 for a personal full clear. Bench: 0. No balance cap; balances never go below 0."
        if method == "council" then
            lines[#lines + 1] = "Officer council: players answer main spec, off spec or pass in the popup, raid chat or a whisper. "
                .. "Main spec comes before off spec. Officers set each item's cost in whole DKP, at most the recipient's balance; "
                .. "a second officer checks. Nobody interested: guild bank."
        else
            lines[#lines + 1] = "Silent full-price bids: minimum 10, whole numbers, 30 seconds from the announcement, never above your balance."
            lines[#lines + 1] = "Main-spec bids beat off-spec bids. Tied top bids /roll and the winner pays the tied bid. No bids: guild bank, free."
        end
        lines[#lines + 1] = "20% decay at each confirmed server reset, rounded down; held earnings lose what they would have lost if paid in. "
            .. "Progression 10 at any time, required resistance 0; legendaries by council."
        lines[#lines + 1] = "Reviewed penalties: late 5, consumables 5 per night, no-show 15. Discord notice 60+ minutes before waives late and no-show; "
            .. "consumables need an officer-marked excuse. All deductions stop at 0."
    elseif S.PWB(s) then
        lines[#lines + 1] = "Earn 2 DKP per boss and 2 for a personal full clear. Bench: 0. No balance cap; no debt."
        lines[#lines + 1] = "Silent full-price bids: minimum 10, 30 seconds from the recorded announcement. Main spec first; designated flex only after all eligible main specs pass."
        lines[#lines + 1] = "Bids lock at the deadline, including manual bids. Tied top bids /roll. Unclaimed items go to the guild bank."
        lines[#lines + 1] = "20% decay at each confirmed server reset, rounded down separately; held earnings lose what they would have lost if paid in. "
            .. "Progression 10, required resistance 0; legendary charges must be announced."
        lines[#lines + 1] = "Reviewed penalties: late 5, consumables 5 per night, no-show 15. Late/no-show never stack; all deductions stop at 0."
    else
        lines[#lines + 1] = S.Profile(s) == "auction"
            and "Blind auction allocation with the existing capped membership and earning policy."
            or "Fixed Need/Greed prices with the existing capped membership and earning policy."
    end
    lines[#lines + 1] = allowance > 0
        and ("First raid: " .. allowance .. " DKP once per shared main/alt account at first confirmed participation.")
        or "First-raid allowance: off."
    return table.concat(lines, "\n")
end

local function pwb(s)
    Check(S.RaidTools(s), "This action belongs to the council or silent-bid rules")
end

function S.handlers.raidtier(s, e, d)
    pwb(s); R.Idle(s); R.RequireRole(s, e.actor, "leader")
    noActivity(s)
    Text(d.name, "Unique raid tier name")
    Integer(d.started, "Actual tier start time", 0)
    Check(d.started <= e.time, "Tier start cannot be in the future")
    Text(d.evidence, "Published tier start and declared main specs")
    s.pwbTiers = s.pwbTiers or {}
    Check(not s.pwbTiers[d.name], "Use a new tier name; historical tier dates cannot be changed")
    s.pwbTier = {name = d.name, started = d.started, entry = e.id}
    s.pwbTiers[d.name] = addon.Copy(s.pwbTier)
end

function S.handlers.flex(s, e, d)
    pwb(s); R.Idle(s)
    local _, id = R.Member(s, d.character)
    officer(s, e.actor, id)
    officer(s, d.checker, id, s.characters[e.actor])
    Check(type(d.enabled) == "boolean", "Flex designation must be yes or no")
    Text(d.reason, "Approved flex role and specialization")
    s.flex = s.flex or {}
    s.flex[id] = d.enabled and {character = d.character, spec = s.specs[d.character], entry = e.id} or nil
end

function S.handlers.raidnight(s, e, d)
    pwb(s); R.Idle(s); R.RequireRole(s, e.actor, "raidleaders"); R.ActiveWeek(s, e.time)
    Text(d.id, "Unique raid-night ID")
    Integer(d.scheduled, "Scheduled raid start", s.week.start)
    Check(d.scheduled < s.week.finish, "The scheduled raid must belong to this reset week")
    Check(type(d.expected) == "table" and #d.expected > 0, "Reviewed expected raid roster required")
    Text(d.evidence, "Published start and expected roster")
    s.raidNights = s.raidNights or {}
    Check(not s.raidNights[d.id], "Raid-night ID already exists")
    local expected = {}
    for _, character in ipairs(d.expected) do
        local _, id = R.Member(s, character)
        Check(not expected[id], "List each shared account once in the expected roster")
        expected[id] = character
    end
    s.raidNights[d.id] = {scheduled = d.scheduled, week = s.week.start, expected = expected,
        present = {}, penalties = {}, entry = e.id}
end

function S.handlers.nightend(s, e, d)
    pwb(s); R.Idle(s); R.RequireRole(s, e.actor, "raidleaders")
    officer(s, d.checker, s.characters[e.actor])
    local night = s.raidNights and s.raidNights[d.night]
    Check(night and not night.finished and e.time >= night.scheduled, "Choose an unfinished raid night after its scheduled start")
    Text(d.evidence, "Reviewed participation and end of raid night")
    if d.attendance == nil then
        night.finished = e.time
        return
    end
    Check(d.attendance == "reviewed-v1", "Unsupported raid-night attendance record; update the addon")
    Check(type(d.present) == "table", "Reviewed raid-night attendance list required (use - if nobody attended)")
    local present = {}
    for _, character in ipairs(d.present) do
        local _, id = R.Member(s, character)
        Check(not present[id], "List each shared account once in the attendance record")
        present[id] = true
    end
    for id in pairs(night.present) do
        Check(present[id], "Include every player already confirmed present at a credited boss")
    end
    night.present, night.finished = present, e.time
end

function S.handlers.raidpenalty(s, e, d)
    pwb(s); R.Idle(s)
    Check(d.penaltyPolicy == nil or d.penaltyPolicy == "settled-v1", "Unsupported penalty policy; update the addon")
    local a, id = R.Member(s, d.character)
    officer(s, e.actor, id)
    officer(s, d.checker, id, s.characters[e.actor])
    local night = s.raidNights and s.raidNights[d.night]
    local expected = night and night.expected[id]
    local attended = night and night.present[id]
    Check(night and night.finished and (expected or attended),
        "Finish the reviewed raid night and select an expected participant or recorded attendee")
    local amount = ({late = 5, consumables = 5, noshow = 15})[d.offence]
    Check(amount, "Offence must be late, consumables or noshow")
    local options = S.Options(s)
    if options then
        Check(d.offence == "consumables" and options.consumablesEnabled
            or d.offence ~= "consumables" and options.penaltiesEnabled, "This penalty is disabled in Guild rules")
        amount = options[({late="latePenalty",consumables="consumablesPenalty",noshow="noShowPenalty"})[d.offence]]
    end
    Integer(d.minutes, "Unannounced lateness in minutes", 0)
    Integer(d.notified, "Discord notice timestamp (0 for none)", 0)
    Check(d.notified <= e.time, "Notice time cannot be in the future")
    Check(type(d.excused) == "boolean", "Record whether officers excused this incident")
    Text(d.evidence, "Reviewed evidence, notice and emergency decision; no inferred readiness failures")
    if d.offence == "late" then
        Check(d.minutes >= 15 and night.present[id], "Late penalty requires 15+ minutes and confirmed participation")
    elseif d.offence == "noshow" then
        Check(not night.present[id], "A participant cannot receive a no-show penalty")
    else
        Check(night.present[id], "Consumable penalty requires confirmed participation and reviewed evidence")
    end
    local penalties = night.penalties[id] or {}
    Check(not penalties[d.offence], "This offence was already reviewed for this account and raid night")
    Check(d.offence == "consumables" or not penalties.late and not penalties.noshow,
        "Late and no-show penalties cannot stack for one raid night")
    local notice = (S.V2(s) or options) and 3600 or 1800
    local notified = d.notified > 0 and d.notified <= night.scheduled - notice
    local waived = d.excused or d.offence ~= "consumables" and notified
    -- Held earnings are not in the balance yet, so the zero floor would cut the charge short.
    if d.penaltyPolicy and not waived then addon.Policy.Settled(s, id) end
    local available = options and math.max(0,R.Balance(a)) or R.Balance(a)
    local charged = waived and 0 or math.min(available, amount)
    addon.Models.PointInfo.Attach(a.points):AddSpent(charged)
    penalties[d.offence] = e.id
    night.penalties[id] = penalties
    e.result = {account = id, night = d.night, offence = d.offence, nominal = amount,
        charged = charged, waived = waived, balance = R.Balance(a)}
end

function S.handlers.assignment(s, e, d)
    pwb(s); R.Idle(s)
    local _, id = R.Member(s, d.character)
    officer(s, e.actor, id)
    officer(s, d.checker, id, s.characters[e.actor])
    Check(s.pwbTier, "Record the raid tier before special assignments")
    Integer(d.item, "Item ID", 1)
    Integer(d.cost, "Preannounced DKP charge", 0)
    Integer(d.expires, "Assignment expiry", e.time + 1)
    local options = S.Options(s)
    Check(S.Specials(s), "Special assignments are disabled here; DKP Cap uses its progression plan")
    local v2 = S.V2(s) or options ~= nil
    Check(v2 and d.ongoing == nil or type(d.ongoing) == "boolean",
        "State whether this is an ongoing progression requirement")
    Check(d.kind == "progression" or d.kind == "resistance" or d.kind == "legendary",
        "Choose progression, resistance or legendary")
    Text(d.reason, "Published encounter requirement, recipient, charge and council reasoning")
    if d.kind == "progression" then
        local cost = S.AssignmentCost(s,"progression")
        Check(d.cost == cost, "Progression-critical assignments cost " .. cost .. " DKP")
        -- The DKP Rules let officers assign key progression items at any time in the tier.
        if not v2 then
            Check(e.time < s.pwbTier.started + 14 * DAY,
                "An ongoing progression exception must be announced during the first 14 days")
            Check(d.ongoing or d.expires <= s.pwbTier.started + 14 * DAY,
                "After day 14, only a preannounced ongoing progression requirement remains valid")
        end
    elseif d.kind == "resistance" then
        local cost = S.AssignmentCost(s,"resistance")
        Check(d.cost == cost, "Required resistance gear costs " .. cost .. " DKP")
    end
    s.assignments = s.assignments or {}
    s.assignments[e.id] = {item = d.item, character = d.character, account = id, kind = d.kind,
        cost = d.cost, expires = d.expires, ongoing = d.ongoing, tier = s.pwbTier.name,
        actor = e.actor, checker = d.checker, reason = d.reason, time = e.time, entry = e.id}
    e.result = addon.Copy(s.assignments[e.id])
end

function S.handlers.specialaward(s, e, d)
    pwb(s); R.RequireRole(s, e.actor, "lootmasters"); R.ActiveWeek(s, e.time)
    Check(S.Specials(s), "Special assignments are disabled in Guild rules")
    local loot = s.loot
    local plan = s.assignments and s.assignments[d.assignment]
    Check(loot and loot.stage == "collect" and plan and not plan.used,
        "Open the item and select its unused, preannounced assignment before bidding")
    Check(plan.item == loot.item and s.pwbTier and plan.tier == s.pwbTier.name
        and plan.time <= e.time and e.time < plan.expires, "Assignment item, tier or expiry does not match")
    local currentCost=S.AssignmentCost(s,plan.kind)
    Check(not S.Options(s) or currentCost==nil or plan.cost==currentCost,
        "Guild assignment cost changed; cancel the item and announce a new checked assignment")
    local a, id = R.Member(s, plan.character)
    officer(s, e.actor, id)
    officer(s, d.checker, id, s.characters[e.actor])
    addon.Policy.RequirePaid(s, id, loot.run)
    Check(R.Balance(a) >= plan.cost, "Special assignment cannot make the recipient's DKP negative")
    Integer(d.tradeUntil, "Actual trade expiry (0 if not tradable)", 0)
    Check(d.tradeUntil == 0 or d.tradeUntil >= e.time, "Trade expiry must be current/future")
    Text(d.evidence, "Actual handover and independent council/eligibility verification")
    local receipt = addon.Copy(d)
    receipt.approval = plan.checker
    loot.need, loot.greed = plan.cost, plan.cost
    R.AwardRecord(s, e, receipt, id, plan.kind, plan.cost, false, loot)
    s.awards[e.id].assignment = d.assignment
    e.result = addon.Copy(s.awards[e.id])
    e.result.character = plan.character
    plan.used = e.id
    s.loot = nil
end

function S.FlexOpen(loot)
    for id in pairs(loot.auction.eligibleMS or {}) do
        if not (loot.bidPasses and loot.bidPasses[id]) then return false end
    end
    return true
end

function S.BidEligible(s, loot, character, spec)
    local a, id = R.Member(s, character)
    addon.Policy.RequirePaid(s, id, loot.run)
    Check(type(s.specs[character]) == "string" and s.specs[character] ~= "", "Declare the raiding specialization first")
    if loot.auction.version == 2 then
        -- DKP Rules: anyone may bid main or off spec; main-spec bids win over off-spec bids.
        Check(spec == "ms" or spec == "os", "Choose main spec or off spec")
        return a, id
    end
    if spec == "ms" then
        Check(loot.auction.eligibleMS[id] == character
            and loot.auction.eligibleMSSpec
            and loot.auction.eligibleMSSpec[id] == s.specs[character],
            "This exact character and specialization were not reviewed as an eligible main-spec upgrade")
    else
        local flex = s.flex and s.flex[id]
        Check(flex and flex.character == character and flex.spec == s.specs[character],
            "Off-spec bidding is limited to the approved designated flex character/spec")
        Check(S.FlexOpen(loot), "Flex bidding waits until every eligible main-spec player explicitly passes")
    end
    return a, id
end

function S.handlers.bidreceipt(s, e, d)
    pwb(s); R.RequireRole(s, e.actor, "lootmasters"); R.ActiveWeek(s, e.time)
    local loot = s.loot
    Check(loot and loot.auction and loot.stage == "bidding" and e.time < loot.deadline,
        "The bidding deadline is fixed; bids and passes cannot change after it")
    Check(addon.Auction.SOURCES[d.source], "Unknown bid source")
    local a, id = R.Member(s, d.character)
    Check(d.spec == "ms" or d.spec == "os" or d.spec == "pass", "Choose main spec, off spec or pass")
    loot.bidBook, loot.bidPasses = loot.bidBook or {}, loot.bidPasses or {}
    if d.spec == "pass" then
        local flex = s.flex and s.flex[id]
        Check(loot.auction.version == 2 or loot.auction.eligibleMS[id] == d.character
            or flex and flex.character == d.character,
            "Only the reviewed main-spec character or designated flex character can pass")
        loot.bidBook[id], loot.bidPasses[id] = nil, true
    else
        S.BidEligible(s, loot, d.character, d.spec)
        Integer(d.amount, "Whole-number bid", loot.auction.minimum)
        Check(d.amount <= R.Balance(a), "The bid exceeds this account's balance")
        loot.bidBook[id] = {character = d.character, amount = d.amount, spec = d.spec,
            source = d.source, order = e.id, received = e.time}
        loot.bidPasses[id] = nil
    end
end

function S.handlers.confirmbids(s, e, d)
    pwb(s)
    local loot = s.loot
    Check(loot and loot.auction and loot.stage == "bidding", "Open bidding first")
    local bids = {}
    for _, bid in pairs(loot.bidBook) do bids[#bids + 1] = addon.Copy(bid) end
    table.sort(bids, function(a, b) return a.order < b.order end)
    addon.Auction.handlers.bids(s, e, {bids = bids, checker = d.checker, evidence = d.evidence})
end

local function councilItem(s, e)
    Check(S.V2(s), "The officer council belongs to the PwB Loot: Council / Silent bids")
    R.RequireRole(s, e.actor, "lootmasters"); R.ActiveWeek(s, e.time)
    local loot = s.loot
    Check(loot and loot.council and loot.stage == "collect", "Open an officer-council item first")
    return loot
end

-- Players answer main spec, off spec or pass; answers may change until the item is awarded or banked.
-- Any balance may answer: the officers set the cost when they award.
function S.handlers.councilanswer(s, e, d)
    local loot = councilItem(s, e)
    Check(S.COUNCIL_SOURCES[d.source], "Answer source must be popup, raid, whisper or manual")
    Check(d.answer == "ms" or d.answer == "os" or d.answer == "pass",
        "Answer main spec (ms), off spec (os) or pass")
    local _, id = R.Member(s, d.character)
    if d.answer ~= "pass" then addon.Policy.RequirePaid(s, id, loot.run) end
    loot.council.answers[id] = {character = d.character, answer = d.answer, source = d.source,
        order = e.id, received = e.time}
end

-- The earliest main-spec answer still standing, if any; off-spec answers wait for it.
function S.CouncilMainSpec(loot)
    if loot and loot.council and loot.council.mainSpecFirst == false then return end
    local first
    for _, answer in pairs(loot and loot.council and loot.council.answers or {}) do
        if answer.answer == "ms" and (not first or answer.order < first.order) then first = answer end
    end
    return first
end

-- One officer decides and sets the cost; a second officer checks. Main spec comes before off spec,
-- and the cost never takes the recipient below 0.
function S.handlers.councilaward(s, e, d)
    local loot = councilItem(s, e)
    local a, id = R.Member(s, d.character)
    officer(s, e.actor, id)
    officer(s, d.checker, id, s.characters[e.actor])
    local answer = loot.council.answers[id]
    Check(answer and answer.character == d.character and answer.answer ~= "pass",
        "The council can only award to the exact character who answered main or off spec")
    local mainSpec = answer.answer == "os" and S.CouncilMainSpec(loot)
    Check(not mainSpec, mainSpec and (mainSpec.character
        .. " answered main spec; off spec can win only when nobody answered main spec"))
    addon.Policy.RequirePaid(s, id, loot.run)
    Integer(d.cost, "Council cost in whole DKP", 0)
    local balance = R.Balance(a)
    Check(d.cost <= balance, "The cost is more than " .. d.character .. " has; lower it to at most "
        .. math.max(0, balance) .. " DKP")
    Integer(d.tradeUntil, "Actual trade expiry (0 if not tradable)", 0)
    Check(d.tradeUntil == 0 or d.tradeUntil >= e.time, "Trade expiry must be current/future")
    Text(d.reason, "Council decision and reasoning")
    Text(d.evidence, "Actual handover")
    loot.need, loot.greed = d.cost, d.cost
    R.AwardRecord(s, e, addon.Copy(d), id, "council", d.cost, false, loot)
    s.awards[e.id].council = {answer = answer.answer, reason = d.reason}
    e.result = addon.Copy(s.awards[e.id])
    e.result.character = d.character
    s.loot = nil
end

function S.CouncilInterest(loot)
    for _, answer in pairs(loot and loot.council and loot.council.answers or {}) do
        if answer.answer ~= "pass" then return true end
    end
    return false
end

local cappedOnly = {cap=true, farm=true, tier=true, classify=true, rotlist=true, lock=true,
    matrix=true, amend=true, plan=true, lateplan=true, progression=true, reassign=true,
    misclaim=true, penaltyappeal=true, appealfile=true, lootrules=true,
    improper=true, tradeaward=true, disenchant=true}
local councilBlocked = {claim=true, offer=true, start=true, roll=true, rollrepair=true, pass=true,
    close=true, award=true, bidopen=true, bidreceipt=true, confirmbids=true, bids=true}

function S.Schemas(s, schemas)
    if addon.Policy.Active(s) then
        schemas.lootmode = "method:text reason:text"
        schemas.lootsetting = "key:text value:text reason:text"
        schemas.ruleset = "profile:text price:text minimum:number window:number decay:number allowance:number reason:text method:tail"
        if s.config.profile then schemas.lootrules = nil end
    end
    if addon.Auction.Active(s) then
        for _, name in ipairs({"claim", "offer", "start", "plan", "lateplan", "progression"}) do schemas[name] = nil end
    else
        schemas.bidopen, schemas.bids = nil, nil
    end
    if S.PWB(s) then
        for name in pairs(cappedOnly) do schemas[name] = nil end
        schemas.raidtier = "name:text started:number evidence:text"
        schemas.flex = "character:text enabled:boolean checker:text reason:text"
        schemas.raidnight = "id:text scheduled:number expected:list evidence:text"
        schemas.nightend = "night:text present:list checker:text evidence:text"
        schemas.raidpenalty = "night:text character:text offence:text minutes:number notified:number excused:boolean checker:text evidence:text"
        schemas.assignment = "item:number kind:text character:text cost:number ongoing:boolean expires:number checker:text reason:text"
        schemas.specialaward = "assignment:number tradeUntil:number checker:text evidence:text"
        schemas.bidopen = "eligible:list evidence:text"
        schemas.confirmbids = "checker:text evidence:text"
        schemas.bids = nil
        schemas.cancel = "reason:text checker:optional"
        schemas.run = schemas.run .. " night:text"
        schemas.adjust = schemas.adjust .. " checker:text"
        schemas.creditrepair = schemas.creditrepair .. " checker:text"
        schemas.open = schemas.open:gsub(" price:%w+", ""):gsub(" major:%w+", "")
        schemas.opendrop = schemas.opendrop:gsub(" price:%w+", ""):gsub(" major:%w+", "")
    end
    if S.V2(s) then
        schemas.lootmethod = "method:text reason:text"
        schemas.assignment = "item:number kind:text character:text cost:number expires:number checker:text reason:text"
        schemas.bidopen = "evidence:text"
        if S.Method(s) == "council" then
            schemas.bidopen, schemas.confirmbids = nil, nil
            schemas.councilanswer = "character:text answer:text source:text"
            schemas.councilaward = "character:text cost:number tradeUntil:number checker:text reason:text evidence:text"
        end
    end
    local options = S.Options(s)
    if options then
        schemas.ruleset,schemas.lootmethod,schemas.cap,schemas.flex = nil,nil,nil,nil
        if not S.PWB(s) then
            schemas.raidnight = "id:text scheduled:number expected:list evidence:text"
            schemas.nightend = "night:text present:list checker:text evidence:text"
            schemas.raidpenalty = "night:text character:text offence:text minutes:number notified:number excused:boolean checker:text evidence:text"
            if S.UsesNights(s) then schemas.run = schemas.run .. " night:text" end
        end
        if S.Specials(s) then
            schemas.assignment = "item:number kind:text character:text cost:number expires:number checker:text reason:text"
            schemas.specialaward = "assignment:number tradeUntil:number checker:text evidence:text"
        else
            schemas.assignment,schemas.specialaward = nil,nil
        end
        if not options.specialEnabled then schemas.plan,schemas.lateplan,schemas.progression = nil,nil,nil end
        if not options.penaltiesEnabled and not options.consumablesEnabled then schemas.raidpenalty = nil end
    end
    return schemas
end

function S.Before(s, e)
    Check(not (s.config and s.config.profile and e.kind=="lootrules"), "Use Choose ruleset to update a named policy profile")
    local options = S.Options(s)
    if options then
        Check(e.kind ~= "cap", "Change balance caps in Guild rules")
        Check(e.kind ~= "ruleset" and e.kind ~= "lootmethod", "Choose Loot Council, DKP Cap or DKP Bid in Guild rules")
        if e.kind == "plan" or e.kind == "lateplan" or e.kind == "progression" then
            Check(options.specialEnabled, "Special assignments are disabled in Guild rules")
        end
        if not S.PWB(s) and S.UsesNights(s) then
            local run = e.kind == "boss" and s.runs[e.data.run]
            local night = s.raidNights and s.raidNights[run and run.night or e.data.night]
            if e.kind == "run" or e.kind == "boss" then
                Check(night and not night.finished and night.week == (run and run.week or s.week.start),
                    "Select an open reviewed raid night while penalties are enabled")
            end
        end
    end
    if not S.PWB(s) then return end
    Check(not cappedOnly[e.kind], "This action belongs to the capped policy; use the active council or bidding controls")
    local d = e.data
    local council = s.loot and s.loot.council
    if council and councilBlocked[e.kind] then
        Check(false, "This item is decided by the officer council; record answers and use Council award")
    end
    if e.kind == "run" then
        Check(s.pwbTier, "Record the raid tier and declared specs before starting a PwB raid")
        local night = s.raidNights and s.raidNights[d.night]
        Check(night and not night.finished and night.week == s.week.start, "Select an open raid night in this reset week")
    elseif e.kind == "boss" then
        local run = s.runs[d.run]
        local night = run and s.raidNights and s.raidNights[run.night]
        Check(run and run.profile == "pwb" and night and not night.finished, "Record participation in an open PwB raid night")
    elseif e.kind == "spec" then
        officer(s, d.approver, s.characters[d.character])
    elseif e.kind == "bank" then
        if council then
            Check(s.loot.stage == "collect" and not S.CouncilInterest(s.loot),
                "Players asked for this item; the council awards it or cancels with a checker")
        else
            Check(s.loot and s.loot.stage == "disenchant", "Finish the fixed bidding window before banking unclaimed loot")
        end
        Check(d.method == "bank", "Unclaimed standard items go to the guild bank")
    elseif e.kind == "adjust" or e.kind == "creditrepair" then
        local _, id = R.Account(s, d.character)
        officer(s, d.checker, id, s.characters[e.actor])
    elseif e.kind == "repair" then
        Check(d.need == false, "These corrections never set weekly Need")
    elseif e.kind == "cancel" and s.loot and (s.loot.auction and s.loot.stage ~= "collect"
            or council and next(council.answers) ~= nil) then
        officer(s, d.checker, s.characters[e.actor])
    end
end

function S.After(s, e)
    if e.kind == "setup" and e.data.rulesPolicy then
        s.config.ruleset,s.config.sourceOfTruth = addon.Policy.version,"approved-github-ledger"
        s.penalties,s.pendingCredits,s.weeks = {},{},{}
        configure(s,e,"council",e.data.options)
    elseif e.kind == "run" then
        local run = s.runs[e.data.id]
        run.profile = S.Profile(s)
        run.allowance = s.config and s.config.profile and s.config.profile.allowance or 0
        run.night = e.data.night
        run.guildOptions = addon.Copy(S.Options(s))
    elseif e.kind == "boss" then
        local run = s.runs[e.data.run]
        local night = run and s.raidNights and s.raidNights[run.night]
        for _, character in ipairs(e.data.present) do
            local a, id = R.Account(s, character)
            a.firstRaidEntry = a.firstRaidEntry or e.id
            if night then night.present[id] = true end
        end
    end
    if S.PWB(s) then
        for _, a in pairs(s.accounts) do
            Check(R.Balance(a) >= 0, "These balances cannot go below 0; record a reviewed zero-floor correction")
        end
    end
end

addon.Rulesets = S
