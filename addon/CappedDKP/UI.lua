-- SPDX-License-Identifier: Apache-2.0
local addonName, addon = ...
local ledger, panel, output, input, statusText, form, network, overview, distribution, history, records, raidStart, settings, roster, rollCapture
local standings, followUp, raidHelper, timeline, syncNetwork, weekPicker, groupTest, raidCheck, lootCapture
local canWrite, disabledReason, clientStatus
local lastTimerText
local titleText, practicePanel, showPractice
local pendingEncounters = {}
local toggleMinimapButton,setMinimapVisible
local refreshHome, homeSignature, lastHomeSignature
local refreshPresentation,refreshSupport

local lastError

local function report(message)
    if message:sub(1, 5) == "ERROR" then lastError = message end
    if DEFAULT_CHAT_FRAME then DEFAULT_CHAT_FRAME:AddMessage("PwB Loot: " .. message)
    else error("PwB Loot: " .. message, 0) end
end

local function syncPendingEncounters()
    if not ledger then pendingEncounters = {}; return end
    local clockOK, now = pcall(addon.Client.Clock)
    pendingEncounters = addon.EncounterReview.List(ledger.state, clockOK and now or nil, ledger.practice)
end

-- The kill Confirm boss offers and encounterconfirm records: the oldest captured kill of the recorded week whose boss
-- is not credited yet and whose raid has a run this week.
local function nextConfirmable(s)
    if not (s and s.week) then return nil end
    for _, candidate in ipairs(pendingEncounters) do
        if addon.EncounterReview.InWeek(s, candidate) and not addon.EncounterReview.Credited(s, candidate) then
            for _, runState in pairs(s.runs or {}) do
                if runState.week == s.week.start and runState.raid == candidate.raid then return candidate end
            end
        end
    end
end

local outputLabel,outputScroll,outputHint,commandButton,outputCopy
local lastOutput
local OUTPUT_KINDS = {
    report = "readable report",
    tsv = "table, tab-separated (paste into a spreadsheet)",
    csv = "CSV data - machine-readable, paste into a spreadsheet or tool",
    json = "JSON data - machine-readable, not meant for reading",
}

local function outputKind(command)
    local name, format = command:match("^(%a+)|?(%a*)$")
    if (name == "export" or name == "characters") and format == "" then return "tsv" end
    local last = command:match("|(%a+)$")
    if (name == "export" or name == "characters" or command:match("^handoff|")) and OUTPUT_KINDS[last] and last ~= "report" then
        return last
    end
    return "report"
end

-- Copy help only matters for exported data, or while typing commands in debug mode.
local function updateFooter()
    if not (outputLabel and outputCopy and outputHint and outputScroll) then return end
    local debug = addon.Preferences.DebugEnabled()
    local copyable = debug or (lastOutput ~= nil and lastOutput.kind ~= nil and lastOutput.kind ~= "report")
    for _, part in ipairs({outputLabel, outputCopy, outputHint}) do
        if copyable then part:Show() else part:Hide() end
    end
    outputHint:SetText(debug and "Type a command and press Enter. To copy, press Select all, then Ctrl+C."
        or "Select all, then Ctrl+C to copy.")
    outputHint:ClearAllPoints(); outputHint:SetPoint("BOTTOMLEFT", 25, debug and 78 or 24)
    outputHint:SetWidth(670); outputHint:SetJustifyH("LEFT")
    outputScroll:SetPoint("BOTTOMRIGHT", -40, debug and 98 or copyable and 85 or 24)
end

local function display(message, kind, brief)
    lastOutput={message=message,kind=kind,brief=brief}
    if output then
        output:SetText(not addon.Preferences.DebugEnabled() and brief or message)
        output:SetCursorPosition(0)
    end
    if outputLabel then outputLabel:SetText("Showing: " .. OUTPUT_KINDS[kind or "report"] .. ".") end
    updateFooter()
end

local function resetContext()
    if network then network:Stop() end
    if groupTest then groupTest:Context() end
    if ledger and ledger.chatClaims then ledger.chatClaims:Reset() end
    if ledger and ledger.auctionBids then ledger.auctionBids:Reset() end
    if ledger and ledger.councilAnswers then ledger.councilAnswers:Reset() end
    if lootCapture then lootCapture:Reset() end
    for _, window in pairs({overview=overview,distribution=distribution,history=history,records=records,standings=standings,
        raidStart=raidStart,settings=settings,roster=roster,raidHelper=raidHelper,timeline=timeline,raidCheck=raidCheck}) do
        window:ResetContext()
    end
    addon.HideMajorWindows()
    if form then form:Hide() end
    if weekPicker then weekPicker:Hide() end
    if input then input:SetText("") end
end

