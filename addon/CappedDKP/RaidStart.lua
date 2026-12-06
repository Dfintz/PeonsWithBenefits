-- SPDX-License-Identifier: Apache-2.0
-- Original read-only raid checklist and guided forms; never certifies native compatibility.
local _,addon=...
local R={}
local pages={"Setup","People","Raid","Diagnostics"}
local function permitted(ledger,name)
    if not ledger then return false end
    return pcall(addon.Rules.RequireRole,ledger.state,ledger.actor,name)
end
local function bossFallback(ledger)
    local reason=ledger and addon.EncounterReview and addon.EncounterReview.Fallback(ledger.practice) or nil
    return reason and (tostring(reason):gsub("%.+$","")) or nil
end
-- The role each recording step's rule checks, or "overview" for the raid windows. The rules still decide; this
-- only greys a button out before a click that could only fail.
local NEEDS={week="lootmasters",boss="lootmasters",["roster|members"]="lootmasters",run="raidleaders",
    raidnight="raidleaders",nightend="raidleaders",raidtier="leader",adopt="leader",distribution="overview",overview="overview"}
local ROLE_TEXT={lootmasters="Loot Master",raidleaders="raid leader",leader="guild leader"}
local ADD_ROLES=". The guild leader adds roles in People > Roles & teams"
-- Recording steps a membership-v1 journal pauses until the guild leader adopts the guild rules.
local PAUSABLE={week=true,boss=true,run=true,raidnight=true,nightend=true,raidtier=true}
function R.ActionReason(ledger,command,status)
    local need=NEEDS[command]
    if ledger and ledger.guildLock and not ledger.practice and (command=="setup" or command=="snapshotcheck"
        or need and need~="overview") then return ledger.guildLock end
    if not need then return nil end
    if not ledger then return "Your records can't be read on this PC" end
    if not ledger.state.config then return "Set up the guild first (step 1)" end
    if need=="overview" then
        if pcall(addon.Rules.RequireOverview,ledger.state,ledger.actor) then return nil end
        return "Needs the guild leader, Loot Master or raid leader role"..ADD_ROLES
    end
    if not permitted(ledger,need) then return "Needs the "..ROLE_TEXT[need].." role"..ADD_ROLES end
    if status and not status.canWrite then return "Recording is off on this PC; see Diagnostics" end
    -- The adoption rule needs an idle journal; the pause still allows the cancel that makes it idle.
    if command=="adopt" and ledger.state.loot then return "Cancel item #"..tostring(ledger.state.loot.item).." in Raid night first" end
    if PAUSABLE[command] and ledger:WritesPaused() then
        return "Paused until the guild leader switches to the new rules (Settings > Guild rules)"
    end