local function run(command)
    syncPendingEncounters()
    if command == "encounters" then
        if #pendingEncounters == 0 then display("No unconfirmed known ENCOUNTER_END events. Manual /cdkp boss remains available."); return end
        local lines = {"Successful kill candidates; no DKP is credited until an officer reviews attendance."
            .. " Captured group names are a proposal, not proof of who was present."}
        for index, candidate in ipairs(pendingEncounters) do
            lines[#lines+1] = table.concat({index, candidate.name, candidate.raidName,
                "boss "..candidate.boss, "detected "..candidate.killed,
                candidate.groupComplete and ("captured "..#(candidate.group or {}).." names")
                    or ("group read incomplete: "..tostring(candidate.groupIssue or "review manually"))}, " | ")
                ..(addon.EncounterReview.Credited(ledger.state, candidate)
                    and " | already credited this week; nothing to confirm" or "")
            if candidate.members and #candidate.members > 0 then
                lines[#lines+1] = "  Observed at kill (review and correct):"
                for _, member in ipairs(candidate.members) do
                    local state = member.connected == false and "disconnected"
                        or member.possibleBench == true and "possible bench (different map)"
                        or member.connected == true and member.possibleBench == false and "same map"
                        or "location unknown"
                    lines[#lines+1] = "    "..member.character.." - "..state
                end
            elseif candidate.group and #candidate.group > 0 then
                lines[#lines+1] = "  Observed names (review and correct): "..table.concat(candidate.group,", ")
            end
        end
        display(table.concat(lines,"\n")); return
    elseif command:sub(1,17) == "encounterconfirm|" then
        local ok, message = pcall(function()
        addon.Check(ledger and canWrite, "The game checks must pass before a boss can be confirmed")
        addon.Check(addon.Policy.Active(ledger.state),
            "Automatic encounter confirmation requires the adopted guild rules; use manual boss entry under the legacy policy")
        local fields = {}
        for value in (command.."|"):gmatch("(.-)|") do fields[#fields+1]=value end
        addon.Check(#fields==5,"Use encounterconfirm|RUN_ID|PRESENT_CHARACTER_LIST|EVIDENCE|SECOND_OFFICER")
        local candidate=nextConfirmable(ledger.state)
        addon.Check(candidate,"No successful known encounter is waiting for confirmation")
        local runState=ledger.state.runs[fields[2]]
        addon.Check(runState and runState.raid==candidate.raid,
            "Candidate does not match that run; use manual boss entry if this is a legitimate mapping")
        local present={}
        for value in (fields[3]..","):gmatch("(.-),") do
            local character=value:match("^%s*(.-)%s*$")
            if character~="" then present[#present+1]=character end
        end
        addon.Check(#present>0,"Enter the actual active in-instance group roster at the kill")
        local evidence=fields[4].."; confirmed ENCOUNTER_END "..candidate.name
        local entry=ledger:Execute("boss",{run=fields[2],boss=candidate.boss,present=present,
            evidence=evidence,killed=candidate.killed,encounterName=candidate.name,
            encounterID=candidate.id,encounterKilled=candidate.killed,
            detectedPresent=addon.Copy(candidate.group or {}),
            detectedPresentComplete=candidate.groupComplete == true,
            detectedPresentIssue=candidate.groupIssue,
            checker=fields[5] ~= "" and fields[5] or nil})
        addon.EncounterReview.Remove(candidate)
        syncPendingEncounters()
        return "Officer-confirmed encounter; DKP recorded at entry "..entry..".\n"
            ..addon.Console.State(ledger,ledger.clock())
        end)
        if not ok then report("ERROR: "..tostring(message)); display("ERROR: "..tostring(message)); return false end
        display(message)
        return true
    end
    if command=="testmode" or command:sub(1,9)=="testmode|" or command=="testreport" then
        -- A group test ends through its own steps, so the host can tell everyone and the test sync stops cleanly.
        if groupTest and groupTest:Active() and command:sub(1,9)=="testmode|" then
            local ok,reason=pcall(function()
                addon.Check(command=="testmode|off","End or leave the group test first, then choose a practice scenario")
                if practicePanel then practicePanel:Hide() end
                groupTest:Stop()
            end)
            if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
            return ok
        end
        local ok,reason=pcall(function()
            addon.Check(ledger,"Practice needs a readable local ledger; live data is preserved")
            if command=="testreport" then
                display(addon.Practice.Report(ledger).."\n\n"..addon.Console.State(ledger,ledger.clock()))
                return
            end
            local scenario
            if command~="testmode" then scenario=command:sub(10) end
            if scenario=="off" then
                addon.Check(ledger.practice,"Practice mode is not active")
                if syncNetwork then pcall(syncNetwork.ExitTest,syncNetwork) end
                resetContext()
                addon.Practice.Exit(ledger)
                if practicePanel then practicePanel:Hide() end
                display("Test mode ended. The practice data is gone and your real DKP records are back.\n"
                    .."Networking and capture remain off; enable them explicitly when appropriate.\n\n"
                    ..addon.Console.State(ledger,ledger.clock()))
                return
            end
            addon.Check(canWrite,"Test mode can't start while the game checks fail; see Diagnostics")
            if not ledger.practice or scenario then
                addon.Check(scenario~="group","Start a group test with its own buttons (grouptest|tie or grouptest|clear)")
                addon.Practice.CheckEntry(ledger)
                -- Build/validate before disconnecting a live session or closing its windows.
                local candidate=addon.Practice.Build(scenario or "need",addon.Client.Clock)
                addon.Practice.Enter(ledger,candidate)
                resetContext()
                report("TEST MODE: a made-up raid that is never saved. Popups, sync and loot capture are off.")
            end
            display(addon.Practice.Report(ledger))
            showPractice()
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="grouptest" or command:sub(1,10)=="grouptest|" then
        local ok,reason=pcall(function()
            addon.Check(groupTest,"Group test needs a readable local ledger and character identity")
            -- The Practice window runs inside a fictional scenario; starting a group test discards it first, as
            -- choosing another scenario would.
            if (command=="grouptest|tie" or command=="grouptest|clear") and ledger and addon.Practice.Offline(ledger) then
                addon.Check(canWrite,"Test mode can't start while the game checks fail; see Diagnostics")
                if syncNetwork then pcall(syncNetwork.ExitTest,syncNetwork) end
                resetContext()
                addon.Practice.Exit(ledger)
                if practicePanel then practicePanel:Hide() end
                report("Practice scenario discarded to start the group test.")
            end
            return groupTest:Command(command)
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="raidstart" or command=="acceptance" then
        local ok,reason=pcall(function()
            addon.Check(raidStart,"Raid-start window unavailable")
            raidStart:Show(command=="acceptance" and 4 or 1)
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="overview" or command=="distribution" then
        local ok,reason=pcall(function()
            local window=command=="overview" and overview or distribution
            addon.Check(window,"Window unavailable; see Diagnostics")
            window:Show()
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="attention" or command=="checkup" or command=="postraid" then
        local ok,reason=pcall(function()
            addon.Check(followUp,"Follow-up views unavailable")
            followUp:Show(command)
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="raidhelper" or command=="timeline" then
        local ok,reason=pcall(function()
            addon.Check(records,"Records unavailable; see Support")
            records:Show(command=="raidhelper" and "reconciliation" or "timeline")
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="history" or command=="standings" then
        local ok,reason=pcall(function()
            local window=command=="history" and records or standings
            addon.Check(window,"Read-only window unavailable")
            if command=="history" then window:Show("journal") else window:Show() end
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="raidcheck" or command=="raidcheck|list" then
        local ok,reason=pcall(function()
            addon.Check(raidCheck,"Raid check window unavailable")
            raidCheck:Show()
            if command=="raidcheck|list" then raidCheck:ShowEditor() end
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command=="settings" or command=="settings|guild" or command=="roster" or command=="roster|roles"
        or command=="roster|members" then
        local ok,reason=pcall(function()
            local window=command:match("^roster") and roster or settings
            addon.Check(window,"Window unavailable; see Diagnostics")
            window:Show(command=="settings|guild" and "guild" or command:match("^roster|(%a+)$"))
        end)
        if not ok then report("ERROR: "..tostring(reason)); display("ERROR: "..tostring(reason)) end
        return ok
    end
    if command == "help" then display(addon.Console.Help(ledger)); return end
    if command == "home" then return true end
    if command == "minimap" then toggleMinimapButton(); return true end
    if command == "guild" then
        local result = addon.Guilds.Show()
        if type(result) == "string" then display(result) end
        return true
    end
    if command == "diagnostics" then
        display(addon.Client.Diagnostics(clientStatus, ledger))
        return
    end
    -- A typed bid waits in the Loot Master's private bid list; nothing is recorded until Record bids.
    if command:sub(1,7) == "addbid|" then
        local ok, result, bid = pcall(function()
            addon.Check(ledger and ledger.auctionBids, "Bidding is unavailable on this PC")
            local fields = {}
            for value in (command.."|"):gmatch("(.-)|") do fields[#fields+1] = value end
            addon.Check(#fields == 4, "Use addbid|CHARACTER|AMOUNT|ms or os")
            local amount = fields[3]:match("^%s*(%d+)%s*$")
            addon.Check(amount and #amount <= 6, "Type the bid as a whole number of DKP")
            local spec = ({ms="ms", main="ms", os="os", off="os"})[fields[4]:lower():match("^%s*(.-)%s*$")]
            addon.Check(spec, "Choose main spec (ms) or off spec (os)")
            return ledger.auctionBids:Add(fields[2]:match("^%s*(.-)%s*$"), tonumber(amount), spec)
        end)
        if not ok then
            report("ERROR: " .. tostring(result))
            display("ERROR: " .. tostring(result))
            return
        end
        -- The amount stays in the bid list only, so a shared screen or chat log does not give it away.
        local text = "Bid added for " .. bid.character
            .. (result == "trial" and " (trial: counted as off spec)." or ".")
        report(text); display(text)
        return true
    end
    local syncOK, syncHandled = pcall(function() return syncNetwork and syncNetwork:Command(command) end)
    if not syncOK then
        report("ERROR: " .. tostring(syncHandled))
        display("ERROR: " .. tostring(syncHandled))
        return
    end
    if syncHandled then return true end
    local networkOK, handled = pcall(function() return network and network:Command(command) end)
    if not networkOK then
        report("ERROR: " .. tostring(handled))
        display("ERROR: " .. tostring(handled))
        return
    end
    if handled then return true end
    if not ledger then report("Database is unavailable; check the visible startup error."); return end
    local ok, message = pcall(addon.Console.Run, ledger, command, canWrite)
    if not ok then
        report("ERROR: " .. tostring(message))
        display("ERROR: " .. tostring(message))
        return
    end
    display(message, outputKind(command),message:match("^(Recorded entry [^\n]+)"))
    if command:sub(1,14)=="snapshotcheck|" and raidStart then raidStart:Refresh() end
    if command:sub(1,5)=="boss|" then addon.EncounterReview.SetFallback(nil) end
    return true
end

local function updateStatus()
    if not statusText then return end
    titleText:SetText(addon.Practice.Networked(ledger)
        and "GROUP TEST - your real group with test DKP; your real records are set aside"
        or ledger and ledger.practice
        and "TEST MODE - a made-up raid; your real records are untouched"
        or ledger and ledger.state.config and not ledger.guildLock and addon.Policy.Active(ledger.state)
            and addon.Rulesets.Label(ledger.state)
        or (addon.Preferences.DebugEnabled() and "PwB Loot | Forever: partly tested in game" or "PwB Loot"))
    local guildLocked = ledger and ledger.guildLock and not ledger.practice
    local text = guildLocked and ledger.guildLock or canWrite and (addon.Preferences.DebugEnabled() and "Recording is on"
        or ledger and ledger.practice and "Showing practice records only."
        or ledger and ledger.state.config and "Showing guild records saved on this PC."
        or "No guild setup recorded on this PC.") or "Recording is OFF - see Diagnostics"
    if not guildLocked and ledger and ledger.state.loot and ledger.state.loot.stage == "rolling" then
        local loot = ledger.state.loot
        local ok, now = pcall(addon.Client.Clock)
        if ok then
            local remaining = math.max(0, loot.deadline - now)
            text = (loot.tie and "Tie roll" or (loot.secondCall and "Second call" or "Roll call"))
                .. ": " .. remaining .. "s | " .. (remaining == 0 and "Press Close call to resolve"
                    or (rollCapture and rollCapture:IsEnabled()
                        and "Manual confirmation; chat hints unverified" or "Manual rolls only"))
        else text = "CLOCK ERROR: " .. tostring(now) end
    elseif not guildLocked and ledger and ledger.state.loot and ledger.state.loot.winner then
        local loot=ledger.state.loot
        text="Winner: "..loot.claims[loot.winner].character.." | Awaiting manual item handover / award"
    elseif not guildLocked and network and network.session.completed then
        local completed=network.session.completed.loot
        text=(completed.stage=="disenchanted" and "Disenchanted to: " or "Awarded to: ")
            ..completed.winnerCharacter.." | Recorded by Loot Master"
    end
    if ledger and ledger.practice then text="TEST MODE ["..ledger.practice.."] | "..text end
    if text ~= lastTimerText then statusText:SetText(text); lastTimerText = text end
    if panel and refreshHome then
        local ok, signature = pcall(homeSignature)
        if ok and signature ~= lastHomeSignature then refreshHome() end
    end
end

showPractice = function()
    if not practicePanel then
        practicePanel=CreateFrame("Frame","CappedDKPPractice",UIParent,"BackdropTemplate")
        practicePanel:SetSize(650,440); practicePanel:SetPoint("CENTER")
        practicePanel:SetFrameStrata("FULLSCREEN_DIALOG"); practicePanel:SetClampedToScreen(true)
        practicePanel:EnableMouse(true)
        practicePanel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
        addon.SolidWindow(practicePanel,"FULLSCREEN_DIALOG")
        if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPPractice" end
        local close=CreateFrame("Button",nil,practicePanel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
        local title=practicePanel:CreateFontString(nil,"OVERLAY",addon.Font("NormalLarge"))
        title:SetPoint("TOPLEFT",25,-25); title:SetText("TEST MODE - temporary practice scenarios")
        local note=practicePanel:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
        note:SetPoint("TOPLEFT",25,-60); note:SetWidth(590); note:SetJustifyH("LEFT")
        note:SetText("Choosing a scenario throws away the previous practice.\n"
            .."No saved test data, networking or live capture. Use the real Raid night and Loot & attendance windows.")
        for i,scenario in ipairs(addon.Practice.Scenarios()) do
            local key=scenario.key
            local b=CreateFrame("Button",nil,practicePanel,"UIPanelButtonTemplate")
            b:SetSize(285,27); b:SetPoint("TOPLEFT",25+((i-1)%2)*305,-110-math.floor((i-1)/2)*40)
            b:SetText(scenario.title)
            b:SetScript("OnClick",function() run("testmode|"..key); updateStatus() end)
        end
        -- The group test uses the real party or raid: real popups, /roll lines and sync, on test channels only.
        local group=practicePanel:CreateFontString(nil,"OVERLAY",addon.Font("Normal"))
        group:SetPoint("TOPLEFT",25,-278); group:SetWidth(590); group:SetJustifyH("LEFT")
        group:SetText("Group test with your real party or raid: real popups, /roll and sync, test DKP only")
        for i,entry in ipairs({{"Group test: everyone 100 (rolls)","grouptest|tie"},
            {"Group test: clear winner","grouptest|clear"}}) do
            local b=CreateFrame("Button",nil,practicePanel,"UIPanelButtonTemplate")
            b:SetSize(285,27); b:SetPoint("TOPLEFT",25+(i-1)*305,-304)
            b:SetText(entry[1])
            b:SetScript("OnClick",function() practicePanel:Hide(); run(entry[2]); updateStatus() end)
        end
        local function button(label,x,command)
            local b=CreateFrame("Button",nil,practicePanel,"UIPanelButtonTemplate")
            b:SetSize(140,27); b:SetPoint("BOTTOMLEFT",x,25); b:SetText(label)
            b:SetScript("OnClick",function()
                practicePanel:Hide(); run(command); updateStatus()
            end)
        end
        button("Raid night",25,"distribution")
        button("Loot & attendance",175,"overview")
        button("Test report",325,"testreport")
        button("Exit test",475,"testmode|off")
    end
    practicePanel:Show()
end

local GREY = "|cffb4b4b4"
local WEEK = 7 * 24 * 60 * 60
-- Popup invitations and snapshot comparison are UI-only commands, so their fields live here.
local formExtras = {
    invite = "character:text mode:text checker:optional evidence:text",
    snapshotcheck = "commit:text lastEvent:number journal:text",
    addbid = "character:text amount:number spec:text"
}
local formNames = {
    account = "Add player", alt = "Link alt", battletag = "BattleTag", discord = "Discord ID",
    discordname = "Discord name", roll = "Record roll", rollrepair = "Correct roll", open = "Open loot item",
    opendrop = "Open dropped item", invite = "Invite", claim = "Player choice", pass = "Record pass",
    award = "Award winner", disenchant = "Disenchant item", bank = "Bank or disenchant",
    boss = "Confirm boss", encounterconfirm = "Confirm boss", run = "Start run", week = "Start new week",
    setup = "Set up guild", cap = "Change cap", farm = "Farm status", adjust = "Adjust DKP",
    drop = "Loot drop", tier = "Tier guide", classify = "Classify item", rankmap = "Rank mapping",
    membership = "Make main", roles = "Change roles", adopt = "Adopt confirmed rules",
    rolemap = "Map rank to role", settlecredit = "Settle pending DKP",
    category = "Set category", team = "Create or edit team", teamretire = "Retire team",
    teammember = "Team member", cancel = "Cancel item", dropvoid = "Void drop", reverse = "Reverse award",
    tradeaward = "Give to another player", depart = "Player left", returned = "Player returned",
    offer = "Popup offer", spec = "Change spec", verifyrank = "Verify guild rank",
    rosteradd = "Add from guild roster", improper = "Fix improper award", repair = "Repair award",
    progression = "Progression award", plan = "Allocation plan", lateplan = "Late allocation plan",
    enchanter = "Set enchanter", creditrepair = "Fix boss credit", rotlist = "Publish rot list",
    appeal = "Record appeal", lootrules = "Loot rules", bidopen = "Open bidding", bids = "Record bids",
    addbid = "Add bid", ruleset = "Choose ruleset", raidtier = "Declare raid tier",
    flex = "Designate flex", raidnight = "Plan raid night", nightend = "Finish raid night",
    raidpenalty = "Review raid penalty", assignment = "Announce special assignment",
    specialaward = "Award special assignment", confirmbids = "Check locked bids",
    lootmethod = "Change loot method", councilanswer = "Record council answer", councilaward = "Council award"
}
local fieldText = {
    ["ruleset.profile"] = {"Loot system", "Fixed prices, Blind auction, or Council / Silent bids"},
    ["ruleset.price"] = {"Winner pays", "full bid or second-highest + 1; Council / Silent bids requires full"},
    ["ruleset.minimum"] = {"Minimum bid", "whole DKP; Council / Silent bids requires 10"},
    ["ruleset.window"] = {"Bidding time", "seconds; Council / Silent bids requires 30"},
    ["ruleset.decay"] = {"Reset decay", "percent, 0 = off; Council / Silent bids requires 20"},
    ["ruleset.allowance"] = {"First-raid allowance", "0 = off; 30 DKP once per shared main/alt account"},
    ["ruleset.method"] = {"Loot method", "Council or Silent bids. Original bids keeps the older bidding rules."},
    ["lootmethod.method"] = {"Loot method", "council (officers set each item's cost) or bids (silent bids)"},
    ["councilanswer.answer"] = {"Answer", "ms (main spec), os (off spec) or pass"},
    ["councilanswer.source"] = {"Heard by", "popup, raid, whisper or manual"},
    ["councilaward.cost"] = {"Cost (DKP)", "whole DKP, 0 or more, at most the player's balance"},
    ["councilaward.reason"] = {"Council decision", "who the council chose and why"},
    ["councilaward.evidence"] = {"Handover", "the trade you saw in game"},
    ["raidtier.started"] = {"Tier started", "actual server timestamp; never a future date"},
    ["raidnight.scheduled"] = {"Scheduled start", "server timestamp in this reset week"},
    ["raidnight.id"] = {"Raid night", "unique name"},
    ["raidnight.expected"] = {"Expected players", "one character per account, comma separated"},
    ["nightend.present"] = {"Present tonight", "all attendees, including wipe-only players; - if none"},
    ["run.night"] = {"Raid night", "open raid-night ID in this reset week"},
    night = {"Raid night", "recorded raid-night ID"},
    ["raidpenalty.offence"] = {"Incident", "late, consumables, or noshow"},
    ["raidpenalty.minutes"] = {"Minutes late", "15 or more for late; 0 for other incidents"},
    ["raidpenalty.notified"] = {"Discord notice time", "server timestamp; 0 if no notice"},
    ["raidpenalty.excused"] = {"Excused by officers", "yes waives the charge; record the reason in evidence"},
    ["assignment.kind"] = {"Assignment type", "progression, resistance, or legendary"},
    ["assignment.cost"] = {"Announced cost", "progression and resistance use the active guild rules; legendary announced charge"},
    ["assignment.ongoing"] = {"Ongoing requirement", "preannounced progression exception beyond day 14"},
    ["assignment.expires"] = {"Valid until", "future server timestamp"},
    ["specialaward.assignment"] = {"Assignment record", "event number of the unused matching announcement"},
    ["bidopen.eligible"] = {"Eligible main specs", "reviewed upgrade recipients; - only when there are none"},
    ["bidopen.evidence"] = {"Announcement", "item, declared-spec upgrade review and announcement made now"},
    ["lootrules.method"] = {"Loot method", "capped (PwB Loot, fixed prices) or auction (blind bids)"},
    ["lootrules.price"] = {"Winner pays", "full (their bid) or second (second-highest bid + 1)"},
    ["lootrules.minimum"] = {"Minimum bid", "DKP, 1 to 1000"},
    ["lootrules.window"] = {"Bidding time", "seconds, 10 to 120"},
    ["lootrules.decay"] = {"Weekly decay", "percent of positive DKP, 0 to 50; 0 = off"},
    ["lootrules.reason"] = {"Reason", "why the rules change; shown in the records"},
    ["bids.bids"] = {"Bids", "NAME:AMOUNT:ms or os, comma-separated; - for no bids"},
    ["addbid.amount"] = {"Bid", "whole DKP; at least the minimum, at most their DKP"},
    ["addbid.spec"] = {"Spec", "ms (main spec) or os (off spec)"},
    ["setup.cap"] = {"Balance cap", "guild-adopted number; no default"},
    ["setup.leader"] = {"Guild leader", "your full name; must be you"},
    officers = {"Officers", "full names, comma-separated"},
    lootmasters = {"Loot Masters", "full names, comma-separated"},
    raidleaders = {"Raid leaders", "full names, comma-separated"},
    ["setup.officers"] = {"Officers", "full names, comma-separated - or From ranks"},
    ["setup.lootmasters"] = {"Loot Masters", "full names, comma-separated - or From ranks"},
    ["setup.raidleaders"] = {"Raid leaders", "full names, comma-separated - or From ranks"},
    role = {"Role", "officers, lootmasters, raidleaders or leader"},
    ["rolemap.role"] = {"Role", "officers, lootmasters or raidleaders"},
    ["rolemap.ranks"] = {"Guild ranks", "exact in-game rank names, comma-separated; - stops syncing"},
    ["run.team"] = {"Team", "team ID, or - for the whole guild"},
    ["category.category"] = {"Commitment", "core = committed; casual = occasional/social. Trial follows guild rank"},
    ["category.role"] = {"Core role", "tank, healer or dps; only for core"},
    ["team.id"] = {"Team ID", "letters, digits, _ or -; up to 24 characters"},
    ["team.name"] = {"Team name", "up to 40 characters"},
    ["team.size"] = {"Raid size", "10, 20 or 40"},
    ["team.parent"] = {"Parent team", "a larger active team ID, or - for none"},
    ["team.leads"] = {"Team raid leads", "full names; each must already hold the raid lead role"},
    ["team.lootmasters"] = {"Team Loot Masters", "full names; each must already hold the Loot Master role"},
    ["teamretire.id"] = {"Team ID", "retire its sub-teams first"},
    ["teammember.team"] = {"Team", "team ID"},
    ["teammember.action"] = {"Action", "add or remove"},
    ["roles.character"] = {"New leader", "full name, or - for none"},
    names = {"Members", "full names, comma-separated, or -"},
    character = {"Character", "full name"},
    main = {"Main", "registered main, full name"},
    ["account.id"] = {"Account name", "one name per player, usually their main; alts share it"},
    ["rosteradd.action"] = {"Member choice", "new or alt"},
    ["rosteradd.account"] = {"Account", "exact character name for new; exact existing account for alt"},
    ["alt.id"] = {"Main", "any registered character of this player"},
    ["alt.character"] = {"Alt", "full name"},
    ["membership.character"] = {"Player", "any of their registered characters"},
    ["membership.main"] = {"New main", "the character whose guild rank counts"},
    spec = {"Class / spec", "e.g. Priest / Holy"},
    tag = {"BattleTag", "Name#1234; - clears"},
    ["discord.id"] = {"Discord ID", "digits; - clears"},
    ["discordname.name"] = {"Discord name", "- clears"},
    item = {"Item", "item ID, or shift-click an item link"},
    items = {"Items", "item IDs, comma-separated; shift-click adds one"},
    checker = {"Second officer", "needed only if the player or their alt is a Loot Master; otherwise leave -"},
    present = {"Present", "full names; remove bench and anyone outside"},
    tradeUntil = {"Trade window ends", "server time; 0 if not tradable"},
    ["week.start"] = {"Week starts", "server time of the shared reset"},
    ["week.finish"] = {"Week ends", "exactly 7 days after start"},
    region = {"Reset region", "official game region, e.g. EU"},
    ["run.id"] = {"Run name", "filled in from the raid and today's date"},
    group = {"Group", "A for the first group this week; B or C for extra groups"},
    ["run.evidence"] = {"Boss order", "filled in from the raid; final boss last"},
    run = {"Run name", "as recorded at run start"},
    raid = {"Raid", "Deeps, Hyjal or Onyxia"},
    boss = {"Boss number", "kill order; final boss last"},
    ["roll.value"] = {"Roll", "1-100 as seen in chat"},
    ["rollrepair.value"] = {"Correct score", "the original roll; not a reroll"},
    ["cap.value"] = {"New cap", "guild-adopted number"},
    ["adjust.amount"] = {"Amount", "positive or negative"},
    ["bank.method"] = {"Method", "de, vendor or bank"},
    method = {"Loot method", "master or equivalent"},
    mode = {"Choice", "need or greed"},
    mainSpecNeed = {"Main-spec Need", "yes or no"},
    duplicateTier = {"Duplicate tier piece", "yes or no"},
    ["snapshotcheck.commit"] = {"GitHub commit", "full 40-character hash"},
    lastEvent = {"Last event number", "as shown on the DKP page"},
    journal = {"Journal hash", "64 hex from the JSON export; not the file hash"},
    award = {"Award entry", "event number"},
    killed = {"Kill time", "server time"},
    ["open.kind"] = {"Item type", "gear or nongear"},
    ["opendrop.kind"] = {"Item type", "gear or nongear"},
    kind = {"Upgrade kind", "major, catchup, minor or ineligible"},
    ["opendrop.id"] = {"Drop copy", "copy ID from the drop list"},
    order = {"Item order", "as announced, e.g. 1 of 3"},
    quantity = {"Copies", "number that dropped"},
    ["farm.farm"] = {"On farm", "yes or no"},
    ["farm.effective"] = {"Takes effect", "server time; at least one week ahead"},
    category = {"Category", "normal, trinket, token or weapon"},
    price = {"Price", "read from the item type; for a tier token pick Token 75"},
    major = {"Major upgrade", "yes lets Need go down to -200; the second officer checks it"},
    rankOneSpecs = {"#1 specs", "how many specs rank it #1"},
    rank = {"Guild rank", "exact in-game rank name"},
    status = {"Status", "full or trial"},
    ["tier.name"] = {"Tier name", "e.g. Tier 1"},
    guide = {"BiS guide", "the guild-adopted published guide"},
    phase = {"Guide phase", "e.g. Phase 1"},
    criteria = {"Main-spec rules", "published eligibility criteria"},
    ["adopt.region"] = {"Reset region", "official game region; verify reset times"},
    ["adopt.reason"] = {"Adoption record", "published adoption reference"},
    ["encounterconfirm.present"] = {"Attendance at kill", "Review the captured group names and correct them to actual attendees"},
    ["encounterconfirm.checker"] = {"Second officer", "independent registered officer; required under the adopted guild rules"},
    evidence = {"Evidence", "what you saw or checked"},
    reason = {"Reason", "short note for the record"}
}
local typeHints = {
    number = "number", list = "full names, comma-separated", numbers = "numbers, comma-separated",
    boolean = "yes or no", optional = "or - for none", tail = "or - for none", flag = "yes or no"
}
local formNotes = {
    lock = "",
    claim = "Chat only reports a choice. Check main spec and duplicate tier yourself; Record still applies every rule.",
    adopt = "Export backup first. Confirm permanent legacy reserve forfeiture and adoption of the published guild rules.",
    setup = "Type names, or press From ranks to copy everyone in the guild ranks you tick. Check the names, then press Record.",
    alt = "Pick the player's main, then the alt to add. The alt shares the main's DKP.",
    membership = "The new main's guild rank decides Full or Trial. DKP and history stay with the player.",
    snapshotcheck = "Copy these from the guild's ledger page. This only compares; nothing is downloaded.",
    ruleset = "Guild-wide policy, not a local toggle. Change before this week's first boss. Old records stay unchanged. Council / Silent bids has fixed bid and decay settings.",
    raidnight = "Record the scheduled time and expected roster before the run. This does not award attendance DKP.",
    nightend = "Review all attendees, including wipe-only players, before closing the raid night.",
    raidpenalty = "Review evidence with an independent officer. Never penalize an unknown bag check. Late/no-show do not stack; balances stop at zero.",
    assignment = "Announce the recipient, encounter requirement and charge before bidding. An independent officer must approve.",
    confirmbids = "Check the locked receipts with an independent officer. This cannot add, replace or remove bids.",
    lootmethod = "Guild Master only, between items. The DKP earned so far stays; the next item uses the new method.",
    councilanswer = "Record what the player answered. A new answer replaces their earlier one until the item is awarded.",
    councilaward = "The officer council chose this player. Set the cost in whole DKP, at most their balance;"
        .. " an off-spec answer can win only when nobody answered main spec. A second officer on another account checks it.",
    lootrules = "Changes apply from the next item. Decay follows each fixed server reset, with offline catch-up;"
        .. " pending earnings decay as if already paid in, cap included.",
    creditrepair = "Listing bosses counts as this player's first raid. Include any first-raid allowance in the balance correction.",
    addbid = "For a bid told by voice, a late whisper or one the addon could not read. It works after time is up too."
        .. " A new bid replaces that player's earlier one."
}
local runForms = {boss = true, encounterconfirm = true, open = true, drop = true}
local strictChecker = {
    award = true, improper = true, repair = true, progression = true,
    rosteradd = true, boss = true, encounterconfirm = true, flex = true, nightend = true,
    raidpenalty = true, assignment = true, specialaward = true, confirmbids = true, councilaward = true
}

local formCharacter -- the player named on the open form; claim and offer checks depend on it

-- Mirrors Rules: confirmed-v2 always needs an uninvolved officer for these; otherwise only when
-- the recipient's account includes a Loot Master.
local function checkerRequired(command)
    if command == "tradeaward" then return true end
    local s = ledger and ledger.state
    if not (s and s.config) then return false end
    if addon.Rulesets.PWB(s) and (command=="adjust" or command=="creditrepair") then return true end
    if command == "cancel" and addon.Rulesets.PWB(s) and s.loot
        and (s.loot.stage ~= "collect" or s.loot.council and next(s.loot.council.answers) ~= nil) then return true end
    if strictChecker[command] and addon.Policy.Active(s) then return true end
    local id
    if command == "award" then
        id = s.loot and s.loot.winner
    elseif command == "claim" or command == "offer" then
        id = formCharacter and s.characters[formCharacter]
    end
    return id ~= nil and addon.Rules.RecipientIsLM(s, id)
end

local function formSchema(command)
    local text = formExtras[command] or addon.Console.Schemas(ledger)[command]
    addon.Check(text, "Unknown form: " .. tostring(command))
    local schema = {}
    for name, kind in text:gmatch("(%w+):(%w+)") do schema[#schema + 1] = {name = name, kind = kind} end
    addon.Check(#schema <= 9, "Form has too many fields: " .. command)
    return schema
end

local function fieldParts(command, field)
    if field.name == "checker" and checkerRequired(command) then
        return "Second officer", "required: an uninvolved officer's full name"
    end
    local entry = fieldText[command .. "." .. field.name] or fieldText[field.name]
    local label, hint
    if entry then
        label, hint = entry[1], entry[2]
    else
        label = (field.name:gsub("(%l)(%u)", "%1 %2")):lower()
        label = label:sub(1, 1):upper() .. label:sub(2)
        hint = typeHints[field.kind]
    end
    -- A hint that already explains "-" is not repeated.
    if field.kind == "optional" and hint and not (hint:find("^%-") or hint:find(" %-$") or hint:find(" %-[%s,;]")) then
        hint = hint .. ", or - for none"
    end
    return label, hint
end

local function fieldLabel(command, field)
    local label, hint = fieldParts(command, field)
    return hint and (label .. "  " .. GREY .. hint .. "|r") or label
end

local function chipTarget()
    local name = addon.Client.TargetCharacter()
    addon.Check(name, "No readable player target; type the full name.")
    return name
end

local function chipMe()
    local name = ledger and ledger.actor or addon.Client.UnitCharacter("player")
    addon.Check(name, "Your full name is unreadable; type it.")
    return name
end

local function confirmedCandidateNames(candidate)
    if not candidate or candidate.groupComplete ~= true or type(candidate.members) ~= "table"
        or #candidate.members ~= #candidate.group then return nil end
    for _, member in ipairs(candidate.members) do
        if member.connected ~= true or member.possibleBench ~= false then return nil end
    end
    return table.concat(candidate.group, ",")
end

local function chipGroup()
    if form and form.command == "encounterconfirm" then
        local names = confirmedCandidateNames(nextConfirmable(ledger and ledger.state))
        addon.Check(names, "Event-time attendance is uncertain; type the actual attendees, keeping or removing each flagged name.")
        return names
    end
    local names, missing = addon.Client.GroupCharacters()
    addon.Check(#names > 0, "Group names are unreadable; type full names.")
    if missing > 0 then report(missing .. " group name(s) unreadable; add them by hand.") end
    return table.concat(names, ",")
end

local function chipTradeWindow() return tostring(addon.Client.Clock() + 7200) end

local function chipFarmReset()
    local s = ledger and ledger.state
    addon.Check(s and s.week, "Start the raid week first; then the next reset is known.")
    local now = addon.Client.Clock()
    local effective = s.week.finish
    while effective < now + WEEK do effective = effective + WEEK end
    return tostring(effective)
end

-- Setup role lists can be copied from guild ranks the leader ticks; nothing is recorded until Record.
local rankPicker
local pickerRoles = {officers = "Officers", lootmasters = "Loot Masters", raidleaders = "Raid leaders"}
local PICKER_ROWS = 10
local FIELD_LETTERS = 2000

local function rosterProblem(roster)
    if type(roster) ~= "table" then return "the guild roster could not be read" end
    if roster.issue then return "the guild roster read was incomplete (" .. tostring(roster.issue) .. ")" end
    if roster.fresh ~= true then return "waiting for the game to send the guild roster" end
    if type(roster.members) ~= "table" or #roster.members == 0 then return "no guild members were readable" end
    return "no guild ranks were readable"
end

local function refreshRankPicker()
    local p = rankPicker
    local roster = addon.RosterUI.Read(ledger)
    p.roster = roster
    local usable = addon.RosterUI.Usable(roster)
    local ranks = usable and addon.RosterUI.RankMembers(roster) or {}
    if usable then
        p.status:SetText("Guild roster: " .. #roster.members .. " members in " .. #ranks .. " ranks.")
    else
        p.status:SetText("|cffff6060Cannot list ranks yet: " .. rosterProblem(roster)
            .. ".|r This updates by itself; you can also type names.")
    end
    for i = 1, PICKER_ROWS do
        local row, entry = p.rows[i], ranks[i]
        if entry then
            row.rank = entry.name
            row.check:SetChecked(p.picks[entry.name] == true)
            row.check:SetEnabled(#entry.members > 0)
            row.text:SetText(entry.name .. " (" .. #entry.members .. ")"
                .. (#entry.members > 0 and (": " .. addon.RosterUI.ShortNames(entry.members, 6)) or ": no members"))
            row.check:Show(); row.text:Show()
        else
            row.rank = nil
            row.check:Hide(); row.text:Hide()
        end
    end
    p.more:SetText(#ranks > PICKER_ROWS and ((#ranks - PICKER_ROWS) .. " more ranks not shown; type those names.") or "")
    local names = usable and addon.RosterUI.NamesForRanks(roster, p.picks) or {}
    local text = table.concat(names, ", ")
    p.names, p.text = names, text
    local fits = #text <= FIELD_LETTERS
    if #names == 0 then
        p.summary:SetText("Tick at least one rank.")
    elseif not fits then
        p.summary:SetText("|cffff6060" .. #names .. " names are too many for one field. Tick fewer ranks.|r")
    else
        p.summary:SetText(#names .. (#names == 1 and " name" or " names") .. " will replace the "
            .. pickerRoles[p.role] .. " field.")
    end
    p.fill:SetText(#names > 0 and fits and ("Fill in " .. #names .. (#names == 1 and " name" or " names")) or "Fill in names")
    p.fill:SetEnabled(#names > 0 and fits)
end

local function createRankPicker()
    local p = CreateFrame("Frame", "CappedDKPRankPicker", form, "BackdropTemplate")
    p:SetAllPoints(form)
    if type(form.GetFrameLevel) == "function" then p:SetFrameLevel(form:GetFrameLevel() + 20) end
    p:EnableMouse(true)
    p:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32
    })
    addon.SolidWindow(p)
    local function font(template, x, y, width)
        local text = p:CreateFontString(nil, "OVERLAY", template)
        text:SetPoint("TOPLEFT", x, y); text:SetWidth(width); text:SetJustifyH("LEFT")
        return text
    end
    p.title = font(addon.Font("Normal"), 25, -25, 590)
    p.note = font(addon.Font("Highlight"), 25, -45, 590)
    p.status = font(addon.Font("Highlight"), 25, -75, 590)
    p.rows = {}
    for i = 1, PICKER_ROWS do
        local y = -95 - (i - 1) * 27
        local row = {}
        row.check = CreateFrame("CheckButton", nil, p, "UICheckButtonTemplate")
        row.check:SetSize(24, 24); row.check:SetPoint("TOPLEFT", 25, y)
        row.check:SetScript("OnClick", function(self)
            if row.rank then p.picks[row.rank] = self:GetChecked() == true or nil end
            refreshRankPicker()
        end)
        row.text = font(addon.Font("Highlight"), 55, y - 5, 560)
        row.text:SetWordWrap(false)
        p.rows[i] = row
    end
    p.more = font(addon.Font("Highlight"), 25, -95 - PICKER_ROWS * 27, 590)
    p.summary = p:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    p.summary:SetPoint("BOTTOMLEFT", 25, 52); p.summary:SetWidth(590); p.summary:SetJustifyH("LEFT")
    p.fill = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    p.fill:SetSize(160, 25); p.fill:SetPoint("BOTTOMLEFT", 25, 20); p.fill:SetText("Fill in names")
    p.fill:SetScript("OnClick", function()
        if not p.edit or not p.names or #p.names == 0 or #p.text > FIELD_LETTERS then return end
        p.edit:SetText(p.text)
        p:Hide()
    end)
    local cancel = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    cancel:SetSize(100, 25); cancel:SetPoint("BOTTOMLEFT", 195, 20); cancel:SetText("Cancel")
    cancel:SetScript("OnClick", function() p:Hide() end)
    p:Hide()
    addon.Client.OnRosterUpdate(function()
        if p:IsShown() and form:IsShown() then refreshRankPicker() end
    end)
    rankPicker = p
end

local function openRankPicker(role, edit)
    if not rankPicker then createRankPicker() end
    local p = rankPicker
    p.role, p.edit, p.picks = role, edit, {}
    if type(edit.ClearFocus) == "function" then edit:ClearFocus() end
    p.title:SetText((ledger and ledger.practice and "TEST MODE | " or "") .. pickerRoles[role] .. " from guild ranks")
    p.note:SetText("Tick the ranks whose members should be " .. pickerRoles[role]
        .. ". Their names are copied into the form. Nothing is saved until you press Record.")
    refreshRankPicker()
    p:Show()
end

local function chipRanks(role)
    return function(edit) openRankPicker(role, edit) end
end

-- Registered players, each shown by main with their other characters; picking fills one name.
local playerPicker
local PLAYER_ROWS = 10

local function playerEntries(query)
    local s = ledger and ledger.state
    local byAccount, list = {}, {}
    for character, id in pairs(s and s.characters or {}) do
        local a = s.accounts[id]
        if a and not a.departed then
            byAccount[id] = byAccount[id] or {id = id, characters = {}, main = a.membershipCharacter}
            table.insert(byAccount[id].characters, character)
        end
    end
    query = (query or ""):lower()
    for _, entry in pairs(byAccount) do
        table.sort(entry.characters)
        entry.main = entry.main or entry.characters[1]
        local text = table.concat(entry.characters, " "):lower()
        if query == "" or text:find(query, 1, true) then list[#list + 1] = entry end
    end
    table.sort(list, function(a, b) return a.main < b.main end)
    return list
end

-- Make main: the characters registered to the player already named in the form, or nil when unknown.
local function characterEntries(owner, query)
    local s = ledger and ledger.state
    owner = (owner or ""):match("^%s*(.-)%s*$")
    local id = s and (s.accounts[owner] and owner or s.characters and s.characters[owner])
    local a = id and s.accounts[id]
    if not a or a.departed then return nil end
    local list = {}
    query = (query or ""):lower()
    for character, account in pairs(s.characters) do
        if account == id and (query == "" or character:lower():find(query, 1, true)) then list[#list + 1] = character end
    end
    table.sort(list)
    return list, a.membershipCharacter
end

local function refreshPlayerPicker()
    local p = playerPicker
    if p.mode == "characters" then
        local list, main = characterEntries(p.owner, p.search:GetText())
        for i = 1, PLAYER_ROWS do
            local row, character = p.rows[i], list and list[i]
            row.entry = character and {main = character}
            if character then
                row:SetText(character .. (character == main and "   (current main)" or ""))
                row:Show()
            else
                row:Hide()
            end
        end
        p.status:SetText(not list and "Fill in Player first, then pick their new main."
            or #list == 0 and "No character matches the search."
            or "Click the character to make main.")
        return
    end
    local list = playerEntries(p.search:GetText())
    for i = 1, PLAYER_ROWS do
        local row, entry = p.rows[i], list[i]
        row.entry = entry
        if entry then
            local others = {}
            for _, character in ipairs(entry.characters) do
                if character ~= entry.main then others[#others + 1] = character end
            end
            row:SetText(entry.main .. (#others > 0 and ("   (alts: " .. addon.RosterUI.ShortNames(others, 3) .. ")") or ""))
            row:Show()
        else
            row:Hide()
        end
    end
    p.status:SetText(#list == 0 and "No registered player matches. Add player registers someone new."
        or #list > PLAYER_ROWS and ("Showing " .. PLAYER_ROWS .. " of " .. #list .. "; type to narrow the list.")
        or "Click a player to fill in their main.")
end

local function createPlayerPicker()
    local p = CreateFrame("Frame", "CappedDKPPlayerPicker", form, "BackdropTemplate")
    p:SetAllPoints(form)
    if type(form.GetFrameLevel) == "function" then p:SetFrameLevel(form:GetFrameLevel() + 20) end
    p:EnableMouse(true)
    p:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32
    })
    addon.SolidWindow(p)
    p.title = p:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
    p.title:SetPoint("TOPLEFT", 25, -25); p.title:SetText("Choose a player")
    p.search = CreateFrame("EditBox", nil, p, "InputBoxTemplate")
    p.search:SetSize(300, 25); p.search:SetPoint("TOPLEFT", 30, -55); p.search:SetAutoFocus(false)
    p.search:SetMaxLetters(60)
    p.search:SetScript("OnTextChanged", function() refreshPlayerPicker() end)
    p.search:SetScript("OnEscapePressed", function() p:Hide() end)
    p.status = p:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    p.status:SetPoint("TOPLEFT", 345, -60); p.status:SetWidth(260); p.status:SetJustifyH("LEFT")
    p.rows = {}
    for i = 1, PLAYER_ROWS do
        local row = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        row:SetSize(560, 26); row:SetPoint("TOPLEFT", 25, -90 - (i - 1) * 30)
        row:SetScript("OnClick", function(self)
            if self.entry and p.edit then p.edit:SetText(self.entry.main) end
            p:Hide()
        end)
        p.rows[i] = row
    end
    local cancel = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    cancel:SetSize(100, 25); cancel:SetPoint("BOTTOMLEFT", 25, 20); cancel:SetText("Cancel")
    cancel:SetScript("OnClick", function() p:Hide() end)
    p:Hide()
    playerPicker = p
end

local function chipPlayer(edit)
    if not playerPicker then createPlayerPicker() end
    playerPicker.edit, playerPicker.mode, playerPicker.owner = edit, "players", nil
    playerPicker.title:SetText("Choose a player")
    if type(edit.ClearFocus) == "function" then edit:ClearFocus() end
    playerPicker.search:SetText("")
    refreshPlayerPicker()
    playerPicker:Show()
end

local function chipOwnCharacter(edit)
    if not playerPicker then createPlayerPicker() end
    local owner = ""
    for i, field in ipairs(form and form.schema or {}) do
        if field.name == "character" then owner = form.fields[i]:GetText() end
    end
    playerPicker.edit, playerPicker.mode, playerPicker.owner = edit, "characters", owner
    playerPicker.title:SetText("Choose their new main")
    if type(edit.ClearFocus) == "function" then edit:ClearFocus() end
    playerPicker.search:SetText("")
    refreshPlayerPicker()
    playerPicker:Show()
end

local function options(...)
    local list = {}
    for _, value in ipairs({...}) do list[#list + 1] = {value, value} end
    return list
end

local upgradeKinds = options("major", "catchup", "minor", "ineligible")
local fieldChips = {
    character = {{"Target", chipTarget}, {"Me", chipMe}},
    ["roles.character"] = {{"Target", chipTarget}, {"Me", chipMe}, {"None", "-"}},
    ["setup.leader"] = {{"Me", chipMe}},
    ["setup.officers"] = {{"From ranks", chipRanks("officers")}},
    ["setup.lootmasters"] = {{"From ranks", chipRanks("lootmasters")}},
    ["setup.raidleaders"] = {{"From ranks", chipRanks("raidleaders")}},
    ["alt.id"] = {{"Pick player", chipPlayer}, {"Target", chipTarget}},
    ["membership.character"] = {{"Pick player", chipPlayer}, {"Target", chipTarget}},
    ["membership.main"] = {{"Their characters", chipOwnCharacter}, {"Target", chipTarget}},
    ["membership.reason"] = {{"Player asked", "Player asked to change their main"}},
    checker = {{"Target", chipTarget}, {"None", "-"}},
    present = {{"Fill from group", chipGroup}},
    raid = options("Deeps", "Hyjal", "Onyxia"),
    ["run.group"] = options("A", "B", "C"),
    mode = options("need", "greed"),
    status = options("full", "trial"),
    category = options("normal", "trinket", "token", "weapon"),
    ["roles.role"] = {{"Officers", "officers"}, {"Loot Masters", "lootmasters"},
        {"Raid leads", "raidleaders"}, {"Leader", "leader"}},
    ["rolemap.role"] = {{"Officers", "officers"}, {"Loot Masters", "lootmasters"}, {"Raid leads", "raidleaders"}},
    ["open.kind"] = options("gear", "nongear"),
    ["opendrop.kind"] = options("gear", "nongear"),
    price = {{"Weapon 100", "weapon"}, {"Trinket 75", "trinket"}, {"Token 75", "token"}, {"Other 50", "normal"}},
    ["matrix.kind"] = upgradeKinds,
    ["amend.kind"] = upgradeKinds,
    ["open.method"] = options("master", "equivalent"),
    ["opendrop.method"] = options("master", "equivalent"),
    ["bank.method"] = options("de", "vendor", "bank"),
    ["lootrules.method"] = {{"Fixed prices", "capped"}, {"Blind auction", "auction"}},
    ["lootrules.price"] = {{"Full bid", "full"}, {"Second + 1", "second"}},
    ["lootrules.decay"] = {{"Off", "0"}, {"10%", "10"}},
    ["ruleset.profile"] = {{"Fixed prices", "capped"}, {"Blind auction", "auction"}, {"Council / Silent bids", "pwb"}},
    ["ruleset.price"] = {{"Full bid", "full"}, {"Second + 1", "second"}},
    ["ruleset.decay"] = {{"Off", "0"}, {"20%", "20"}},
    ["ruleset.allowance"] = {{"Off", "0"}, {"Enable 30 DKP", "30"}},
    ["ruleset.method"] = {{"Council", "council"}, {"Silent bids", "bids"}, {"Original bids", "-"}},
    ["lootmethod.method"] = {{"Council", "council"}, {"Silent bids", "bids"}},
    ["councilanswer.character"] = {{"Pick player", chipPlayer}, {"Target", chipTarget}},
    ["councilanswer.answer"] = {{"Main spec", "ms"}, {"Off spec", "os"}, {"Pass", "pass"}},
    ["councilanswer.source"] = {{"Whisper", "whisper"}, {"Raid chat", "raid"}, {"Typed", "manual"}},
    ["councilaward.character"] = {{"Pick player", chipPlayer}, {"Target", chipTarget}},
    ["councilaward.cost"] = {{"Free", "0"}},
    ["councilaward.evidence"] = {{"Traded", "Traded in game"}},
    ["raidpenalty.offence"] = options("late", "consumables", "noshow"),
    ["assignment.kind"] = options("progression", "resistance", "legendary"),
    ["bidopen.eligible"] = {{"Pick player", chipPlayer}, {"None", "-"}},
    ["addbid.character"] = {{"Pick player", chipPlayer}, {"Target", chipTarget}},
    ["addbid.spec"] = {{"Main spec", "ms"}, {"Off spec", "os"}},
    tradeUntil = {{"0 (not tradable)", "0"}, {"Now + 2h", chipTradeWindow}},
    ["farm.effective"] = {{"First allowed reset", chipFarmReset}},
    ["roll.evidence"] = {{"Seen in chat", "Observed /roll 1-100 in chat"}},
    ["pass.evidence"] = {{"Said pass", "Player said pass"}},
    ["award.evidence"] = {{"Traded", "Traded in game"}},
    ["boss.evidence"] = {{"At kill", "Present at kill"}},
    ["encounterconfirm.evidence"] = {{"At kill", "Present at kill"}},
    ["category.category"] = options(unpack(addon.Teams.CATEGORIES)),
    ["category.role"] = {{"Tank", "tank"}, {"Healer", "healer"}, {"DPS", "dps"}, {"None", "-"}},
    ["team.size"] = options("10", "20", "40"),
    ["teammember.action"] = options("add", "remove")
}
-- Team IDs come from the journal; only a few fit beside the field, so the rest are typed.
local function teamChips(extra)
    local chips = {}
    for _, id in ipairs(addon.Teams.ActiveIDs(ledger and ledger.state)) do
        if #chips >= 4 then break end
        chips[#chips + 1] = {id, id}
    end
    if extra then chips[#chips + 1] = extra end
    return #chips > 0 and chips or nil
end
local dynamicChips = {
    ["run.team"] = function() return teamChips({"Whole guild", "-"}) end,
    ["team.parent"] = function() return teamChips({"None", "-"}) end,
    ["teammember.team"] = function() return teamChips() end,
    ["teamretire.id"] = function() return teamChips() end
}
local booleanChips = {{"Yes", "yes"}, {"No", "no"}}

local requiredCheckerChips = {{"Target", chipTarget}}

local function chipsFor(command, field)
    if field.name == "checker" and checkerRequired(command) then return requiredCheckerChips end
    local dynamic = dynamicChips[command .. "." .. field.name]
    if dynamic then return dynamic() end
    return fieldChips[command .. "." .. field.name] or fieldChips[field.name]
        or ((field.kind == "boolean" or field.kind == "flag") and booleanChips) or nil
end

local function fieldIndex(schema, name)
    for i, field in ipairs(schema) do if field.name == name then return i end end
end

local function latestRun(s, accept)
    if not s.week then return nil end
    local bestId, best
    for id, state in pairs(s.runs or {}) do
        if state.week == s.week.start and (not accept or accept(state)) and (not best
            or state.started > best.started or (state.started == best.started
            and (tonumber(state.entry) or 0) > (tonumber(best.entry) or 0))) then
            bestId, best = id, state
        end
    end
    return bestId, best
end

local function pendingFor(runState)
    syncPendingEncounters()
    for _, candidate in ipairs(pendingEncounters) do
        if candidate.raid == runState.raid and not runState.bosses[candidate.boss] then return candidate end
    end
end

local function latestBoss(runState)
    local boss, entry
    for ordinal, id in pairs(runState.bosses or {}) do
        if not entry or (tonumber(id) or 0) > entry then boss, entry = ordinal, tonumber(id) or 0 end
    end
    return boss
end

-- A run belongs to the actor's team only when exactly one active team lists them; otherwise it is whole-guild.
local function suggestTeam(s)
    local mine = {}
    for _, id in ipairs(addon.Teams.ActiveIDs(s)) do
        local team = s.teams[id]
        if addon.Rules.Listed(s, team.leads, ledger.actor) or addon.Rules.Listed(s, team.lootmasters, ledger.actor) then
            mine[#mine + 1] = id
        end
    end
    return #mine == 1 and mine[1] or "-"
end

-- Suggestions come only from readable game or journal facts; judgment fields stay blank.
local function suggestValue(command, field, s)
    local name = field.name
    if name == "checker" then return not checkerRequired(command) and "-" or nil end
    if name == "character" then
        if command == "roles" then return nil end
        local loot = s and s.loot
        if command == "award" and loot and loot.winner and loot.claims[loot.winner] then
            return loot.claims[loot.winner].character
        end
        return addon.Client.TargetCharacter()
    end
    if not s then return nil end
    if name == "night" then
        local found
        for id, night in pairs(s.raidNights or {}) do
            if not night.finished and s.week and night.week == s.week.start then
                if found then return nil end
                found = id
            end
        end
        return found
    end
    if command == "ruleset" then
        if name == "profile" then return addon.Rulesets.Profile(s) end
        if name == "allowance" then return s.config and s.config.profile and s.config.profile.allowance or 0 end
        -- Auction.Config also has a "method" (capped or auction); the ruleset's method is the PWB v2 loot method.
        -- "-" keeps the original rules; the Guild Master picks council or bids deliberately.
        if name == "method" then return addon.Rulesets.Method(s) or "-" end
        return addon.Auction.Config(s)[name]
    end
    if command == "lootmethod" and name == "method" then
        local current = addon.Rulesets.Method(s)
        return current == "council" and "bids" or current == "bids" and "council" or nil
    end
    if command == "councilanswer" and name == "source" then return "manual" end
    -- An item is an ordinary upgrade unless the Loot Master deliberately marks it.
    if name == "major" and (command == "open" or command == "opendrop") then return "no" end
    if command == "run" and name == "team" then return suggestTeam(s) end
    if name == "run" and runForms[command] then return (latestRun(s)) end
    if name == "raid" then return addon.Client.CurrentRaid() end
    if command == "week" and (name == "start" or name == "finish" or name == "region") then
        local week = addon.Client.SuggestWeek(s)
        return week and week[name]
    end
end

local function autoFill(command, schema)
    syncPendingEncounters()
    local s = ledger and ledger.state
    local function put(i, compute)
        if not i or form.explicit[i] or form.fields[i]:GetText():match("%S") then return end
        local ok, value = pcall(compute)
        if ok and value ~= nil and value ~= "" then form.fields[i]:SetText(tostring(value)) end
    end
    -- Replaces only text this form filled in itself; anything typed or prefilled by the caller stays.
    local function derived(i, value)
        if not i or form.explicit[i] then return end
        local current = form.fields[i]:GetText()
        if current:match("%S") and current ~= form.autoValues[i] then return end
        value = value ~= nil and tostring(value) or ""
        form.autoValues[i] = value ~= "" and value or nil
        if current ~= value then form.fields[i]:SetText(value) end
    end
    for i, field in ipairs(schema) do put(i, function() return suggestValue(command, field, s) end) end
    if not s then return end
    if command == "assignment" then
        local kindIndex,costIndex=fieldIndex(schema,"kind"),fieldIndex(schema,"cost")
        form.derive=function(index)
            if index==kindIndex then
                derived(costIndex,addon.Rulesets.AssignmentCost(s,form.fields[kindIndex]:GetText()))
            end
        end
        form.derive(kindIndex)
    end
    if command == "ruleset" then
        local profileIndex = fieldIndex(schema, "profile")
        form.derive = function(index)
            if index ~= profileIndex then return end
            local profile = form.fields[index]:GetText()
            for name, value in pairs({price="full", minimum=10, window=30, decay=20}) do
                local i = fieldIndex(schema, name)
                local edit = form.fields[i]
                local locked = profile == "pwb" or profile == "capped" and name ~= "decay"
                if profile == "pwb" then edit:SetText(tostring(value)) end
                edit.readOnly = locked
                edit:EnableMouse(not locked); edit:EnableKeyboard(not locked)
                if locked then edit:ClearFocus() end
                for _, chip in ipairs(form.chips) do
                    if chip.edit == edit then chip:SetEnabled(not locked) end
                end
            end
            -- The loot method belongs to the PWB DKP Rules only; other profiles record "-" and cannot edit it.
            local methodIndex = fieldIndex(schema, "method")
            if methodIndex then
                local edit, locked = form.fields[methodIndex], profile ~= "pwb"
                if locked and edit:GetText() ~= "-" then edit:SetText("-") end
                edit.readOnly = locked
                edit:EnableMouse(not locked); edit:EnableKeyboard(not locked)
                if locked then edit:ClearFocus() end
                for _, chip in ipairs(form.chips) do
                    if chip.edit == edit then chip:SetEnabled(not locked) end
                end
            end
        end
        form.derive(profileIndex)
    end
    local runIndex, bossIndex = fieldIndex(schema, "run"), fieldIndex(schema, "boss")
    local runState = runIndex and s.runs and s.runs[form.fields[runIndex]:GetText()]
    if command == "boss" then
        put(bossIndex, function() local candidate = runState and pendingFor(runState); return candidate and candidate.boss end)
    elseif command == "open" or command == "drop" then
        put(bossIndex, function() return runState and latestBoss(runState) end)
    end
    if command == "boss" or command == "encounterconfirm" then
        put(fieldIndex(schema, "present"), function()
            if command == "encounterconfirm" then
                return confirmedCandidateNames(nextConfirmable(s))
            end
            local names = addon.Client.GroupCharacters()
            return #names > 0 and table.concat(names, ",") or nil
        end)
    end
    put(fieldIndex(schema, "killed"), function()
        local boss = bossIndex and tonumber(form.fields[bossIndex]:GetText())
        for _, candidate in ipairs(pendingEncounters) do
            if runState and candidate.raid == runState.raid and candidate.boss == boss then return candidate.killed end
        end
        return addon.Client.Clock()
    end)
    if command == "run" then
        local raidIndex = fieldIndex(schema, "raid")
        local function runName(key)
            local formatDate = type(date) == "function" and date or (type(os) == "table" and os.date)
            if not formatDate then return nil end
            local base = key .. "-" .. formatDate("%Y%m%d", addon.Client.Clock())
            local runs = s.runs or {}
            if not runs[base] then return base end
            for n = 2, 9 do if not runs[base .. "-" .. n] then return base .. "-" .. n end end
        end
        -- The first group this week is A; a raid already run this week suggests that group continuing.
        local function groupFor(key)
            local _, state = latestRun(s, function(runState) return runState.raid == key end)
            return state and state.group or "A"
        end
        local function deriveRun()
            local raid = raidIndex and form.fields[raidIndex]:GetText():match("^%s*(.-)%s*$")
            local info = raid and addon.Rules.RaidInfo(raid)
            local key = info and addon.Rules.RaidKey(raid)
            local ok, name = pcall(function() return key and runName(key) end)
            derived(fieldIndex(schema, "id"), ok and name or nil)
            derived(fieldIndex(schema, "group"), key and groupFor(key) or nil)
            derived(fieldIndex(schema, "evidence"), info and ("Built-in boss order: " .. table.concat(info.bosses, " > ")) or nil)
        end
        deriveRun()
        form.derive = function(i) if i == raidIndex then deriveRun() end end
    end
    if command == "open" or command == "opendrop" then
        local itemIndex, dropIndex = fieldIndex(schema, "item"), fieldIndex(schema, "id")
        local function currentItem()
            if itemIndex then return tonumber(form.fields[itemIndex]:GetText()) end
            local drop = dropIndex and s.drops and s.drops[form.fields[dropIndex]:GetText()]
            return drop and drop.item
        end
        local function derivePrice()
            local item = currentItem()
            derived(fieldIndex(schema, "price"), addon.Client.ItemPriceClass(item))
            derived(fieldIndex(schema, "kind"), addon.Client.ItemIsGear(item) and "gear" or nil)
        end
        derivePrice()
        form.derive = function(i) if i == itemIndex or i == dropIndex then derivePrice() end end
    end
    -- Adjust DKP previews the balance it would leave, so a cap refusal shows before Record.
    if command == "adjust" then
        local characterIndex, amountIndex = fieldIndex(schema, "character"), fieldIndex(schema, "amount")
        form.derive = function()
            local character = characterIndex and form.fields[characterIndex]:GetText():match("^%s*(.-)%s*$") or ""
            local id = s.characters[character]
            local a = id and s.accounts[id]
            if not a then form.note:SetText(form.baseNote or ""); return end
            local now = addon.Rules.Balance(a)
            local capOK, cap = pcall(addon.Rules.Cap, s, a)
            capOK = capOK and type(cap) == "number" and cap ~= math.huge
            local capText = capOK and (" (cap " .. cap .. ")") or ""
            local amount = amountIndex and tonumber(form.fields[amountIndex]:GetText())
            if not (amount and amount == math.floor(amount)) then
                form.note:SetText(character .. " has " .. now .. " DKP" .. capText .. ".")
                return
            end
            form.note:SetText(character .. ": " .. now .. " -> " .. (now + amount) .. " DKP" .. capText
                .. (capOK and now + amount > cap and ". Above the cap: Record will refuse this." or "."))
        end
    end
end

local function chipWidth(chip, text)
    local ok, width = pcall(function() return chip:GetFontString():GetStringWidth() end)
    if ok and type(width) == "number" and width > 0 and width < 400 then return math.ceil(width) + 20 end
    return 7 * #text + 20
end

local formError

local function chipButton(index)
    local chip = form.chips[index]
    if not chip then
        chip = CreateFrame("Button", nil, form, "UIPanelButtonTemplate")
        chip:SetScript("OnClick", function(self)
            if not self.edit or not form:IsShown() then return end
            local ok, value = pcall(function()
                if type(self.value) == "function" then return self.value(self.edit) end
                return self.value
            end)
            if not ok then formError(value); return end
            if value ~= nil then self.edit:SetText(tostring(value)) end
        end)
        form.chips[index] = chip
    end
    return chip
end

local RED = "|cffff6060"

local function markField(i, bad)
    if not form.invalid or not form.schema or not form.schema[i] then return end
    form.invalid[i] = bad or nil
    local label = fieldLabel(form.command, form.schema[i])
    form.labels[i]:SetText(bad and (RED .. "* |r" .. label) or label)
end

local function clearFormError()
    if not form then return end
    for i in pairs(form.invalid or {}) do markField(i, false) end
    form.invalid = {}
    form.errorText:SetText("")
end

-- Shows the problem next to the Record button, marks the offending fields and moves focus to the first.
function formError(message, invalid, quiet)
    message = tostring(message):gsub("^ERROR:%s*", "")
    if not quiet then report("ERROR: " .. message) end
    form.invalid = form.invalid or {}
    for _, i in ipairs(invalid or {}) do markField(i, true) end
    form.errorText:SetText(RED .. message .. "|r")
    if invalid and invalid[1] then form.fields[invalid[1]]:SetFocus() end
end

local function fieldNames(command, schema, indexes)
    local names = {}
    for _, i in ipairs(indexes) do names[#names + 1] = (fieldParts(command, schema[i])) end
    return table.concat(names, ", ")
end

local function createForm()
    form = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
    form:SetSize(550, 390)
    form:SetPoint("CENTER")
    form:SetClampedToScreen(true)
    form:SetFrameStrata("FULLSCREEN_DIALOG")
    form:EnableMouse(true)
    form:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32
    })
    addon.SolidWindow(form, "FULLSCREEN_DIALOG")
    addon.Dimmed(form)
    local close = CreateFrame("Button", nil, form, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)
    form.title = form:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
    form.title:SetPoint("TOPLEFT", 25, -25)
    form.note = form:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    form.note:SetPoint("TOPLEFT", 25, -50)
    form.note:SetJustifyH("LEFT")
    form.fields, form.labels, form.chips, form.explicit, form.invalid = {}, {}, {}, {}, {}
    form.errorText = form:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
    form.errorText:SetPoint("BOTTOMLEFT", 155, 14)
    form.errorText:SetJustifyH("LEFT")
    form.errorText:SetJustifyV("MIDDLE")
    form.errorText:SetHeight(56)
    for i = 1, 9 do
        local label = form:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
        label:SetJustifyH("LEFT")
        label:SetWordWrap(false)
        local edit = CreateFrame("EditBox", nil, form, "InputBoxTemplate")
        edit:SetSize(490, 25)
        edit:SetAutoFocus(false)
        edit:SetMaxLetters(2000)
        edit:SetScript("OnEscapePressed", function() form:Hide() end)
        edit:SetScript("OnEditFocusGained", function() form.focusIndex = i end)
        edit:SetScript("OnTextChanged", function()
            if form.invalid[i] then
                markField(i, false)
                if next(form.invalid) == nil then form.errorText:SetText("") end
            end
            -- Fields derived from this one (price from item, run name from raid) follow it until edited by hand.
            if form.derive and not form.deriving then
                form.deriving = true
                pcall(form.derive, i)
                form.deriving = false
            end
        end)
        edit:SetScript("OnTabPressed", function()
            local count = form.schema and #form.schema or 0
            for offset = 1, count do
                local nextField = form.fields[(i + offset - 1) % count + 1]
                if not nextField.readOnly then nextField:SetFocus(); break end
            end
        end)
        form.fields[i], form.labels[i] = edit, label
    end
    local apply = CreateFrame("Button", nil, form, "UIPanelButtonTemplate")
    apply:SetSize(120, 25)
    apply:SetPoint("BOTTOMLEFT", 25, 20)
    apply:SetText("Record")
    form.apply = apply
    apply:SetScript("OnClick", function()
        clearFormError()
        if form.contextRevision~=(ledger and ledger.contextRevision) then
            formError("Ledger context changed; reopen this form.")
            return
        end
        if form.guard then
            local ok,reason=pcall(form.guard)
            if not ok then formError(reason); return end
        end
        local characterField, checkerField = fieldIndex(form.schema, "character"), fieldIndex(form.schema, "checker")
        if characterField then formCharacter = form.fields[characterField]:GetText() end
        if checkerField and form.fields[checkerField]:GetText() == "-" and checkerRequired(form.command) then
            formError("Second officer required. Enter an uninvolved officer's full name.", {checkerField})
            return
        end
        local parts, missing, illegal, invalid = {form.command}, {}, {}, {}
        for i = 1, #form.schema do
            local value = form.fields[i]:GetText()
            -- Link alt names the player by any registered character; the journal still records the account.
            if form.command == "alt" and form.schema[i].name == "id" and ledger then
                local trimmed = value:match("^%s*(.-)%s*$")
                local s = ledger.state
                if not s.accounts[trimmed] and s.characters[trimmed] then value = s.characters[trimmed] end
            end
            if not value:match("%S") then
                missing[#missing + 1] = i
                invalid[#invalid + 1] = i
            elseif value:find("[|\r\n]") then
                illegal[#illegal + 1] = i
                invalid[#invalid + 1] = i
            end
            parts[#parts + 1] = value
        end
        if #invalid > 0 then
            local problems = {}
            if #missing > 0 then problems[#problems + 1] = "Fill in: " .. fieldNames(form.command, form.schema, missing) .. "." end
            if #illegal > 0 then
                problems[#problems + 1] = "Remove pipes and newlines from: "
                    .. fieldNames(form.command, form.schema, illegal) .. "."
            end
            formError(table.concat(problems, " "), invalid)
            return
        end
        lastError = nil
        if run(table.concat(parts, "|")) then
            form:Hide()
        elseif lastError then
            formError(lastError, nil, true)
        end
        updateStatus()
    end)
    -- New frames start visible; hiding it here lets the first Show dim the screen behind it.
    form:Hide()
end

-- presentation optionally renames the title, note and Record button; it never changes the recorded command.
local function openForm(command,prefill,guard,presentation)
    -- Guild setup starts the guild's one journal, so only the in-game Guild Master is offered it. The typed
    -- /cdkp setup|... command stays available as the deliberate fallback.
    if command == "setup" and not (ledger and ledger.practice) then
        addon.Check(addon.Client.IsGuildMaster() == true,
            "Only the in-game Guild Master sets up the guild. Raiders need no setup; officers copy the records with sync.")
    end
    -- The raid week is picked on a calendar instead of typed as server-time numbers.
    if command == "week" and weekPicker and not prefill and not presentation then
        if form then form:Hide() end
        weekPicker:Show(guard)
        return
    end
    local schema = formSchema(command)
    if not form then createForm() end
    if rankPicker then rankPicker:Hide() end
    if playerPicker then playerPicker:Hide() end
    form.command, form.schema, form.guard = command, schema, guard
    form.contextRevision=ledger and ledger.contextRevision
    local characterField = fieldIndex(schema, "character")
    formCharacter = characterField and (prefill and prefill[characterField]
        or suggestValue(command, schema[characterField], ledger and ledger.state)) or nil
    local spacing = #schema > 6 and 45 or 60
    local rows, anyChips = {}, false
    for i, field in ipairs(schema) do
        rows[i] = chipsFor(command, field)
        anyChips = anyChips or rows[i] ~= nil
    end
    local width = anyChips and 640 or 550
    local inner = width - 60
    form:SetSize(width, math.max(400, 175 + spacing * #schema))
    presentation = presentation or {}
    if command == "addbid" and ledger and addon.Rulesets.PWB(ledger.state) and not presentation.note then
        presentation.note = "Manual fallback for a bid you received now. The fixed deadline applies to every source; no late edits."
    end
    if command == "councilaward" and ledger and ledger.state.loot
        and ledger.state.loot.council and ledger.state.loot.council.mainSpecFirst == false then
        presentation.note = "Main and off spec compete together. Set the cost in whole DKP, at most the recipient's balance; "
            .."a second officer on another account checks it."
    end
    if command == "assignment" and ledger and not presentation.note then
        presentation.note = "Announce and independently approve the recipient before loot opens. Progression costs "
            ..addon.Rulesets.AssignmentCost(ledger.state,"progression").." DKP; resistance costs "
            ..addon.Rulesets.AssignmentCost(ledger.state,"resistance").." DKP. Neither can create debt."
    end
    form.derive = nil
    form.title:SetText((ledger and ledger.practice and "TEST MODE | " or "")
        ..(presentation.title or command=="lock" and "Lock tier permanently? Record confirms; close cancels."
        or (command=="snapshotcheck" and "Snapshot comparison (local only; no approval verification)"
        or formNames[command] or ("Record " .. command))))
    local applyWidth = presentation.apply and 170 or 120
    form.apply:SetText(presentation.apply or "Record")
    form.apply:SetSize(applyWidth, 25)
    form.note:SetWidth(inner)
    form.errorText:ClearAllPoints()
    form.errorText:SetPoint("BOTTOMLEFT", 35 + applyWidth, 14)
    form.errorText:SetWidth(inner - applyWidth - 10)
    form.errorText:SetText("")
    form.invalid = {}
    form.note:SetText(presentation.note or formNotes[command] or "")
    local used = 0
    for i = 1, 9 do
        local field, label, edit = schema[i], form.labels[i], form.fields[i]
        edit.readOnly = nil
        edit:EnableMouse(true); edit:EnableKeyboard(true)
        label:SetPoint("TOPLEFT", 25, -45 - i * spacing)
        label:SetWidth(inner)
        edit:SetPoint("TOPLEFT", 25, -64 - i * spacing)
        form.explicit[i] = prefill ~= nil and prefill[i] ~= nil
        edit:SetText(form.explicit[i] and tostring(prefill[i]) or "")
        if field then
            label:SetText(fieldLabel(command, field))
            label:Show()
            edit:Show()
            local editWidth = inner
            if rows[i] then
                local placed, total = {}, 0
                for k, option in ipairs(rows[i]) do
                    used = used + 1
                    local chip = chipButton(used)
                    chip:Enable()
                    chip:SetText(option[1])
                    local chipSize = chipWidth(chip, option[1])
                    chip:SetSize(chipSize, 22)
                    chip.value, chip.edit = option[2], edit
                    placed[k] = {chip, chipSize}
                    total = total + chipSize + (k > 1 and 4 or 0)
                end
                editWidth = math.max(200, inner - total - 10)
                local x = 25 + editWidth + 10
                for _, entry in ipairs(placed) do
                    entry[1]:ClearAllPoints()
                    entry[1]:SetPoint("TOPLEFT", x, -64 - i * spacing - 1)
                    entry[1]:Show()
                    x = x + entry[2] + 4
                end
            end
            edit:SetSize(editWidth, 25)
        else
            label:Hide()
            edit:Hide()
        end
    end
    for k = used + 1, #form.chips do form.chips[k].edit = nil; form.chips[k]:Hide() end
    form.derive, form.autoValues = nil, {}
    autoFill(command, schema)
    if not (presentation.note or formNotes[command]) then
        local filled = false
        for i = 1, #schema do if form.fields[i]:GetText() ~= "" then filled = true end end
        form.note:SetText(filled and "Suggestions are filled in. Check them, then press Record."
            or "Fill in the fields, then press Record.")
    end
    form.baseNote = form.note:GetText()
    if command == "adjust" and form.derive then pcall(form.derive) end
    form:Show()
    if #schema>0 then form.fields[1]:SetFocus() end
end

-- Shift-clicked links are parsed to an item ID; the raw link text is never stored.
local function insertItemLink(link)
    if not form or not form:IsShown() or not form.schema then return end
    local index
    for i, field in ipairs(form.schema) do
        if field.name == "item" or field.name == "items" then
            local edit = form.fields[i]
            local focused
            if type(edit.HasFocus) == "function" then focused = edit:HasFocus() else focused = form.focusIndex == i end
            if focused then index = i end
        end
    end
    if not index then return end
    local values = addon.Client.Read("item link", function() return link end)
    local id = values and type(values[1]) == "string" and values[1]:match("item:(%d+)")
    if not id then return end
    local edit = form.fields[index]
    local current = edit:GetText():match("^%s*(.-)[%s,]*$")
    if form.schema[index].name == "items" and current ~= "" then edit:SetText(current .. "," .. id)
    else edit:SetText(id) end
end

local homeYou, homeNow, nowButton, supportMenu, supportButton, finderButton
local primaries = {}

local function hasRole(name)
    if not ledger or not ledger.state.config then return false end
    return (pcall(addon.Rules.RequireRole, ledger.state, ledger.actor, name))
end

local function canOverview()
    if not ledger or not ledger.state.config then return false end
    return (pcall(addon.Rules.RequireOverview, ledger.state, ledger.actor))
end

local function duration(seconds)
    seconds = math.max(0, seconds)
    local days, hours = math.floor(seconds / 86400), math.floor(seconds % 86400 / 3600)
    if days > 0 then return days .. "d " .. hours .. "h" end
    return hours .. "h " .. math.floor(seconds % 3600 / 60) .. "m"
end

local function youLine()
    if not ledger then return "You: unknown - the DKP records can't be read; see Diagnostics." end
    if ledger.guildLock and not ledger.practice then return "Your DKP: not confirmed for this guild." end
    local s, actor = ledger.state, ledger.actor
    if not s.config then return "You: " .. actor .. " - no guild records on this PC; check the guild page for DKP." end
    local found, a, id = pcall(addon.Rules.Account, s, actor)
    if not found then return "You: " .. actor .. " - not listed in this copy; ask an officer." end
    local parts = {"You: " .. actor}
    local balanceOK, balance = pcall(addon.Rules.Balance, a)
    local points = balanceOK and (balance .. " DKP") or "DKP unreadable"
    if s.config then
        local capOK, cap = pcall(addon.Rulesets.CapText, s, a)
        if capOK and cap == "No cap" then points = points .. " (no cap)"
        elseif capOK and cap == "Unverified" then points = points .. " (cap: verify rank)"
        elseif capOK then points = points .. " (cap " .. cap .. ")" end
    end
    parts[#parts + 1] = points
    if s.config then
        local status = addon.Rules.Status(s, a)
        if status ~= "legacy" then
            parts[#parts + 1] = status == "full" and "Full member"
                or status == "trial" and "Trial" or "Membership unverified"
        end
    end
    if not addon.Auction.Active(s) then
        parts[#parts + 1] = "Weekly Need win: " .. (a.needs and next(a.needs) ~= nil and "yes (lower priority)" or "none")
    end
    if s.config and not addon.Auction.Active(s) then
        local needOK, canNeed = pcall(addon.Rules.CanNeed, s, a)
        if needOK and not canNeed then parts[#parts + 1] = "Need: not eligible yet" end
    end
    local roles = {}
    for _, entry in ipairs({{"leader", "Leader"}, {"officers", "Officer"}, {"lootmasters", "Loot Master"},
        {"raidleaders", "Raid leader"}}) do
        if hasRole(entry[1]) then roles[#roles + 1] = entry[2] end
    end
    local recent = addon.History.RecentDKP(ledger,id)
    return table.concat(parts, " | ") .. (recent and ("\nRecent DKP record: " .. recent) or "")
        .. (#roles > 0 and ("\nRoles: " .. table.concat(roles, ", ")) or "")
end

-- While this PC is a sync copy, the recorder's PC records. When the recorder dropped, a Loot Master may take over.
local function recorderState()
    local sync = syncNetwork and syncNetwork.sync
    if not sync or ledger.practice or sync.store.mode ~= "follow" then return nil end
    if not syncNetwork.enabled then
        return "Sync is off on this PC, so this copy doesn't update.", "Turn sync on", function() run("sync on") end
    end
    local names = table.concat(sync:RecorderCharacters(), ", ")
    if names == "" then names = "The recorder" end
    if sync:RecorderAway() == true then
        if hasRole("lootmasters") or hasRole("leader") then
            return names .. " left or disconnected. If they won't be back, take over recording.", "Take over",
                function() syncNetwork:ShowTakeover() end
        end
        return names .. " left or disconnected. A Loot Master takes over recording.", nil
    end
    return names .. " records; this PC keeps a live copy.", "Sync status", function() run("sync") end
end

-- Returns the single next step, an optional button label and its action. Nothing here writes.
local function nowState(context)
    syncPendingEncounters()
    if ledger and ledger.guildLock and not ledger.practice then
        return ledger.guildLock, "Guild records", function() run("guild") end
    end
    if not ledger or not canWrite then
        return "Read-only: writes are off.", "Why writes are off", function() run("diagnostics") end
    end
    local s = ledger.state
    if not s.config then
        local master = addon.Client.IsGuildMaster()
        if master == true then
            return "First step: record the guild setup (cap, leader and roles).", "Set up guild", function() run("raidstart") end
        end
        if master == nil then return "Checking your guild rank; only the Guild Master sets up the guild.", nil end
        return "Nothing to set up: raiders need no guild records here. Your DKP is on the guild page.", nil
    end
    local lm, officer, raidLead = hasRole("lootmasters"), hasRole("officers"), hasRole("raidleaders")
    if not (lm or officer or raidLead or hasRole("leader")) then
        if s.loot then return "Follow the Loot Master's call for this item. Check DKP in People.", nil end
        return "Wait for the Loot Master to announce an item. Check DKP in People.", nil
    end
    local copyText, copyLabel, copyAction = recorderState()
    if copyText then return copyText, copyLabel, copyAction end
    -- A membership-v1 journal refuses new DKP and loot, so the next step is the adoption, never a week or a roll.
    if ledger:WritesPaused() then
        if s.loot then
            local item = addon.Client.ItemName(s.loot.item, ledger.practice) or ("item #" .. tostring(s.loot.item))
            if lm then
                return "Loot is paused until the guild rules are adopted: cancel " .. item .. " first.", "Cancel item",
                    function() openForm("cancel") end
            end
            return "Loot is paused until the guild rules are adopted: a Loot Master cancels " .. item .. " first.", nil
        end
        if hasRole("leader") then
            return "New DKP and loot are paused until you switch to the new rules.", "Switch to new rules",
                function() openForm("adopt") end
        end
        return "New DKP and loot are paused until the guild leader switches to the new rules.", nil
    end
    local loot = s.loot
    if loot then
        local item = addon.Client.ItemName(loot.item, ledger.practice) or ("item #" .. tostring(loot.item))
        if not lm then
            if canOverview() then return "Loot in progress: " .. item .. ".", "Continue loot", function() run("distribution") end end
            return "Loot in progress: " .. item .. ".", nil
        end
        if loot.council then
            return "Review council answers for " .. item .. " and choose a recipient or the guild bank.",
                "Review answers", function() run("distribution") end
        elseif loot.auction and loot.stage == "collect" then
            return "Auction ready: announce " .. item .. " in raid, then open bidding.", "Continue auction",
                function() run("distribution") end
        elseif loot.auction and loot.stage == "bidding" then
            local ok, now = pcall(addon.Client.Clock)
            if ok and type(loot.deadline) == "number" and now >= loot.deadline then
                return "Bidding time ended for " .. item .. ". Review bids before recording them.", "Review bids",
                    function() run("distribution") end
            end
            return "Bidding is open for " .. item .. ". Wait for the timer, then review and record bids.",
                "Continue bidding", function() run("distribution") end
        end
        if loot.stage == "collect" then
            return item .. " is open: wait for choices, then press Start call.", "Continue loot", function() run("distribution") end
        elseif loot.stage == "rolling" then
            local ok, now = pcall(addon.Client.Clock)
            if ok and type(loot.deadline) == "number" and now >= loot.deadline then
                return "Roll time is over: close the call.", "Close call", function() run("close") end
            end
            return "Roll call running: enter each /roll you see in chat.", "Record roll", function() openForm("roll") end
        elseif loot.stage == "ready" then
            local claim = loot.winner and loot.claims[loot.winner]
            local winner = claim and claim.character
            return "Winner: " .. tostring(winner) .. ". Trade the item, then record the award.", "Award winner",
                function() openForm("award", {winner}) end
        elseif loot.stage == "disenchant" then
            if addon.Policy.Active(s) then
                return "Nobody can take it: record what the guild bank gets for it.", "Bank or disenchant", function() openForm("bank") end
            end
            return "No remaining claims: hand the item to the enchanter.", "Disenchant item", function() openForm("disenchant") end
        end
    end
    local v2 = addon.Policy.Active(s)
    for _, candidate in ipairs(pendingEncounters) do
        -- A kill credited by hand or by another officer keeps its capture, and a kill after the recorded week waits for
        -- the new week: skip both, so later kills or Start new week are offered. Under confirmed-v2 the kill offered
        -- here is the one encounterconfirm records (nextConfirmable).
        local skip = not addon.EncounterReview.InWeek(s, candidate) or addon.EncounterReview.Credited(s, candidate)
        local runId = not skip and latestRun(s, function(runState)
            return runState.raid == candidate.raid and not runState.bosses[candidate.boss]
        end)
        if runId then
            if v2 and officer then
                return candidate.name .. " killed: confirm who was present.", "Confirm boss",
                    function()
                        local present = candidate.groupComplete and table.concat(candidate.group or {}, ",") or nil
                        -- Record only the kill this form was opened for, even if a sync credits it meanwhile.
                        openForm("encounterconfirm", {runId, present}, function()
                            syncPendingEncounters()
                            addon.Check(nextConfirmable(ledger.state) == candidate, candidate.name
                                .. " is no longer the next kill to confirm. Close this form and check the Now line.")
                        end)
                    end
            elseif not v2 and lm then
                return candidate.name .. " killed: confirm who was present.", "Confirm boss",
                    function() openForm("boss", {runId, tostring(candidate.boss)}) end
            end
            return candidate.name .. " killed: " .. (v2 and "an officer" or "a Loot Master") .. " confirms the boss.", nil
        elseif raidLead and not skip then
            return candidate.name .. " killed, but no " .. candidate.raidName .. " run is recorded this week.", "Start run",
                function() openForm("run", {nil, candidate.raid}) end
        end
    end
    local clockOK, now = pcall(addon.Client.Clock)
    if not s.week or (clockOK and now >= s.week.finish) then
        if lm then return "A new raid week needs to start.", "Start new week", function() openForm("week") end end
        return "A Loot Master needs to start the new raid week.", nil
    end
    local fallback = addon.EncounterReview.Fallback(ledger.practice)
    if fallback and lm and latestRun(s) then
        return "Kills aren't captured automatically (" .. fallback .. ").", "Credit boss by hand",
            function() openForm("boss") end
    end
    if raidLead and not latestRun(s) then
        local okRaid, raid = pcall(addon.Client.CurrentRaid)
        if okRaid and raid then
            return "You are in " .. addon.Rules.RaidNames()[raid] .. " with no run recorded this week.", "Start run",
                function() openForm("run") end
        end
        if context == "distribution" then
            return "No run this week yet. Start run when the raid begins.", "Start run", function() openForm("run") end
        end
    end
    return "Ready." .. (clockOK and (" Week ends in " .. duration(s.week.finish - now) .. ".") or ""), nil
end

homeSignature = function()
    syncPendingEncounters()
    local parts = {tostring(canWrite), #pendingEncounters}
    if ledger then
        parts[#parts + 1] = #ledger.database.events
        parts[#parts + 1] = tostring(ledger.guildLock)
        parts[#parts + 1] = tostring(ledger.practice)
        parts[#parts + 1] = tostring(ledger.actor)
        parts[#parts + 1] = tostring(ledger.contextRevision)
        parts[#parts + 1] = ledger.state.loot and ledger.state.loot.stage or "-"
        if not ledger.state.config then parts[#parts + 1] = tostring(addon.Client.IsGuildMaster()) end
        local sync = syncNetwork and syncNetwork.sync
        if sync and sync.store.mode == "follow" then
            parts[#parts + 1] = "follow:" .. tostring(syncNetwork.enabled) .. ":" .. tostring(sync:RecorderAway() == true)
        end
    end
    local ok, now = pcall(addon.Client.Clock)
    if ok and type(now) == "number" and now == now then
        parts[#parts + 1] = math.floor(now / 3600)
        local loot = ledger and ledger.state.loot
        if loot and type(loot.deadline) == "number" then parts[#parts + 1] = now >= loot.deadline and "late" or "open" end
    end
    return table.concat(parts, ";")
end

refreshHome = function()
    if distribution and distribution.RefreshNow and distribution.panel and distribution.panel:IsShown() then
        pcall(distribution.RefreshNow)
    end
    if not (panel and homeNow and nowButton) then return end
    local signatureOK, signature = pcall(homeSignature)
    lastHomeSignature = signatureOK and signature or nil
    local ok = pcall(function()
        local x = 20
        for _, primary in ipairs(primaries) do
            if not primary.visible or primary.visible() then
                primary.button:ClearAllPoints()
                primary.button:SetPoint("TOPLEFT", homeNow, "BOTTOMLEFT", x-20, -16)
                primary.button:Show()
                x = x + (primary.width or 100) + 5
            else
                primary.button:Hide()
            end
        end
        finderButton:ClearAllPoints()
        finderButton:SetPoint("TOPLEFT", homeNow, "BOTTOMLEFT", x-20, -16)
        finderButton:Show()
        x=x+105
        supportButton:ClearAllPoints()
        supportButton:SetPoint("TOPLEFT", homeNow, "BOTTOMLEFT", x-20, -16)
        supportButton:Show()
        if refreshSupport then refreshSupport() end
        homeYou:SetText(youLine())
        local text, label, action = nowState()
        if ledger and ledger.practice then
            text = "TEST MODE: " .. text
            if not label then label, action = "Test report", function() run("testreport") end end
        end
        homeNow:SetText("Now: " .. text)
        nowButton.action = action
        if label then nowButton:SetText(label); nowButton:Show() else nowButton:Hide() end
    end)
    if not ok then
        homeNow:SetText("Home status unavailable; use Records > Ledger summary.")
        nowButton.action = nil
        nowButton:Hide()
    end
end

local function act(action)
    local ok, reason = pcall(action)
    if not ok then report("ERROR: " .. tostring(reason)); display("ERROR: " .. tostring(reason)) end
    updateStatus()
    refreshHome()
    if followUp then followUp:Refresh() end
    if input then input:ClearFocus() end
end

local function toggleMenu(menu, anchor)
    if menu:IsShown() then menu:Hide(); return end
    if anchor then
        menu:ClearAllPoints()
        menu:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, -2)
    end
    if menu==supportMenu and refreshSupport then refreshSupport() end
    menu:Show()
end

local function createMenu(name, width, height)
    local menu = CreateFrame("Frame", name, panel, "BackdropTemplate")
    menu:SetSize(width, height)
    menu:SetFrameStrata("FULLSCREEN_DIALOG")
    menu:EnableMouse(true)
    menu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 }
    })
    addon.SolidWindow(menu, "FULLSCREEN_DIALOG")
    menu:Hide()
    return menu
end

local function menuButton(menu, label, x, y, action)
    local b = CreateFrame("Button", nil, menu, "UIPanelButtonTemplate")
    b:SetSize(120, 22)
    b:SetPoint("TOPLEFT", x, y)
    b:SetText(label)
    b:SetScript("OnClick", function() menu:Hide(); act(action) end)
    return b
end

local function runCommand(name) return function() run(name) end end
local function formCommand(name) return function() openForm(name) end end

local ACTIONS = {
    {label="Set up guild",terms="setup guild first raid start",guildMaster=true,action=runCommand("raidstart")},
    {label="Review boss attendance",terms="attendance kill encounter boss",pending=true,action=runCommand("encounters")},
    {label="Open guild roster",terms="roster guild rank mapping role roles",action=runCommand("roster")},
    {label="Start raid",terms="raid start new run",overview=true,action=runCommand("raidstart")},
    {label="Raid check",terms="raid check consumables flask food elixir potion addon version who has ready",
        action=runCommand("raidcheck")},
    {label="Check sync status",terms="sync connection transport replica recorder",overview=true,action=runCommand("sync")},
    {label="Start a new week",terms="reset weekly week calendar",role="lootmasters",setup=true,week=true,action=formCommand("week")},
    {label="Credit a missed boss by hand",terms="boss kill credit manual missed attendance",role="lootmasters",setup=true,
        action=formCommand("boss")},
    {label="Open People",terms="dkp standings points balances players people alts main roles teams",
        action=runCommand("standings")},
    {label="Ledger summary",terms="state journal current guild ledger",overview=true,action=runCommand("state")},
    {label="Raid summary",terms="handoff snapshot base all history",overview=true,action=runCommand("handoff")},
    {label="Snapshot identity",terms="snapshot sha256 export local check",overview=true,action=runCommand("snapshot")},
    {label="Open Records",terms="history records journal audit timeline raid helper reconcile",overview=true,action=runCommand("history")},
    {label="Open loot & attendance",terms="raid drops roster attendance dashboard",overview=true,action=runCommand("overview")},
    {label="Open Raid night",terms="loot item roll award distribution raid night capture drops void",overview=true,action=runCommand("distribution")},
    {label="Post-raid summary",terms="raid end after raid summary",overview=true,action=runCommand("postraid")},
    {label="Review officer attention",terms="attention pending errors review",action=runCommand("attention")},
    {label="Open guild checkup",terms="checkup missing optional identity",action=runCommand("checkup")},
    {label="Export records",terms="export backup journal",overview=true,action=runCommand("export")},
    {label="Export CSV",terms="export csv spreadsheet",overview=true,action=runCommand("export|csv")},
    {label="Export JSON",terms="export json data",overview=true,action=runCommand("export|json")},
    {label="Export handoff CSV",terms="handoff since check csv",overview=true,action=runCommand("handoff|csv")},
    {label="Open loot item",terms="open item loot price",role="lootmasters",write=true,emptyLoot=true,
        action=formCommand("open")},
    {label="Invite player to open item",terms="invite loot popup bid item",role="lootmasters",write=true,openLoot=true,
        action=formCommand("invite")},
    {label="Host popups",terms="host popup connect player",role="lootmasters",write=true,noPractice=true,
        action=runCommand("host")},
    {label="Publish popup",terms="publish popups send choice",role="lootmasters",write=true,noPractice=true,
        hosting=true,action=runCommand("publish")},
    {label="Stop popups",terms="network off stop popup disconnect",role="lootmasters",write=true,noPractice=true,
        action=runCommand("networkoff")},
    {label="Record raid penalty",terms="penalty late absent consumables",role="officers",raidTools=true,penalty=true,
        action=formCommand("raidpenalty")},
    {label="Special loot assignment",terms="legendary progression resistance gear",role="officers",pwb=true,
        action=formCommand("assignment")},
    {label="Change loot method",terms="loot rules council cap bid",role="leader",emptyLoot=true,
        action=function() settings:Show("guild") end},
    {label="Toggle minimap button",terms="minimap button show hide",action=runCommand("minimap")}
}
local actionFinder, actionSearch, actionHint, actionRows

local function actionReason(entry)
    if not ledger then return "Your records can't be read on this PC." end
    if entry.guildMaster and not ledger.state.config and addon.Client.IsGuildMaster() ~= true then
        return "Only the in-game Guild Master sets up the guild."
    end
    if entry.setup and not ledger.state.config then return "Set up the guild first." end
    if entry.role and not hasRole(entry.role) then
        local label = entry.role == "officers" and "Officer" or entry.role == "leader" and "Guild leader"
            or "Loot Master"
        return "Requires the " .. label .. " role."
    end
    if entry.write and not canWrite then return disabledReason or "This PC cannot record guild changes." end
    if entry.noPractice and ledger.practice then return "Popup sharing is unavailable in TEST MODE." end
    if entry.pwb and not addon.Rulesets.PWB(ledger.state) then return "Only available with the council or silent-bid rules." end
    if entry.raidTools and not addon.Rulesets.RaidTools(ledger.state) then return "Choose a current loot method in Guild rules." end
    local options=addon.Rulesets.Options(ledger.state)
    if entry.penalty and options and not options.penaltiesEnabled and not options.consumablesEnabled then
        return "Reviewed penalties are disabled in Guild rules."
    end
    if entry.v2 and not addon.Rulesets.V2(ledger.state) then return "Only available with DKP Rules version 2." end
    if entry.emptyLoot and ledger.state.loot then return "Finish the open item in Raid night first." end
    if entry.openLoot and not ledger.state.loot then return "Open an item in Raid night first." end
    if entry.hosting and not (network and network.enabled and network.session
        and network.session.ledger == ledger) then return "Host popups first." end
    if entry.overview and not canOverview() then return "Needs the guild leader, Loot Master or raid leader role." end
    if entry.pending and #pendingEncounters == 0 then return "No kill waiting; Credit boss by hand still works." end
    if entry.week and ledger.state.week then
        local ok, now = pcall(addon.Client.Clock)
        local week = ledger.state.week
        if ok and now >= week.start and now < week.finish then
            return "This week ends " .. addon.FormatTime(week.finish) .. "; start the next one then."
        end
    end
end

local function refreshActionFinder()
    if not (actionFinder and actionSearch and actionRows) then return end
    local query=actionSearch:GetText():lower():match("^%s*(.-)%s*$")
    local used,total=0,0
    for _,entry in ipairs(ACTIONS) do
        local haystack=(entry.label.." "..entry.terms):lower()
        if query=="" or haystack:find(query,1,true) then
            total=total+1
            if used<#actionRows then
                used=used+1
                local row=actionRows[used]
                local reason=actionReason(entry)
                row.button:SetText(entry.label)
                row.button.action=entry.action
                row.button.reason=reason
                row.button.available=not reason
                row.button:SetEnabled(not reason)
                row.button:Show()
                row.note:SetText(reason or "Opens it; nothing is saved until you press Record.")
                row.note:Show()
            end
        end
    end
    for index=used+1,#actionRows do
        actionRows[index].button.action=nil
        actionRows[index].button:Hide()
        actionRows[index].note:Hide()
    end
    actionHint:SetText(used==0 and "No matching action. Try roster, attendance, reset or history."
        or total>used and ("Showing "..used.." of "..total.." matches; refine the search.")
        or "Choose an action to open it. Forms still require their normal review and confirmation.")
end

local function showActionFinder()
    if not actionFinder then
        actionFinder=CreateFrame("Frame","CappedDKPActionFinder",UIParent,"BackdropTemplate")
        actionFinder:SetSize(480,490); actionFinder:SetPoint("CENTER"); actionFinder:SetClampedToScreen(true)
        actionFinder:SetFrameStrata("FULLSCREEN_DIALOG"); actionFinder:EnableMouse(true)
        actionFinder:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
        addon.MajorWindow(actionFinder)
        addon.Preferences.Attach(actionFinder,"actions",480,490,report)
        if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPActionFinder" end
        local close=CreateFrame("Button",nil,actionFinder,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
        local title=actionFinder:CreateFontString(nil,"OVERLAY",addon.Font("NormalLarge"))
        title:SetPoint("TOPLEFT",22,-24); title:SetText("Find an action")
        actionSearch=CreateFrame("EditBox",nil,actionFinder,"InputBoxTemplate")
        actionSearch:SetSize(425,27); actionSearch:SetPoint("TOPLEFT",25,-62)
        actionSearch:SetAutoFocus(false); actionSearch:SetMaxLetters(80)
        actionSearch:SetScript("OnEscapePressed",function() actionSearch:ClearFocus() end)
        actionHint=actionFinder:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
        actionHint:SetPoint("TOPLEFT",25,-100); actionHint:SetWidth(425); actionHint:SetJustifyH("LEFT")
        actionRows={}
        for index=1,8 do
            local y=-130-(index-1)*43
            local b=CreateFrame("Button",nil,actionFinder,"UIPanelButtonTemplate")
            b:SetSize(425,24); b:SetPoint("TOPLEFT",25,y)
            b:SetScript("OnClick",function()
                if b.reason then actionHint:SetText(b.reason)
                elseif b.action then actionFinder:Hide(); act(b.action) end
            end)
            local note=actionFinder:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            note:SetPoint("TOPLEFT",29,y-25); note:SetWidth(420); note:SetJustifyH("LEFT")
            -- One line only: a second line would sit under the next button.
            note:SetWordWrap(false)
            actionRows[index]={button=b,note=note}
        end
        actionSearch:SetScript("OnTextChanged",refreshActionFinder)
        actionSearch:SetScript("OnEnterPressed",function()
            for _,row in ipairs(actionRows) do
                if row.button:IsShown() and row.button.available then
                    actionFinder:Hide(); act(row.button.action); return
                end
            end
        end)
    end
    syncPendingEncounters()
    actionSearch:SetText("")
    refreshActionFinder()
    addon.FocusWindow(actionFinder)
    actionFinder:Show()
    actionSearch:SetFocus()
end

local function show()
    if panel then panel:Show(); refreshHome(); return end
    panel = CreateFrame("Frame", "CappedDKPConsole", UIParent, "BackdropTemplate")
    panel:SetSize(740, 560)
    panel:SetPoint("CENTER")
    panel:SetFrameStrata("DIALOG")
    panel:SetMovable(true)
    panel:SetClampedToScreen(true)
    panel:EnableMouse(true)
    panel:RegisterForDrag("LeftButton")
    panel:SetScript("OnDragStart", panel.StartMoving)
    panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
    if type(UISpecialFrames) == "table" then
        UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPConsole"
    end
    panel:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32,
        insets = { left = 10, right = 10, top = 10, bottom = 10 }
    })
    addon.StyledWindow(addon.SolidWindow(panel, "DIALOG"))
    titleText = panel:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
    titleText:SetPoint("TOPLEFT", 20, -20)
    statusText = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    statusText:SetPoint("TOPLEFT", 20, -42)
    statusText:SetWidth(680)
    local elapsed = 0
    panel:SetScript("OnUpdate", function(_, delta)
        elapsed = elapsed + delta
        if elapsed < 0.2 then return end
        elapsed = 0
        updateStatus()
    end)
    local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)
    supportMenu = createMenu("CappedDKPSupportMenu", 205, 230)
    supportMenu:SetPoint("TOPLEFT", 20, -156)
    local supportTitle = supportMenu:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
    supportTitle:SetPoint("TOPLEFT", 12, -12)
    supportTitle:SetText("Support")
    local supportItems = {
        {label="Help", action=runCommand("help"), visible=function() return true end},
        {label="Diagnostics", action=runCommand("diagnostics"), visible=function() return true end},
        {label="Test mode", action=runCommand("testmode"), visible=function() return not (ledger and ledger.practice) end},
        {label="Group test", action=runCommand("grouptest"), visible=function() return groupTest~=nil end},
        {label="Test report", action=runCommand("testreport"), visible=function() return ledger and ledger.practice end},
        {label="Practice step", action=function()
            local step=addon.Practice.Step(ledger)
            addon.Check(step,"This practice scenario has no extra step")
            openForm(step.command,step.prefill)
        end, visible=function() return addon.Practice.Step(ledger)~=nil end},
        {label="Exit test", action=runCommand("testmode|off"), visible=function() return ledger and ledger.practice end}
    }
    for _, item in ipairs(supportItems) do
        item.button=menuButton(supportMenu,item.label,12,0,item.action)
    end
    refreshSupport=function()
        local row=0
        for _, item in ipairs(supportItems) do
            if item.visible() then
                item.button:ClearAllPoints()
                item.button:SetPoint("TOPLEFT",12,-30-row*26)
                item.button:Show()
                row=row+1
            else
                item.button:Hide()
            end
        end
        supportMenu:SetSize(205,math.max(76,row*26+48))
    end
    panel:SetScript("OnHide", function() supportMenu:Hide() end)
    -- Two lines: who you are and your DKP, then your roles, so neither is cut off.
    homeYou = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    homeYou:SetPoint("TOPLEFT", statusText, "BOTTOMLEFT", 0, -6)
    homeYou:SetWidth(700)
    homeYou:SetJustifyH("LEFT")
    homeYou:SetWordWrap(true)
    homeNow = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    homeNow:SetPoint("TOPLEFT", homeYou, "BOTTOMLEFT", 0, -8)
    homeNow:SetWidth(535)
    homeNow:SetJustifyH("LEFT")
    homeNow:SetWordWrap(true)
    nowButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    nowButton:SetSize(150, 24)
    nowButton:SetPoint("TOPLEFT", homeNow, "TOPRIGHT", 10, 3)
    nowButton:SetScript("OnClick", function()
        local action = nowButton.action
        if action then act(action) end
    end)
    nowButton:Hide()
    local function primary(label, visible, action, width, main)
        local b = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
        b:SetSize(width or 100, main and 26 or 24)
        b:SetText(label)
        if main and type(b.SetNormalFontObject) == "function" then b:SetNormalFontObject("GameFontNormalLarge") end
        b:SetScript("OnClick", function() act(action) end)
        primaries[#primaries + 1] = {button = b, visible = visible, width = width or 100}
        return b
    end
    -- Raid night is where officers spend the raid, so it comes first and stands out.
    primary("Raid",nil,function() run(canOverview() and "distribution" or "raidstart") end,120,true)
    primary("People",nil,runCommand("standings"),110)
    primary("Records",canOverview,runCommand("history"),110)
    primary("Settings",nil,runCommand("settings"),110)
    finderButton=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
    finderButton:SetSize(100,24); finderButton:SetText("Find action")
    finderButton:SetScript("OnClick",function() showActionFinder() end)
    supportButton=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
    supportButton:SetSize(80,24); supportButton:SetText("Support")
    supportButton:SetScript("OnClick",function() toggleMenu(supportMenu,supportButton) end)
    local scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
    outputScroll=scroll
    scroll:SetPoint("TOPLEFT", primaries[1].button, "BOTTOMLEFT", 0, -8)
    scroll:SetPoint("BOTTOMRIGHT", -40, 98)
    output = CreateFrame("EditBox", nil, scroll)
    output:SetMultiLine(true)
    output:SetMaxLetters(0)
    output:SetAutoFocus(false)
    output:SetFontObject(addon.FontObject("Highlight"))
    output:SetWidth(660)
    output:SetHeight(340)
    output:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    output:SetScript("OnTextChanged", function(self)
        local rows = 0
        for line in (self:GetText() .. "\n"):gmatch("(.-)\n") do
            rows = rows + math.max(1, math.ceil(#line / 55))
        end
        self:SetHeight(math.max(340, rows * 24))
    end)
    scroll:SetScrollChild(output)
    outputLabel = panel:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
    outputLabel:SetPoint("BOTTOMLEFT", 25, 56)
    outputLabel:SetWidth(540)
    outputLabel:SetJustifyH("LEFT")
    outputLabel:SetWordWrap(false)
    local copyButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    outputCopy = copyButton
    copyButton:SetSize(110, 22)
    copyButton:SetPoint("BOTTOMRIGHT", -20, 52)
    copyButton:SetText("Select all")
    copyButton:SetScript("OnClick", function()
        output:SetFocus()
        output:HighlightText()
        outputLabel:SetText("Everything is selected: press Ctrl+C to copy it.")
    end)
    local hint = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    outputHint=hint
    hint:SetPoint("BOTTOMLEFT", 25, 78)
    hint:SetText("Type a command and press Enter (help lists them). To copy, press Select all, then Ctrl+C.")
    input = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
    input:SetPoint("BOTTOMLEFT", 25, 20)
    input:SetPoint("BOTTOMRIGHT", -110, 20)
    input:SetHeight(28)
    input:SetAutoFocus(false)
    input:SetMaxLetters(8000)
    input:SetScript("OnEnterPressed", function(self)
        run(self:GetText())
        self:ClearFocus()
        refreshHome()
    end)
    input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    local runButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    commandButton=runButton
    runButton:SetSize(80, 25)
    runButton:SetPoint("BOTTOMRIGHT", -20, 21)
    runButton:SetText("Run")
    runButton:SetScript("OnClick", function() act(function() run(input:GetText()) end) end)
    local welcome=(ledger and not ledger.state.config)
        and ("No guild DKP records on this PC. That's normal for raiders: your DKP and loot are on the guild page, "
            ..addon.GUILD_PAGE.." (DKP & loot tab).\n"
            .."Item popups: each time you log in, type /cdkp follow| and the Loot Master's full name the officers post.\n"
            .."Officers and Loot Masters: /cdkp sync follow| and the recorder's full name copies the guild's records to this PC. "
            .."The in-game Guild Master sets up the guild once from the Now line.")
        or ("Use People to browse members; select one and press Actions (or right-click) for what you can do.\n"
            .."Settings contains your toggles. Drag the bottom-right corner to resize.")
    welcome=welcome..(disabledReason and "\n\n"..disabledReason or "")
    display(welcome.."\n\n"..addon.NativeTested,"report",welcome)
    addon.Preferences.Attach(panel,"console",740,560,report)
    refreshPresentation()
    updateStatus()
    refreshHome()
end

refreshPresentation=function()
    if not output then return end
    local debug=addon.Preferences.DebugEnabled()
    if debug then input:Show(); commandButton:Show() else input:ClearFocus(); input:Hide(); commandButton:Hide() end
    updateFooter()
    if lastOutput then display(lastOutput.message,lastOutput.kind,lastOutput.brief) end
    updateStatus(); refreshHome()
end

-- Status comes first, so hovering answers "where do I stand" before explaining the clicks.
local function minimapStatus()
    local lines = {}
    if not ledger then return lines end
    local s = ledger.state
    local id = s.characters and s.characters[ledger.actor]
    local a = id and s.accounts and s.accounts[id]
    if a then
        local ok, balance = pcall(addon.Rules.Balance, a)
        if ok then lines[#lines + 1] = "Your DKP: " .. balance end
    end
    if s.week and type(s.week.finish) == "number" then
        lines[#lines + 1] = "Week ends " .. addon.FormatTime(s.week.finish)
    end
    local ok, text = pcall(nowState)
    if ok and type(text) == "string" and text ~= "" then lines[#lines + 1] = "Now: " .. text end
    return lines
end

local minimapButton
local MINIMAP_ICON = "Interface\\AddOns\\CappedDKP\\Media\\Icon"
local angleOf = math.atan2 or math.atan

local function placeMinimapButton()
    local angle = math.rad(addon.Preferences.Minimap().angle)
    local radius = 80
    local width = addon.Client.Read("Minimap.GetWidth", Minimap.GetWidth, Minimap)
    if width and type(width[1]) == "number" and width[1] >= 40 and width[1] <= 2000 then
        radius = width[1] / 2 + 10
    end
    minimapButton:ClearAllPoints()
    minimapButton:SetPoint("CENTER", Minimap, "CENTER", math.cos(angle) * radius, math.sin(angle) * radius)
end

local function dragMinimapButton(self)
    local ok, reason = pcall(function()
        local cursor, why = addon.Client.Read("GetCursorPosition", GetCursorPosition)
        addon.Check(cursor, why)
        local center, centerWhy = addon.Client.Read("Minimap.GetCenter", Minimap.GetCenter, Minimap)
        addon.Check(center, centerWhy)
        local scale, scaleWhy = addon.Client.Read("Minimap.GetEffectiveScale", Minimap.GetEffectiveScale, Minimap)
        addon.Check(scale, scaleWhy)
        for _, value in ipairs({cursor[1], cursor[2], center[1], center[2]}) do
            addon.Check(type(value) == "number" and value == value and math.abs(value) <= 100000,
                "Readable cursor and minimap coordinates required")
        end
        addon.Check(type(scale[1]) == "number" and scale[1] >= 0.01 and scale[1] <= 100,
            "Readable minimap scale required")
        local x, y = cursor[1] / scale[1] - center[1], cursor[2] / scale[1] - center[2]
        if x == 0 and y == 0 then return end
        addon.Preferences.Minimap().angle = math.deg(angleOf(y, x)) % 360
        placeMinimapButton()
    end)
    if not ok then
        self:SetScript("OnUpdate", nil)
        report("Minimap button drag stopped: " .. tostring(reason) .. ". DKP history unchanged.")
    end
end

local function createMinimapButton()
    if type(Minimap) ~= "table" then return end
    local prefs = addon.Preferences.Minimap()
    minimapButton = CreateFrame("Button", "CappedDKPMinimapButton", Minimap)
    local b = minimapButton
    b:SetSize(31, 31)
    b:SetFrameStrata("MEDIUM")
    b:SetFrameLevel(8)
    b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    b:RegisterForDrag("LeftButton")
    b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
    for _, layer in ipairs({
        {"BACKGROUND", "Interface\\Minimap\\UI-Minimap-Background", 24, "CENTER"},
        {"ARTWORK", MINIMAP_ICON, 20, "CENTER"},
        {"OVERLAY", "Interface\\Minimap\\MiniMap-TrackingBorder", 53, "TOPLEFT"},
    }) do
        local texture = b:CreateTexture(nil, layer[1])
        texture:SetSize(layer[3], layer[3])
        texture:SetPoint(layer[4])
        texture:SetTexture(layer[2])
    end
    b:SetScript("OnClick", function(_, mouseButton)
        local raidNight = distribution and distribution.panel
        if mouseButton == "RightButton" then
            show()
            run("raidstart")
        elseif raidNight and raidNight:IsShown() then
            raidNight:Hide()
        elseif panel and panel:IsShown() then
            panel:Hide()
        elseif not (canOverview() and run("distribution")) then
            show()
        end
        updateStatus()
    end)
    -- Hover help is presentation only, so a tooltip failure is ignored rather than reported every hover.
    b:SetScript("OnEnter", function(self)
        if type(GameTooltip) ~= "table" then return end
        pcall(function()
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:SetText("PwB Loot")
            for _, line in ipairs(minimapStatus()) do GameTooltip:AddLine(line, 1, 0.82, 0, true) end
            GameTooltip:AddLine("Left-click: Raid night (officers) or the main panel", 1, 1, 1)
            GameTooltip:AddLine("Right-click: raid start checklist", 1, 1, 1)
            GameTooltip:AddLine("Drag: move around the minimap", 1, 1, 1)
            GameTooltip:AddLine("/cdkp minimap hides or shows this button", 1, 1, 1)
            GameTooltip:Show()
        end)
    end)
    b:SetScript("OnLeave", function()
        if type(GameTooltip) == "table" then pcall(GameTooltip.Hide, GameTooltip) end
    end)
    b:SetScript("OnDragStart", function(self) self:SetScript("OnUpdate", dragMinimapButton) end)
    b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
    placeMinimapButton()
    if prefs.hide then b:Hide() else b:Show() end
end

setMinimapVisible=function(visible)
    addon.Check(minimapButton,"Minimap button unavailable on this client; use /cdkp or the AddOns menu. Setting unchanged.")
    addon.Check(type(visible)=="boolean","Minimap setting must be on or off")
    addon.Preferences.Minimap().hide=not visible
    if visible then minimapButton:Show() else minimapButton:Hide() end
end
function toggleMinimapButton()
    local ok, reason = pcall(function()
        local prefs = addon.Preferences.Minimap()
        setMinimapVisible(prefs.hide)
        report(prefs.hide and "Minimap button hidden; /cdkp minimap shows it again. DKP history unchanged."
            or "Minimap button shown; drag it to move it around the minimap.")
    end)
    if not ok then report("ERROR: " .. tostring(reason)) end
end

-- Lists PwB Loot under the game's Options > AddOns. That page only opens the addon; every setting
-- stays in the addon's own windows. Not shown when the client has no Settings API.
local optionsCategory
local function registerOptionsCategory()
    if optionsCategory or type(Settings) ~= "table" or type(Settings.RegisterCanvasLayoutCategory) ~= "function"
        or type(Settings.RegisterAddOnCategory) ~= "function" then return end
    local page = CreateFrame("Frame", "CappedDKPOptionsPage")
    page:Hide()
    local heading = page:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
    heading:SetPoint("TOPLEFT", 16, -16)
    heading:SetText("PwB Loot")
    local about = page:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    about:SetPoint("TOPLEFT", heading, "BOTTOMLEFT", 0, -10)
    about:SetWidth(520); about:SetJustifyH("LEFT")
    about:SetText("Guild DKP, loot and raid tools. All settings are in the addon's own window.")
    local function action(label, y, command)
        local button = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
        button:SetSize(200, 26); button:SetPoint("TOPLEFT", about, "BOTTOMLEFT", 0, y)
        button:SetText(label)
        button:SetScript("OnClick", function()
            local ok, why = pcall(SlashCmdList.CAPPEDDKP, command)
            if not ok then report("ERROR: " .. tostring(why)) end
        end)
    end
    action("Open PwB Loot", -16, "")
    action("Open settings", -50, "settings")
    local hint = page:CreateFontString(nil, "OVERLAY", addon.Font("Disable"))
    hint:SetPoint("TOPLEFT", about, "BOTTOMLEFT", 0, -92)
    hint:SetText("/cdkp, the minimap button and the AddOns menu open it too.")
    local category = Settings.RegisterCanvasLayoutCategory(page, "PwB Loot")
    addon.Check(category ~= nil, "the game returned no options category")
    Settings.RegisterAddOnCategory(category)
    optionsCategory = category
    addon.NativeUI.options = "listed"
end

local function initialize()
    clientStatus = addon.Client.Inspect()
    canWrite = clientStatus.canWrite
    if not canWrite then
        disabledReason = "Writes disabled: " .. table.concat(clientStatus.issues, "; ")
        report(disabledReason)
    end
    addon.Guilds.Login(clientStatus.actor)
    addon.Preferences.Initialize(report)
    addon.ApplyFrameStyle()
    addon.EncounterReview.Initialize(report)
    addon.WipeLog.Initialize(report)
    syncPendingEncounters()
    if CappedDKP_DB == nil then CappedDKP_DB = { version = 1, events = {} } end
    if clientStatus.actor then
        local ok, result = pcall(function()
            return addon.Ledger.New(addon.Storage.Unpack(CappedDKP_DB), clientStatus.actor,
                addon.Client.Clock, addon.Dispatcher.New(report))
        end)
        if ok then
            ledger = result
            CappedDKP_DB = ledger.database
            ledger.requireCurrentPolicy = true
            ledger.dispatcher:Subscribe(function(event)
                if addon.Preferences.DebugEnabled() then
                    report((ledger.practice and "TEST MODE: temporary entry " or "Saved entry ")
                        .. event.id .. " (" .. event.kind .. ") locally.")
                end
                if distribution then
                    local notified,reason=pcall(distribution.PostWinnerSelected,distribution,event)
                    if not notified then
                        report("Entry saved. Winner announcement unavailable: "..tostring(reason)
                            .."; check raid chat and announce manually.")
                    end
                end
                refreshHome()
                if followUp then followUp:Refresh() end
                if raidHelper then raidHelper:Refresh() end
                if event.kind=="award" and not ledger.practice and distribution then
                    if overview and overview.panel and overview.panel:IsShown() then
                        local refreshed,refreshReason=pcall(overview.Refresh,overview)
                        if not refreshed then
                            report("Award recorded. Overview refresh failed: "..tostring(refreshReason))
                        end
                    end
                    local ok,reason=pcall(distribution.PostAwardCommitted,distribution,event)
                    if not ok then
                        report("Award recorded. Post-commit announcement prompt unavailable: "..tostring(reason))
                    end
                end
            end)
            syncNetwork = addon.SyncUI.New(ledger, clientStatus, report)
        else
            canWrite, clientStatus.canWrite = false, false
            clientStatus.issues[#clientStatus.issues + 1] = "Journal replay failed; database preserved unchanged"
            report("ERROR replaying database (preserved unchanged): " .. tostring(result))
        end
        network = addon.ParticipationUI.New(ledger,clientStatus,report)
        records = addon.RecordsUI.New(ledger,report)
        history = addon.HistoryUI.New(ledger,clientStatus,report,records:Page("journal"),
            function(context) records:Show("timeline",context) end)
        standings = addon.StandingsUI.New(ledger,report,function(accountID)
            if records then records:Show("journal",accountID and {accountID=accountID} or nil) end
        end,clientStatus,openForm,function(command) return run(command) end)
        followUp=addon.FollowUpUI.New(ledger,clientStatus,report,
            function(name) run(name) end,function(name,prefill) openForm(name,prefill) end,
            function(context) if records then records:Show("journal",context) end end,
            function() return syncNetwork and syncNetwork.sync end)
        lootCapture=addon.LootCapture.New(ledger,clientStatus,report)
        overview = addon.OverviewUI.New(ledger,clientStatus,report,function(command,character)
            openForm(command,{character})
        end,function() run("history") end,function(runID,id)
            addon.Check(distribution,"Raid night unavailable; see Diagnostics")
            distribution:ShowDrop(runID,id)
        end,lootCapture)
        timeline=addon.TimelineUI.New(ledger,clientStatus,report,records:Page("timeline"))
        raidHelper=addon.RaidHelperUI.New(ledger,clientStatus,report,function(name,prefill) openForm(name,prefill) end,
            records:Page("reconciliation"))
        records:SetViews(history,timeline,raidHelper)
        rollCapture=addon.RollCapture.New(ledger,report)
        if ledger then
            addon.ChatClaims.New(ledger,clientStatus,report)
            addon.AuctionBids.New(ledger,clientStatus,report)
            addon.CouncilAnswers.New(ledger,clientStatus,report)
        end
        distribution=addon.DistributionUI.New(ledger,clientStatus,report,run,openForm,rollCapture,
            function() return syncNetwork and syncNetwork.sync end,{
                capture=lootCapture,
                now=function()
                    local text,label,action=nowState("distribution")
                    if ledger and ledger.practice then text="TEST MODE: "..text end
                    return text,label,action and function() act(action) end
                end,
                menu=function() show(); refreshHome(); updateStatus() end,
                groupJoined=function() return groupTest and groupTest:Joined() or {} end
            })
        lootCapture:SetOnChange(function()
            if distribution.panel and distribution.panel:IsShown() then distribution:Refresh() end
            if overview.panel and overview.panel:IsShown() then overview:Refresh() end
        end)
        if ledger then
            ledger.chatClaims:SetOnChange(function()
                if distribution.panel and distribution.panel:IsShown() then distribution:Refresh() end
            end)
            ledger.auctionBids:SetOnChange(function()
                if distribution.panel and distribution.panel:IsShown() then distribution:Refresh() end
            end)
            ledger.councilAnswers:SetOnChange(function()
                if distribution.panel and distribution.panel:IsShown() then distribution:Refresh() end
            end)
            groupTest=addon.GroupTestUI.New(ledger,clientStatus,report,{
                enter=function(candidate)
                    addon.Practice.Enter(ledger,candidate)
                    resetContext()
                    if practicePanel then practicePanel:Hide() end
                    updateStatus(); refreshHome()
                end,
                exit=function()
                    addon.Practice.Exit(ledger)
                    resetContext()
                    updateStatus(); refreshHome()
                end,
                sync=function() return syncNetwork end,
                popups=function() return network end,
                rollCapture=rollCapture,
                run=function(command) return run(command) end
            })
        end
        rollCapture:SetOnChange(function()
            if distribution.panel and distribution.panel:IsShown() then distribution:Refresh() end
            if settings then settings:Refresh() end
        end)
    else
        report("ERROR: Character identity unavailable. Database preserved; no writes enabled.")
    end
    addon.Guilds.onChange = function()
        updateStatus()
        refreshHome()
    end
    addon.Guilds.Attach(ledger)
    raidStart=addon.RaidStart.New(ledger,clientStatus,network,report,run,openForm)
    weekPicker=addon.WeekUI.New(ledger,clientStatus,report,function(command)
        lastError=nil
        local recorded=run(command)
        return recorded==true,lastError and lastError:gsub("^ERROR:%s*","")
    end)
    settings=addon.Settings.New(ledger,clientStatus,report,openForm,run,{
        rollCapture=rollCapture,minimapAvailable=function() return minimapButton~=nil end,
        setMinimap=setMinimapVisible,onChange=refreshPresentation
    })
    roster=addon.RosterUI.New(ledger,clientStatus,report,openForm,function(accountID)
        if records then records:Show("journal",{accountID=accountID}) end
    end)
    -- Needs no ledger: it answers the raid leader's raid check even on a raider's client without guild records.
    raidCheck=addon.RaidCheckUI.New(clientStatus,report,{offline=function() return addon.Practice.Offline(ledger) end})
    SLASH_CAPPEDDKP1 = "/cdkp"
    SlashCmdList.CAPPEDDKP = function(command)
        if command == "minimap" then toggleMinimapButton(); return end
        -- Officers land on Raid night; everyone else (and /cdkp home) gets the console.
        if not (command and command:match("%S")) and canOverview() and run("distribution") then return end
        show()
        if command == "hide" then panel:Hide(); return end
        if command and command:match("%S") and command ~= "home" then run(command) end
        updateStatus()
    end
    _G.CappedDKP_OnAddonCompartmentClick=function()
        show()
        run("raidstart")
    end
    local optionsOK, optionsReason = pcall(registerOptionsCategory)
    if not optionsOK then
        addon.NativeUI.options = "not listed"
        addon.NoteIssue("optionsCategory", "Options > AddOns entry unavailable: " .. tostring(optionsReason)
            .. ". Use /cdkp, the minimap button or the AddOns menu.")
    end
    if type(hooksecurefunc)=="function" and type(ChatEdit_InsertLink)=="function" then
        pcall(hooksecurefunc,"ChatEdit_InsertLink",function(link) pcall(insertItemLink,link) end)
    end
    local minimapOK, minimapReason = pcall(createMinimapButton)
    if not minimapOK then
        if minimapButton then pcall(minimapButton.Hide, minimapButton) end
        minimapButton = nil
        report("Minimap button unavailable: " .. tostring(minimapReason) .. ". Use /cdkp or the AddOns menu.")
    end
    if addon.Preferences.DebugEnabled() then
        report("Loaded on " .. tostring(clientStatus.version) .. ". Partly tested in game (see Diagnostics). /cdkp raidstart for guided preflight.")
    end
end

local decayError
local function applyResetDecay()
    if not ledger or not canWrite or ledger.practice or ledger.guildLock then return end
    local s = ledger.state
    if not addon.Rules.RoleSource(s, ledger.actor, "lootmasters") then return end
    if s.writer then
        if s.characters[ledger.actor] ~= s.writer.account then return end
    elseif not addon.Rules.RoleSource(s, ledger.actor, "leader") then return end
    if syncNetwork and syncNetwork.sync.store.mode == "follow" then return end
    local ok, id = pcall(ledger.ApplyResetDecay, ledger)
    if not ok then
        local message = "ERROR weekly decay is waiting: " .. tostring(id)
        if message ~= decayError then report(message) end
        decayError = message
    else
        decayError = nil
        if id then
            report("Weekly decay recorded for " .. ledger.database.events[id].result.resets .. " server reset(s).")
        end
    end
end

local frame = CreateFrame("Frame")
local decayElapsed = 0
frame:SetScript("OnUpdate", function(_, elapsed)
    decayElapsed = decayElapsed + elapsed
    if decayElapsed < 1 then return end
    decayElapsed = 0
    addon.Guilds.Refresh()
    applyResetDecay()
end)
frame:RegisterEvent("ADDON_LOADED")
frame:SetScript("OnEvent", function(_, event, ...)
    local loaded=select(1,...)
    if event == "ADDON_LOADED" and loaded == addonName then
        frame:UnregisterEvent("ADDON_LOADED")
        frame:RegisterEvent("PLAYER_LOGIN")
    elseif event == "PLAYER_LOGIN" then
        frame:UnregisterEvent("PLAYER_LOGIN")
        initialize()
        applyResetDecay()
    elseif event == "PLAYER_LOGOUT" then
        local ok, outbox = pcall(addon.Outbox.Build, ledger, CappedDKP_DB, addon.Client.Clock)
        CappedDKP_Export = ok and outbox or {format = addon.Outbox.FORMAT, version = addon.Outbox.VERSION,
            unavailable = "Outbox failed: " .. tostring(outbox)}
        if ok and not outbox.unavailable then
            local packed, database, raw = pcall(addon.Storage.Pack, CappedDKP_DB)
            if packed then
                CappedDKP_DB = database
                if raw > 0 then report(raw .. " legacy/large events saved in their original table form.") end
            else
                report("Compact save failed; original journal retained: " .. tostring(database))
            end
        end
    elseif event == "GUILD_ROSTER_UPDATE" then
        addon.LearnClasses(ledger)
        addon.Client.RosterUpdated()
        -- The Guild Master check waits for the guild roster, so a fresh client re-reads it here.
        if ledger and not ledger.state.config and refreshHome then pcall(refreshHome) end
    elseif event == "INITIAL_CLUBS_LOADED" or event == "PLAYER_GUILD_UPDATE" then
        addon.Guilds.Refresh()
    elseif event == "ENCOUNTER_END" then
        local id,name,difficulty,groupSize,success=...
        local values={id,name,difficulty,groupSize,success}
        -- In a group test any dungeon or raid boss credits the next test boss; nothing reaches the live ledger.
        if ledger and addon.Practice.Networked(ledger) then
            if groupTest then groupTest:Encounter(id,name,difficulty,groupSize,success) end
            return
        end
        if ledger and ledger.guildLock and not ledger.practice then return end
        if not ledger or not canWrite or ledger.practice then return end
        local function missed(message)
            addon.EncounterReview.SetFallback(message)
            report(message.." Credit the boss by hand.")
            refreshHome()
        end
        if type(issecretvalue)~="function" then missed("Boss kill unreadable (no secret-value guard)."); return end
        for index=1,5 do
            local ok,secret=pcall(issecretvalue,values[index])
            if not ok or secret then missed("Boss kill result was hidden by the game."); return end
        end
        if success==0 or success==false then
            local clockOK,seen=pcall(addon.Client.Clock)
            if not clockOK then return end
            local recorded,saved,why=pcall(addon.WipeLog.Record,id,name,seen,false)
            if not recorded then report("Wipe note failed: "..tostring(saved))
            elseif saved==false and why and not tostring(why):find("already") and not tostring(why):find("not a known") then
                report("Wipe not noted: "..tostring(why)) end
            return
        end
        if success~=1 and success~=true then return end
        local match=addon.Rules.MatchEncounter(name)
        if not match then missed("Killed boss "..tostring(name).." is not in the known Forever boss list."); return end
        local clockOK,killed=pcall(addon.Client.Clock)
        if not clockOK then missed("Boss kill seen but the clock was unreadable."); return end
        local raidName=addon.Rules.RaidNames()[match.raid]
        local group=addon.Client.GroupRosterSnapshot()
        local candidate={id=id,name=name,raid=match.raid,raidName=raidName,
            boss=match.boss,killed=killed,group=group.characters,groupComplete=group.complete,
            groupIssue=group.issue,members=group.members or {}}
        local added, result = addon.EncounterReview.Add(candidate, ledger.state, false)
        local reason = type(result) == "string" and result or nil
        if not added and reason and reason:find("session%-only") then
            addon.EncounterReview.SetVolatile(candidate)
        elseif not added and reason ~= "Encounter candidate already captured" then
            missed(reason or "Boss kill was not captured.")
            return
        end
        addon.EncounterReview.SetFallback(nil)
        syncPendingEncounters()
        report(name.." killed. Confirm who was present to credit DKP (Raid night shows Confirm boss)."
            ..(reason and reason:find("session%-only") and " Kept for this session only: no active raid week." or ""))
        refreshHome()
    end
end)
addon.EncounterReview.detection=addon.SafeRegisterEvent(frame,"ENCOUNTER_END","officer-confirmed encounter detection")
addon.SafeRegisterEvent(frame,"GUILD_ROSTER_UPDATE","guild roster freshness for rank role sync")
addon.SafeRegisterEvent(frame,"INITIAL_CLUBS_LOADED","guild records isolation")
addon.SafeRegisterEvent(frame,"PLAYER_GUILD_UPDATE","guild records isolation")
addon.SafeRegisterEvent(frame,"PLAYER_LOGOUT","upload companion outbox")