end
-- Manual boss credit only appears while automatic kill capture cannot be relied on. A third entry is the reason
-- the button is disabled right now: a missing role first, then anything else.
function R.PageActions(ledger,page,status)
    local s=ledger and ledger.state
    local function gated(list)
        for _,action in ipairs(list) do action[3]=R.ActionReason(ledger,action[2],status) or action[3] end
        return list
    end
    if page==1 then
        if not (s and s.config) then
            if addon.Client.IsGuildMaster()~=true then return {{"Guild roster","roster"}} end
            return gated({{"Guild setup","setup"},{"Guild roster","roster"}})
        end
        if ledger:WritesPaused() and permitted(ledger,"leader") then
            return gated({{"Switch to new rules","adopt"},{"Settings","settings"},{"Guild roster","roster"}})
        end
        return {{"Settings","settings"},{"Guild roster","roster"}}
    elseif page==2 then
        return gated({{"People","standings"},{"Add people","roster|members"},{"Raid check","raidcheck"}})
    elseif page==3 then
        local ok,now=pcall(addon.Client.Clock)
        local active=ok and s and s.week and now>=s.week.start and now<s.week.finish
        if s and addon.Rulesets.UsesNights(s) then
            return gated({{"Start new week","week",active and ("Week active until "..addon.FormatTime(s.week.finish)) or nil},
                {"Plan raid night","raidnight"},{"Start run","run"},{"Raid night","distribution"},{"Finish raid night","nightend"}})
        end
        local list={{"Start new week","week",active and ("Week active until "..addon.FormatTime(s.week.finish)) or nil},
            {"Start run","run"},{"Raid night","distribution"},{"Loot & attendance","overview"}}
        if bossFallback(ledger) then list[#list+1]={"Credit boss by hand","boss"} end
        return gated(list)
    end
    local list={{"Diagnostics","diagnostics"}}
    -- Above the in-game hashing limit a comparison can only fail; Diagnostics points to the offline check instead.
    local fits=ledger and not ledger.practice and pcall(function()
        addon.Check(#ledger:ExportJSON()<=addon.Snapshot.SizeLimit(),"too large")
    end)
    if fits then list[#list+1]={"Snapshot check","snapshotcheck"} end
    return list
end
local roleLabels={{"leader","guild leader"},{"officers","officer"},{"lootmasters","Loot Master"},{"raidleaders","raid leader"}}
local function thisWeek(s,run)
    return run and s.week and s.runs[run] and s.runs[run].week==s.week.start
end
-- Read-only "ready to raid" summary. Each unmet prerequisite names one action; the first becomes
-- the single next step. It never records, enforces or certifies anything.
function R.Readiness(ledger,status)
    local ready={items={},pages={}}
    -- Each item remembers the step it belongs to, so later steps can show their own lines and what is still open.
    local section=4
    local function item(mark,text,step)
        ready.items[#ready.items+1]="["..mark.."] "..text
        ready.pages[#ready.items]=section
        if step and mark~="x" and not ready.next then ready.next=step end
    end
    if ledger and ledger.guildLock and not ledger.practice then
        item(" ",ledger.guildLock,{text=ledger.guildLock,label="Guild records",command="guild",page=1})
        return ready
    elseif status.canWrite and ledger then item("x","This PC can record changes")
    else
        item(" ","Recording is OFF on this PC",
            {text="Open Diagnostics to see why this PC can't record changes",label="Diagnostics",command="diagnostics",page=4})
    end
    local s=ledger and ledger.state
    if not s then item(" ","Journal unavailable; database preserved unchanged"); return ready end
    section=1
    if not s.config then
        local master=addon.Client.IsGuildMaster()
        if master==true then
            item(" ","Guild setup: guild roles not recorded",
                {text="Record guild setup; new journals start with Loot Council defaults",label="Guild setup",command="setup",page=1})
        else
            -- Raiders never record anything; officers copy the guild's journal from the recorder with sync.
            item("x",master==nil and "Guild records: none on this PC (checking your guild rank)"
                or "Guild records: none on this PC; raiders don't need them")
            ready.next={text="Nothing to prepare here. Your DKP is on the guild page: "..addon.GUILD_PAGE
                .." Officers: copy the guild's records with /cdkp sync follow| and the recorder's full name."}
            return ready
        end
    elseif not s.config.membershipPolicy then
        item(" ","Rules: legacy policy still active",
            {text="Cancel any unfinished item, export a backup, then adopt the policy in Settings",label="Settings",command="settings",page=1})
    else item("x","Guild setup recorded ("..(addon.Rulesets.Options(s) and addon.Rulesets.Label(s)
        or addon.Rulesets.PWB(s) and "no balance cap" or "cap "..tostring(s.config.cap))..")") end
    if ledger:WritesPaused() then
        -- The guild leader gets the adoption form itself; an open item has to be cancelled first, which the pause allows.
        local step
        if s.loot then
            step={text="Cancel item #"..tostring(s.loot.item).." in Raid night first; the pause refuses its award. "
                .."Then the guild leader switches to the new rules",label="Raid night",command="distribution",page=3}
        elseif permitted(ledger,"leader") then
            step={text="Switch to new rules (export a backup first). The form changes nothing until you press Record",
                label="Switch to new rules",command="adopt",page=1}
        else
            step={text="The guild leader must "..addon.Policy.ADOPT_STEP,label="Settings",command="settings|guild",page=1}
        end
        item(" ","Rules: Old rules; new DKP and loot are paused until the guild leader switches to the new rules",step)
    end
    if addon.Rulesets.PWB(s) then
        if not s.pwbTier then
            item(" ","Raid tier: not declared",{text="Record the real tier start and declared specs",
                label="Declare raid tier",command="raidtier",page=1})
        else item("x","Raid tier: "..s.pwbTier.name) end
    end
    if s.config then
        local held={}
        for _,role in ipairs(roleLabels) do if permitted(ledger,role[1]) then held[#held+1]=role[2] end end
        if #held>0 then
            item("x","Your roles: "..table.concat(held,", "))
            -- Whoever records the night presses every button on one PC, so a missing role shows up here first.
            local missing={}
            for _,need in ipairs({{"raidleaders","Raid leader (Start run)"},{"officers","Officer (Confirm boss)"},
                {"lootmasters","Loot Master (loot)"}}) do
                if not permitted(ledger,need[1]) then missing[#missing+1]=need[2] end
            end
            if #missing>0 then
                item("!","To record a whole raid night this character also needs: "..table.concat(missing,", ")
                    ..". The guild leader adds roles in People > Roles & teams (Rank roles or Roles by hand)")
            end
        else
            item(" ","This character has no guild role",
                {text="Ask the guild leader to give you a role in People > Roles & teams; you cannot record raid changes yet"})
        end
    end
    section=2
    if not s.config then item(" ","People: available after guild setup")
    elseif not pcall(addon.Rules.RequireOverview,s,ledger.actor) then
        item("?","People: the count needs a guild leader, raid leader or Loot Master role")
    else
        local accounts=0
        for _,a in pairs(s.accounts) do if not a.departed then accounts=accounts+1 end end
        if accounts==0 then
            item(" ","People: nobody registered yet",
                {text="Add each player once from the guild list; their other characters link to them as alts",
                    label="Add people",command="roster|members",page=2})
        else item("x","People: "..accounts.." registered") end
    end
    section=3
    local ok,now=pcall(addon.Client.Clock)
    ready.clockOK,ready.now=ok,now
    if not ok then item("?","Week: current clock unavailable; see step 3")
    elseif not s.week then
        item(" ","Week: raid week not started",
            {text="Start the raid week at the weekly reset",label="Start new week",command="week",page=3})
    elseif not (now>=s.week.start and now<s.week.finish) then
        item(" ","Week: the recorded week has ended",
            {text="Start the new raid week",label="Start new week",command="week",page=3})
    else
        ready.reset=ledger:WeeklyResetCheck(s.week)
        if ready.reset.available and not ready.reset.matches then
            item(" ","Week: the weekly reset doesn't match; recording that needs it is paused",
                {text="Check the reset with officers, then record the reset the game reports",label="Start new week",command="week",page=3})
        else item("x","Week: active until "..addon.FormatTime(s.week.finish)) end
    end
    local run=s.runs and addon.Overview.LatestRun(s)
    if addon.Rulesets.UsesNights(s) then
        local open=false
        for _,night in pairs(s.raidNights or {}) do
            if not night.finished and s.week and night.week==s.week.start then open=true end
        end
        if not open then item(" ","Raid night: no open plan",
            {text="Review the expected roster and scheduled start",label="Plan raid night",command="raidnight",page=3}) end
        local current=run and s.runs[run]
        local night=current and s.raidNights and s.raidNights[current.night]
        if not night or night.finished then run=nil end
    end
    if not run then
        item(" ","Run: none yet",{text="Start the run for tonight's raid",label="Start run",command="run",page=3})
    elseif not thisWeek(s,run) then
        item(" ","Run: the latest run ("..run..") is from an earlier week",
            {text="Start this week's run",label="Start run",command="run",page=3})
    else
        local r=s.runs[run]
        item("x","Run: "..run.." | "..(addon.Rules.RaidNames()[r.raid] or r.raid).." | group "..r.group)
    end
    local fallback=bossFallback(ledger)
    if fallback and thisWeek(s,run) then
        item("!","Kills: automatic capture can't be used ("..fallback..")",
            {text="Credit a missed boss by hand",label="Credit boss by hand",command="boss",page=3})
    end
    if s.loot then
        item("!","Loot: item #"..s.loot.item.." is still open ("..s.loot.stage..")",
            {text="Finish or cancel item #"..s.loot.item.." in Raid night",label="Raid night",command="distribution",page=3})
    else item("x","Loot: nothing open") end
    section=2
    local pending,holds=0,0
    for _,credit in pairs(s.pendingCredits or {}) do if not credit.settled then pending=pending+1 end end
    for _,finding in pairs(s.penalties or {}) do
        if finding.pendingPolicy and not finding.overturned then holds=holds+1 end
    end
    if pending>0 or holds>0 then
        item("!","Holds: "..pending.." unsettled credits, "..holds.." policy holds; see step 2")
    end
    ready.next=ready.next or {text="Ready. Boss kills are picked up automatically; open Raid night when loot drops",
        label="Raid night",command="distribution",page=3}
    return ready
end
local function runLines(s,line)
    local run=addon.Overview.LatestRun(s)
    if not run then line("Current run: none yet. Start run fills in the raid, name, group and boss order."); return end
    local r=s.runs[run]
    local count,total=0,(s.raids[r.raid] and s.raids[r.raid].count) or 0
    for _ in pairs(r.bosses) do count=count+1 end
    line("Current run: "..run.." | "..(addon.Rules.RaidNames()[r.raid] or r.raid).." | group "..r.group
        .." | bosses credited "..count.."/"..total..(thisWeek(s,run) and "" or " (earlier week)"))
end
function R.Report(ledger,status,network,page,ready)
    addon.Check(pages[page],"Unknown raid-start step")
    ready=ready or R.Readiness(ledger,status)
    local lines={"Step "..page.."/4 - "..pages[page]}
    if ledger and ledger.practice then
        table.insert(lines, 1, "TEST MODE - practice data only, not a real check")
    end
    local function line(text) lines[#lines+1]=text end
    for _,issue in ipairs(status.issues or {}) do line("BLOCKED: "..issue) end
    if page==1 then
        line("\nREADY TO RAID?")
        for _,entry in ipairs(ready.items) do line(entry) end
    else
        -- Step 1 holds the whole checklist; later steps show their own lines and anything still open.
        local done,shown=0,{}
        for index,entry in ipairs(ready.items) do
            local finished=entry:sub(1,3)=="[x]"
            if finished then done=done+1 end
            if not finished or ready.pages[index]==page then shown[#shown+1]=entry end
        end
        line("\nREADY TO RAID? "..done.." of "..#ready.items.." checks done (full list on step 1)")
        for _,entry in ipairs(shown) do line(entry) end
    end
    line("NEXT: "..ready.next.text)
    local s=ledger and ledger.state
    if page==1 then
        line("\nSETUP")
        if s and (addon.Rulesets.PWB(s) or addon.Rulesets.Options(s)) then
            line(addon.Rulesets.Describe(s))
        else
        if s and s.config then
            line("Balance cap: "..s.config.cap.." | Guild leader: "..s.config.leader)
            line(not s.config.membershipPolicy
                and "Blocked: old rules. Cancel any open item, export a backup, then adopt the new rules in Settings."
                or ledger:WritesPaused()
                and "Paused: new DKP and loot wait until the guild leader switches to the new rules (Settings > Guild rules)."
                or "Full members: cap 280, may go down to -100. Trials: cap 100, never below 0.")
        else line("Not set up yet. The guild leader records the balance cap and who holds each role.") end
        if s and addon.Auction.Active(s) then
            line(addon.Auction.Describe(s))
        elseif s and s.config then
            line("Item prices are automatic from the item type (Need / Greed):")
            line("  weapon 100 / 20, trinket 75 / 15, everything else 50 / 10.")
            line("  Tier tokens are 75 / 15: the Loot Master picks Token when opening one.")
            if s.tier then
                line("An older price list ("..s.tier.name..") is still recorded; items opened without a price use it.")
            end
        end
        end
        if ledger then
            line("\nWHY - full rule summary (reference only; the checklist above is what to do now):")
            line(addon.Policy.Report(ledger))
        end
    elseif page==2 then
        line("\nPEOPLE")
        local allowed=s and pcall(addon.Rules.RequireOverview,s,ledger.actor)
        if not allowed then
            line("Roster summary requires a guild leader, raid leader or Loot Master role.")
        else
            local characters,accounts,departed=0,0,0
            for _ in pairs(s.characters) do characters=characters+1 end
            for _,a in pairs(s.accounts) do
                accounts=accounts+1
                if a.departed then departed=departed+1 end
            end
            line("Registered: "..characters.." characters / "..accounts.." players"
                ..(departed>0 and (" ("..departed.." departed)") or ""))
            if addon.Policy.Active(s) then
                local unknown, pending, held = 0, 0, 0
                for id, a in pairs(s.accounts) do
                    if not a.departed and not addon.Policy.Known(a) then unknown=unknown+1 end
                    if addon.Policy.Pending(s, id) then held=held+1 end
                end
                for _, credit in pairs(s.pendingCredits or {}) do
                    if not credit.settled then pending=pending+1 end
                end
                line("Rank not verified: "..unknown.." players | Held earnings: "..pending.." for "..held.." players")
                line("Held players get no paid loot until an officer verifies their rank and releases the earnings.")
            end
        end
        line("\nAdd people registers each person once from the guild list; Link as alt adds their other characters.")
        line("In People, select a player and press Actions to link another character or pick the main,")
        line("whose guild rank decides Full or Trial. Alts share one DKP balance, so never add their rows together.")
    elseif page==3 then
        line("\nRAID")
        local ok,now=ready.clockOK,ready.now
        if ok==nil then ok,now=pcall(addon.Client.Clock) end
        if not ok then line("Blocked: the current clock can't be read: "..tostring(now))
        elseif s and s.week then
            local active=now>=s.week.start and now<s.week.finish
            line("Raid week: "..addon.FormatTime(s.week.start).." -> "..addon.FormatTime(s.week.finish)
                ..(active and " (active)" or " (not active: start the new week)"))
            local reset=ready.reset or ledger:WeeklyResetCheck(s.week)
            line(not reset.available and (ledger.practice and ("Weekly reset check: "..tostring(reset.reason))
                    or "Weekly reset: the game doesn't report it here, so the recorded week is used.")
                or (reset.matches and "Weekly reset matches the recorded week."
                    or "Blocked: the weekly reset doesn't match; recording that needs it stays paused."))
        else line("Raid week: not started. Start new week picks the reset date on a calendar.") end
        if s then runLines(s,line) end
        local fallback=bossFallback(ledger)
        line(fallback and ("Boss kills: automatic capture can't be used ("..fallback.."). Credit boss by hand records them.")
            or "Boss kills: picked up automatically; confirm who was present to credit DKP.")
        if s and s.loot then
            local offers,responses=0,0
            for id in pairs(s.loot.offers or {}) do
                offers=offers+1
                if s.loot.claims[id] then responses=responses+1 end
            end
            local stages={collect="waiting for choices",rolling="rolling",ready="winner chosen",disenchant="no claims left"}
            line("Open item: "..(addon.Client.ItemName(s.loot.item,ledger.practice) or ("#"..s.loot.item))
                .." ("..(stages[s.loot.stage] or tostring(s.loot.stage)).."). Popups answered: "..responses.." of "..offers..".")
        end
        local session=network and network.session
        local hosting=network and network.enabled and session and session.ledger==ledger and ledger~=nil
        line("Popups: "..(hosting and "hosting popups (delivery not checked)" or "not hosting popups"))
    else
        line("\nDIAGNOSTICS - this PC")
        line("Not yet tested in WoW: Forever. The scores you enter and the items you hand over are what count.")
        line("Game: "..tostring(status.version or "?").." / build "..tostring(status.build or "?")
            .." / interface "..tostring(status.interface or "?"))
        line("Startup checks: "..(status.canWrite and "passed (this is not an in-game test)" or "failed, so recording is OFF"))
        line(ledger and ("Records loaded: "..#ledger.database.events) or "Records: can't be read; saved data is kept as it is")
        line(ledger and ledger.practice and ("Test mode name: "..ledger.actor)
            or "You are recorded as: "..(status.actor or "unknown"))
        if ledger then line("\n"..addon.Snapshot.Report(ledger)) end
        line("Players' addon versions: unknown. Ask them, and run the two-PC test.")
        line("Roles recorded here allow actions in the addon; they don't show who leads or loots in game.")
        line("\nIN-GAME TEST - every step below stays unchecked until you see it work in the game.")
        line("Test on a spare account, or back up SavedVariables with WoW closed first.")
        line("Don't record test setups, credits or awards in the real guild records.")
        line("\n[ ] LOAD: the game loads the addon. Forever builds from 70291 are documented to read \"Game: forever\" in the TOC; check interface 16001 and write down the exact build. Older builds are not checked.")
        line("[ ] UI: /cdkp, this window, Raid night and Loot & attendance open without Lua errors.")
        line("[ ] SAVE: note the number of records and the test DKP, then /reload; both must match exactly.")
        line("[ ] LOGOUT: after logging out and back in, the same records and settings are there.")
        line("[ ] ITEM: item names and icons appear, also for items the game hasn't loaded yet; the tooltip shows the automatic price.")
        line("[ ] KILLS: a real boss kill appears as Confirm boss; Credit boss by hand stays hidden unless capture fails.")
        line("[ ] CAPTURE: real loot appears as item rows; counts, run and boss, exclusions and duplicate checks are right; nothing is recorded before you confirm.")
        line("[ ] TWO PCS: same addon version; the Loot Master presses Host popups and the player types /cdkp follow| with the Loot Master's full name.")
        line("[ ] CHOICES: Need, Greed and Pass reach the Loot Master; Manual choice works if messages are blocked.")
        line("[ ] NEED: the highest group wins, then the most DKP (in group 5, the least negative). A unique top DKP wins with no roll.")
        line("[ ] FLOORS: Full -100 / Trial 0; -200 only for an item marked major upgrade when opened.")
        line("[ ] ROLL: Need: only players tied on the highest DKP roll. Greed: every Full member who can afford it rolls; Trials only if no Full member can take it. The Loot Master enters the scores.")
        line("[ ] FAILURE: after a disconnect or /reload, popups stop until you reconnect; blocked game functions show a clear message.")
        line("\n/reload saves, but it ends the popup connection. Reload only at a safe break, never during a roll call.")
        line("Copy this report and write down PASS or FAIL, the exact build, the steps and any Lua errors somewhere else.")
        line("This window saves no test results; write them down yourself.")
    end
    return table.concat(lines,"\n")
end
function R.New(ledger,status,network,report,run,openForm)
    local self={page=1}
    local panel,text,title,scroll,buttons,nextButton
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then report("Raid-start ERROR: "..tostring(reason)) end
    end
    -- Re-measure the scroll child after the text changed, then start at the top.
    local function rewind()
        if scroll.UpdateScrollChildRect then scroll:UpdateScrollChildRect() end
        scroll:SetVerticalScroll(0)
        text:SetCursorPosition(0)
    end
    function self:Refresh()
        if not panel then return end
        local ready=R.Readiness(ledger,status)
        self.nextStep=ready.next
        text:SetText(R.Report(ledger,status,network,self.page,ready))
        text:SetCursorPosition(0)
        title:SetText((ledger and ledger.practice and "TEST MODE | " or "").."Raid start - "..self.page.."/4 "..pages[self.page])
        self.actions=R.PageActions(ledger,self.page,status)
        for i,b in ipairs(buttons) do
            local action=self.actions[i]
            if action then b:SetText(action[1]); b:Show(); addon.Gate(b,action[3]) else b:Hide() end
        end
        if ready.next.command then
            nextButton:SetText("Do next: "..ready.next.label); nextButton:Show()
            addon.Gate(nextButton,R.ActionReason(ledger,ready.next.command,status))
        else nextButton:Hide() end
    end
    -- Every route opens a form or window; nothing is recorded until that form's Record is pressed.
    local function perform(command)
        if command=="snapshotcheck" then
            addon.Check(ledger and not ledger.practice,"The snapshot check needs your real records (leave test mode)")
            local identity=addon.Snapshot.Identity(ledger)
            openForm(command,nil,function()
                local current=addon.Snapshot.Identity(ledger)
                addon.Check(current.sha256==identity.sha256,
                    "Records changed during the check; open it again and compare the latest snapshot")
            end)
        elseif command=="overview" or command=="diagnostics" or command=="distribution" or command=="settings"
            or command=="settings|guild" or command=="guild"
            or command=="roster" or command=="roster|members" or command=="standings" or command=="raidcheck" then
            run(command)
        else
            addon.Check(status.canWrite and ledger,"Writes disabled; check diagnostics")
            openForm(command)
        end
        self:Refresh()
    end
    function self:Show(page)
        if page then addon.Check(pages[page],"Unknown raid-start step"); self.page=page end
        if not panel then
            panel=CreateFrame("Frame","CappedDKPRaidStart",UIParent,"BackdropTemplate")
            panel:SetSize(820,660); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:SetFrameStrata("DIALOG"); panel:SetMovable(true); panel:EnableMouse(true)
            panel:RegisterForDrag("LeftButton"); panel:SetScript("OnDragStart",panel.StartMoving)
            panel:SetScript("OnDragStop",panel.StopMovingOrSizing)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",tile=true,tileSize=32,edgeSize=32})
            addon.MajorWindow(panel)
            addon.Preferences.Attach(panel,"raidstart",820,660,report)
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPRaidStart" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            title=panel:CreateFontString(nil,"OVERLAY",addon.Font("NormalLarge")); title:SetPoint("TOPLEFT",25,-25)
            scroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            scroll:SetPoint("TOPLEFT",25,-65); scroll:SetPoint("BOTTOMRIGHT",-45,125)
            text=CreateFrame("EditBox",nil,scroll)
            text:SetMultiLine(true); text:SetAutoFocus(false); text:SetMaxLetters(0)
            text:SetFontObject(addon.FontObject("Highlight")); text:SetWidth(735)
            text:SetScript("OnEscapePressed",function() panel:Hide() end)
            text:SetScript("OnTextChanged",function()
                text:SetHeight(addon.Overview.TextHeight(text:GetText(),75,24,460))
            end)
            scroll:SetScrollChild(text)
            local function button(label,x,y,callback)
                local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
                b:SetSize(145,26); b:SetPoint("BOTTOMLEFT",x,y); b:SetText(label)
                b:SetScript("OnClick",function() safe(callback) end)
                return b
            end
            buttons={}
            for i=1,5 do
                buttons[i]=button("",25+(i-1)*152,80,function()
                    local action=self.actions and self.actions[i]
                    addon.Check(action,"Action unavailable on this step")
                    perform(action[2])
                end)
            end
            nextButton=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
            nextButton:SetSize(240,26); nextButton:SetPoint("TOPRIGHT",-45,-24)
            nextButton:SetScript("OnClick",function()
                safe(function()
                    local step=self.nextStep
                    addon.Check(step and step.command,"No suggested action; read the checklist")
                    self.page=step.page
                    self:Refresh(); rewind()
                    perform(step.command)
                end)
            end)
            button("Previous section",25,25,function() self:Go(self.page-1) end)
            button("Next section",177,25,function() self:Go(self.page+1) end)
            button("Recheck",329,25,function() self:Refresh() end)
            local hint=panel:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            hint:SetPoint("BOTTOMLEFT",25,58)
            hint:SetText("Do next opens the next step. Nothing is saved until you press Record.")
            if ledger and ledger.dispatcher then
                ledger.dispatcher:Subscribe(function() if panel:IsShown() then safe(function() self:Refresh() end) end end)
            end
        end
        addon.Preferences.Apply(panel,820,660,{size=1,x=0,y=0})
        self:Refresh(); rewind(); addon.FocusWindow(panel)
    end
    function self:Go(page)
        self.page=math.max(1,math.min(4,page))
        self:Refresh(); rewind()
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        self.page=1
    end
    return self
end
addon.RaidStart=R
