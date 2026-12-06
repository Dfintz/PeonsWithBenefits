-- SPDX-License-Identifier: Apache-2.0
-- Original journal-backed current-policy settings screen; optional future modes are not active.
local _,addon=...
local Settings={}
local raids={"Deeps","Hyjal","Onyxia"}

local roleOrder={"officers","lootmasters","raidleaders"}
local roleNames={officers="Officers",lootmasters="Loot Masters",raidleaders="Raid leaders"}

local function hasRole(ledger,name)
    if not ledger then return false end
    return pcall(addon.Rules.RequireRole,ledger.state,ledger.actor,name)
end

-- A membership-v1 journal keeps its history; nothing new is recorded until the guild leader adopts the guild rules.
local function paused(ledger)
    return ledger~=nil and ledger:WritesPaused()
end

local function anyRole(ledger)
    return hasRole(ledger,"leader") or hasRole(ledger,"officers")
        or hasRole(ledger,"lootmasters") or hasRole(ledger,"raidleaders")
end

local function roleLines(s)
    local lines={}
    local synced=s.config.syncedRoles or {}
    for _,name in ipairs(roleOrder) do
        local line=roleNames[name]..": "..(#(s.config[name] or {})>0 and table.concat(s.config[name],", ") or "nobody")
        if synced[name] and #synced[name]>0 then line=line.."; from rank: "..table.concat(synced[name],", ") end
        lines[#lines+1]="  "..line
    end
    local ranks=s.config.roleRanks
    if s.config.membershipPolicy then
        if not ranks or next(ranks)==nil then
            lines[#lines+1]="  Rank-to-role: not set. The guild leader can map it once in People > Roles & teams > Rank roles."
        else
            local parts={}
            for _,name in ipairs(roleOrder) do
                if ranks[name] then parts[#parts+1]=roleNames[name].." = "..table.concat(ranks[name],", ") end
            end
            lines[#lines+1]="  Rank-to-role: "..table.concat(parts,"; ")
        end
    end
    if s.config.roleSyncIssue then lines[#lines+1]="  Rank sync paused: "..s.config.roleSyncIssue end
    return lines
end

local function span(seconds)
    seconds=math.max(0,math.floor(seconds))
    local days,hours=math.floor(seconds/86400),math.floor(seconds%86400/3600)
    if days>0 then return days.."d "..hours.."h" end
    return hours.."h "..math.floor(seconds%3600/60).."m"
end

local function summary(ledger,status)
    local lines={}
    local s=ledger.state
    lines[#lines+1]="Guild leader: "..(s.config and s.config.leader or "not set")
    if not status.canWrite then lines[#lines+1]="Recording is OFF. Support > Diagnostics explains why." end
    if not s.config then
        lines[#lines+1]=addon.Client.IsGuildMaster()==true and "Guild setup is not recorded yet. Start it from Raid start."
            or "No guild records on this PC. Raiders need none; only the in-game Guild Master sets up the guild."
        return lines
    end
    lines[#lines+1]=addon.Policy.RulesLine(s)
    if not addon.Policy.Active(s) and s.config.membershipPolicy then
        lines[#lines+1]="Balance cap: "..tostring(s.config.cap).." DKP."
    end
    local rules=addon.Auction.Config(s)
    if addon.Rulesets.PWB(s) or addon.Rulesets.Options(s) then
        lines[#lines+1]=addon.Rulesets.Describe(s)
    elseif rules.method=="auction" then
        lines[#lines+1]="Loot rules: Blind auction (minimum bid "..rules.minimum.." DKP, "..rules.window
            .." seconds to bid, winner pays "..addon.Auction.PRICE_NAMES[rules.price]..")."
        lines[#lines+1]="Item prices: set by the bids. Free non-gear items still go by /roll."
    else
        lines[#lines+1]="Loot rules: PwB Loot: Fixed prices (Need and Greed)."
        lines[#lines+1]="Item prices: automatic from the item type (weapon 100, trinket or tier token 75, everything else 50 DKP for Need)."
    end
    lines[#lines+1]=rules.decay>0 and ("Weekly decay: "..rules.decay.."% of positive DKP at each fixed server reset."
        .." Pending earnings decay as if already paid in, losing what decay would have taken and anything over the cap.")
        or "Weekly decay: off."
    if not addon.Rulesets.PWB(s) and not addon.Rulesets.Options(s) then lines[#lines+1]=addon.Rulesets.Describe(s) end
    if rules.decay>0 then
        local reset=addon.Auction.NextReset(s)
        lines[#lines+1]=reset and ("Next unrecorded reset charge: "..addon.FormatTime(reset)..". Offline resets catch up.")
            or "Confirm the server reset in Start new week before decay can run."
    end
    if s.week then
        local ok,now=pcall(ledger.clock)
        if ok and type(now)=="number" and now<s.week.finish then
            lines[#lines+1]="Raid week: ends in "..span(s.week.finish-now).."."
        else
            lines[#lines+1]="Raid week: ended. A Loot Master starts the new week."
        end
    else
        lines[#lines+1]="Raid week: not set yet."
    end
    lines[#lines+1]=""
    lines[#lines+1]="Roles"
    for _,line in ipairs(roleLines(s)) do lines[#lines+1]=line end
    lines[#lines+1]=""
    lines[#lines+1]="Members and teams"
    for _,line in ipairs(addon.Teams.Report(s)) do lines[#lines+1]="  "..line end
    local count,attention=0,{}
    for id,a in pairs(s.accounts) do
        count=count+1
        if a.membershipIssue then
            attention[#attention+1]="  "..id..": "..a.membershipIssue
        elseif s.config.membershipPolicy and not a.membershipCharacter then
            attention[#attention+1]="  "..id..": no main character chosen"
        end
    end
    for token,c in pairs(s.pendingCredits or {}) do
        if not c.settled then
            local note=addon.Auction.HeldNote(c)
            attention[#attention+1]="  "..c.account..": pending earnings "..token.." ("..c.amount.." DKP"
                ..(note and (", "..note) or "")..")"
        end
    end
    table.sort(attention)
    lines[#lines+1]=""
    lines[#lines+1]="Players: "..count
    if #attention>0 then
        lines[#lines+1]="Needs attention"
        for _,line in ipairs(attention) do lines[#lines+1]=line end
    end
    lines[#lines+1]=""
    lines[#lines+1]="Open Rules & details for eligibility, costs and weekly DKP changes."
    return lines
end

local function details(ledger,status)
    local lines={"Rules & details. Reading this never changes anything.",addon.Rulesets.Describe(ledger.state)}
    if addon.Auction.Active(ledger.state) then
        if not addon.Rulesets.PWB(ledger.state) then lines[#lines+1]=addon.Auction.Describe(ledger.state) end
    else
        lines[#lines+1]="Need priority groups go 1 to 5 in a fixed order. Highest DKP in the first eligible group wins; exact ties roll."
        lines[#lines+1]=addon.Auction.Describe(ledger.state)
    end
    lines[#lines+1]="\n== STATUS AND ROLES =="
    local s=ledger.state
    if addon.Preferences.DebugEnabled() then
        lines[#lines+1]="Client build/interface: "..tostring(status.version or "?").." / "..tostring(status.build or "?")
            .." / "..tostring(status.interface or "?").." | not yet tested in game"
        lines[#lines+1]="Journal: "..#ledger.database.events.." events | actor: "..ledger.actor
    end
    if not status.canWrite then lines[#lines+1]="Recording is OFF. Support > Diagnostics explains why." end
    lines[#lines+1]="Guild leader: "..(s.config and s.config.leader or "not set")
    if s.config then
        lines[#lines+1]="Roles"
        for _,line in ipairs(roleLines(s)) do lines[#lines+1]=line end
        lines[#lines+1]="Members and teams"
        for _,line in ipairs(addon.Teams.Report(s)) do lines[#lines+1]="  "..line end
    end
    if addon.Policy.Active(s) then
        lines[#lines+1]="\n== POLICY =="
        lines[#lines+1]=addon.Policy.Report(ledger)
        if addon.Auction.Active(s) then return table.concat(lines,"\n") end
        lines[#lines+1]="Item prices: automatic from the item type"..(s.tier and ("; older price list "..s.tier.name.." still recorded") or "")
        for rank,mapped in pairs(s.config.rankMappings) do lines[#lines+1]="Guild rank ["..rank.."] -> "..mapped end
        lines[#lines+1]="Published matrix edits rows of an older price list. Verify guild rank records a rank you checked yourself."
        lines[#lines+1]="Misclaim, appeal, reassign, bank, shadow and cutover are typed commands; /cdkp help lists their fields."
        return table.concat(lines,"\n")
    end
    lines[#lines+1]="\n== POLICY AND MEMBERSHIP =="
    lines[#lines+1]=addon.Policy.Report(ledger)
    lines[#lines+1]="Adopted balance cap: "..(s.config and tostring(s.config.cap) or "not set")
    if s.config then
        lines[#lines+1]=s.config.membershipPolicy and "Membership rules are on; guild ranks are saved with each record."
            or "Switch to the new rules (adopt) before recording DKP or loot. Old records stay as they are."
        lines[#lines+1]="Caps: Full 280, Trial 100. Floors: Full -100, Trial 0. Trials: off-spec Greed only."
        lines[#lines+1]="Each shared account has one main character for membership. A guild rank that isn't mapped or can't be read counts as Trial."
        for rank,mapped in pairs(s.config.rankMappings or {}) do
            lines[#lines+1]="  Guild rank ["..rank.."] -> "..mapped
        end
        for id,a in pairs(s.accounts) do
            lines[#lines+1]="  "..id..": "..addon.Rules.Status(s,a)..", main "..(a.membershipCharacter or "not chosen")
                ..", rank "..(a.membershipRank or "unknown")..", cap "..addon.Rules.Cap(s,a)
                ..", DKP "..addon.Rules.Balance(a)..", archived "..(a.points.reserve or 0)
                ..(a.membershipIssue and (". "..a.membershipIssue) or "")
        end
    end
    lines[#lines+1]="\n== ITEM PRICES (Need / Greed), automatic from the item type =="
    lines[#lines+1]="  weapon: 100 / 20 DKP"
    lines[#lines+1]="  trinket: 75 / 15 DKP"
    lines[#lines+1]="  everything else: 50 / 10 DKP"
    lines[#lines+1]="  The Loot Master's game reads the item type when it opens; the price is saved with it."
    if s.tier then
        local ids={}
        for id in pairs(s.tier.items) do ids[#ids+1]=id end
        table.sort(ids)
        lines[#lines+1]="Older price list (used only for items opened without a price): "..s.tier.name
            ..", "..(s.tier.locked and "locked" or "not locked")..", "..#ids.." items"
        for _,id in ipairs(ids) do
            local item=s.tier.items[id]
            local need,greed=addon.Rules.Costs(item)
            lines[#lines+1]="  #"..id.." "..item.category..": "..need.." / "..greed.." DKP. "..item.evidence
        end
    end
    lines[#lines+1]="\n== WEEKLY NEED AND PROGRESSION =="
    lines[#lines+1]="Weekly Need: "..(s.week and
        (addon.FormatTime(s.week.start).." to "..addon.FormatTime(s.week.finish).." (the recorded reset)") or "not set")
    lines[#lines+1]="Progression: a real Need pays the full Need price and sets the weekly Need."
    lines[#lines+1]="  Not a Need (Full members only): half the Need price, rounded up: 25 / 38 / 50 DKP, down to -150; weekly Need unchanged."
    lines[#lines+1]="  A real progression Need uses the normal -100 floor. Trials can't get either kind."
    lines[#lines+1]="  An item nobody planned for: after it drops and before it's handed out, record the item, player and reason said in raid chat (lateplan)."
    lines[#lines+1]="  Order: Need, then Greed within the floors, then Need for items on the published rot-prevention list, then disenchant."
    for _,raid in ipairs(raids) do
        local state=s.raids[raid]
        if state then
        lines[#lines+1]=(addon.Rules.RaidNames()[raid] or raid).." ("..state.count.." bosses): "..(state.farm and "farm" or "progression")
                ..(state.pending and ("; "..(state.pending.farm and "farm" or "progression")
                    .." announced from the reset on "..addon.FormatTime(state.pending.effective)) or "")
        end
    end
    lines[#lines+1]="\n== REFUND, CAP AND DEPARTURE =="
    lines[#lines+1]="Refunds above the cap are lost for good; earlier earnings and awards are not recalculated."
    lines[#lines+1]="When a cap or status goes down, DKP above it is archived; only a later cap increase restores it, up to that cap."
    lines[#lines+1]="New earnings or refunds above the cap are lost for good, never archived; existing debt is not forgiven."
    lines[#lines+1]="A promotion may restore archived DKP up to the new cap; with nothing archived, the balance stays the same."
    lines[#lines+1]="Leaving the guild sets positive DKP and archived DKP to zero; debt and history stay."
    lines[#lines+1]="Farm status changes need one week's public notice and start no earlier than the announced reset."
    lines[#lines+1]="Changes to prices, guides, who may claim, or group order need a published guild decision."
    return table.concat(lines,"\n")
end

-- Short summary by default; showDetails adds the full rules text. Reading never writes.
function Settings.Report(ledger,status,showDetails)
    if not ledger then return "Records can't be read. Diagnostics explains why; saved data is not changed." end
    local head=ledger.practice and "TEST MODE - fictional settings. Your real settings are unchanged.\n" or ""
    if not anyRole(ledger) then
        return head..addon.Rulesets.Describe(ledger.state).."\nGuild administration requires a recorded guild role."
    end
    if showDetails then return head..details(ledger,status) end
    return head..table.concat(summary(ledger,status),"\n")
end

-- The one action most likely needed next; nil when setup is complete.
local function nextAction(ledger,status)
    local s=ledger and ledger.state
    if not (s and status.canWrite) then return nil end
    if not s.config then return addon.Client.IsGuildMaster()==true and {"Guild setup","setup"} or nil end
    if paused(ledger) then return hasRole(ledger,"leader") and {"Switch to new rules","adopt"} or nil end
    local lm=hasRole(ledger,"lootmasters")
    local ok,now=pcall(ledger.clock)
    if lm and (not s.week or (ok and type(now)=="number" and now>=s.week.finish)) then
        return {"Set weekly reset","week"}
    end
end

function Settings.New(ledger,status,report,openForm,run,controls)
    controls=controls or {}
    local self={}
    local panel,text,title,scroll,content,actionButtons,primary,detailsButton,allButton,hint
    local interfacePage,interfaceTab,guildTab,toggles,rulePanel,ruleNote
    local methodButtons,ruleFields = {},{}
    local showGuild=false
    local showDetails,showAll=false,false
    local settingGroup="Loot policy"
    local groupButtons={}
    -- People, roles and teams live in People (Roles & teams, and each player's Actions), not here.
    local groups={"Loot policy","Raid setup"}
    local actionGroups={setup="Loot policy",week="Raid setup",raidtier="Raid setup"}
    local function actions()
        local s=ledger and ledger.state
        local list={}
        if not s or not s.config then
            if status.canWrite and ledger and addon.Client.IsGuildMaster()==true then list[#list+1]={"Guild setup","setup"} end
            return list
        end
        -- Every other setting records something the pause refuses, so the adoption is the only button left.
        if paused(ledger) then
            if status.canWrite and hasRole(ledger,"leader") then list[#list+1]={"Switch to new rules","adopt"} end
            return list
        end
        if status.canWrite and ledger and hasRole(ledger,"leader") then
            if not addon.Policy.Active(s) then list[#list+1]={"Switch to new rules","adopt"} end
            if not addon.Rulesets.PWB(s) and not addon.Policy.Active(s) then list[#list+1]={"Change cap","cap"} end
            if not addon.Policy.Active(s) then list[#list+1]={"Loot rules","lootrules"} end
            if addon.Rulesets.PWB(s) then list[#list+1]={"Declare raid tier","raidtier"} end
            if not addon.Rulesets.PWB(s) then
                for _,raid in ipairs(raids) do list[#list+1]={"Farm: "..raid,"farm:"..raid} end
            end
        end
        -- Older guilds may still hold a published matrix for classified items; new guilds never see these.
        if status.canWrite and addon.Policy.Active(s) and hasRole(ledger,"officers") then
            if s.tier and not addon.Rulesets.PWB(s) then list[#list+1]={"Published matrix",s.tier.locked and "amend" or "matrix"} end
            if addon.Rulesets.PWB(s) and not addon.Rulesets.V2(s) then list[#list+1]={"Designate flex","flex"} end
        end
        if status.canWrite and ledger and hasRole(ledger,"lootmasters") then
            list[#list+1]={"Set weekly reset","week"}
        end
        return list
    end
    local function groupedActions()
        local list={}
        for _,action in ipairs(actions()) do
            local group=action[2]:match("^farm:") and "Raid setup" or actionGroups[action[2]] or "Loot policy"
            if group==settingGroup then list[#list+1]=action end
        end
        return list
    end
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then report("Settings ERROR: "..tostring(reason)) end
    end
    local function open(action)
        if action[2]:match("^farm:") then openForm("farm",{action[2]:sub(6)})
        elseif action[2]=="lootrules" then
            -- Starts from the guild's current rules so changing one value keeps the others.
            local c=addon.Auction.Config(ledger and ledger.state)
            openForm("lootrules",{c.method,c.price,c.minimum,c.window,c.decay})
        else openForm(action[2]) end
    end
    local function layout()
        scroll:ClearAllPoints()
        scroll:SetPoint("TOPLEFT",25,-95)
        scroll:SetPoint("BOTTOMRIGHT",-45,showAll and 225 or 90)
        detailsButton:SetText(showDetails and "Summary" or "Rules & details")
        allButton:SetText(showAll and "Fewer buttons" or "All settings")
    end
    local function refreshRules()
        local s=ledger and ledger.state
        local available=showGuild and s and addon.Policy.Active(s)
        if not available then rulePanel:Hide(); return 0 end
        rulePanel:Show()
        local options=addon.Rulesets.Options(s)
        local block=not status.canWrite and "Recording is unavailable; see Diagnostics."
            or addon.Rulesets.ConfigurationBlock(s,ledger.actor)
        local method=options and s.config.profile.mode
        for key,b in pairs(methodButtons) do
            addon.MarkTab(b,key==method,block)
            b:SetEnabled(block==nil and key~=method)
        end
        ruleNote:SetText(block or "Choosing a method records its defaults. Each toggle or saved value records a guild rule; old records stay unchanged.")
        local y=116
        for _,key in ipairs(addon.Rulesets.OPTION_ORDER) do
            local row=ruleFields[key]
            local prices=key:find("Need$") or key:find("Greed$")
            local visible=options and (not prices or method=="capped")
                and (key~="mainSpecFirst" or method~="capped")
                and (key~="resistanceCost" or method~="capped")
                and (key~="minimum" and key~="window" or method=="bids")
            if visible then
                row:Show(); row:ClearAllPoints(); row:SetPoint("TOPLEFT",0,-y)
                if row.toggle then row.toggle:SetChecked(options[key]); row.toggle:SetEnabled(block==nil)
                else
                    if row.value~=options[key] or row.mode~=method then
                        row.edit:SetText(tostring(options[key])); row.value,row.mode=options[key],method
                    end
                    row.edit:SetEnabled(block==nil); row.save:SetEnabled(block==nil)
                end
                y=y+38
            else row:Hide() end
        end
        rulePanel:SetHeight(y)
        return y+18
    end
    function self:Refresh()
        if not panel then return end
        local privileged=anyRole(ledger) or ledger and not ledger.state.config
        local reportText=Settings.Report(ledger,status,showDetails)
        local highlight = addon.FontObject("Highlight"); if highlight then text:SetFontObject(highlight) end
        text:SetText(reportText)
        local rulesHeight=refreshRules()
        text:ClearAllPoints(); text:SetPoint("TOPLEFT",0,-rulesHeight)
        content:SetHeight(rulesHeight+addon.Overview.TextHeight(reportText,80,20,300))
        local available=groupedActions()
        for i,b in ipairs(actionButtons) do
            local action=available[i]
            b:SetText(action and action[1] or "")
            if action and showAll and showGuild then b:Show() else b:Hide() end
        end
        local next=nextAction(ledger,status)
        primary.action=next
        if next and showGuild then primary:SetText(next[1]); primary:Show() else primary:Hide() end
        local hasActions=#actions()>0
        if not hasActions or not showGuild then allButton:Hide() else allButton:Show() end
        for _,b in ipairs(groupButtons) do
            if showAll and showGuild then b:Show() else b:Hide() end
            addon.MarkTab(b,b.group==settingGroup)
        end
        hint:SetText(paused(ledger) and (hasActions
                and "New DKP and loot are paused. Switch to new rules opens a form; nothing changes until you press Record."
                or "New DKP and loot are paused until the guild leader switches to the new rules.")
            or not hasActions and "You can read settings; changing them needs a guild role."
            or showAll and #available==0 and "No settings in this section are available for your role and current setup."
            or addon.Policy.Active(ledger.state) and "Guild rules are journal-backed. Administration buttons below open reviewed forms."
            or "Every button opens a form. Nothing changes until you press Record.")
        layout()
        title:SetText((ledger and ledger.practice and "TEST MODE | " or "").."Settings")
        addon.MarkTab(interfaceTab,not showGuild)
        addon.MarkTab(guildTab,showGuild)
        if showGuild then
            interfacePage:Hide(); scroll:Show(); hint:Show()
            if privileged then detailsButton:Show() else detailsButton:Hide() end
        else
            interfacePage:Show(); scroll:Hide(); detailsButton:Hide(); hint:Hide()
        end
        toggles.debug:SetChecked(addon.Preferences.DebugEnabled())
        toggles.share:SetChecked(addon.Preferences.ShareConsumables())
        local metalOn,metalReady=addon.Preferences.MetalFramesEnabled(),addon.MetalFramesAvailable()
        toggles.metal:SetChecked(metalOn)
        toggles.metal:SetEnabled(metalOn or metalReady)
        toggles.metal.note:SetText(addon.NativeUI.frames:find("failed",1,true)
            and "The game's metal frame failed in this session, so the classic border shows. Details: Diagnostics."
            or not metalReady and "Unavailable: this game client has no metal frame art. The classic border stays."
            or "Uses WoW: Forever's own metal border on the main windows. Untested in the game; turn it off if a window looks wrong.")
        toggles.minimap:SetChecked(not addon.Preferences.Minimap().hide)
        toggles.minimap:SetEnabled(controls.minimapAvailable and controls.minimapAvailable() or false)
        local capture=controls.rollCapture
        local rollAvailable=capture and status.canWrite and ledger and not ledger.practice
            and hasRole(ledger,"lootmasters")
        toggles.rolls:SetChecked(capture and capture:IsEnabled() or false)
        toggles.rolls:SetEnabled(rollAvailable==true)
        toggles.rolls.note:SetText(addon.Practice.Networked(ledger)
            and "On for this group test only; your saved setting is unchanged. Confirm every score manually."
            or ledger and ledger.practice and "Unavailable in practice mode. Enter observed rolls manually."
            or not rollAvailable and "Needs the Loot Master role and readable chat. You can always enter rolls by hand."
            or "Optional and unverified in Forever. Confirm every suggested score; manual roll entry always remains available.")
    end
    function self:Show(page)
        showGuild=page=="guild"
        if panel and not panel:IsShown() then showDetails,showAll=false,false; settingGroup="Loot policy" end
        if not panel then
            panel=CreateFrame("Frame","CappedDKPSettings",UIParent,"BackdropTemplate")
            panel:SetSize(850,680); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:SetMovable(true); panel:EnableMouse(true)
            panel:RegisterForDrag("LeftButton"); panel:SetScript("OnDragStart",panel.StartMoving)
            panel:SetScript("OnDragStop",panel.StopMovingOrSizing)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",tile=true,tileSize=32,edgeSize=32})
            addon.MajorWindow(panel)
            addon.Preferences.Attach(panel,"settings",850,680,report)
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPSettings" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            title=panel:CreateFontString(nil,"OVERLAY",addon.Font("Normal")); title:SetPoint("TOPLEFT",25,-25)
            local function tab(label,x,guild)
                local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
                b:SetSize(150,26); b:SetPoint("TOPLEFT",x,-54); b:SetText(label)
                b:SetScript("OnClick",function() showGuild=guild; self:Refresh(); scroll:SetVerticalScroll(0) end)
                return b
            end
            interfaceTab=tab("Interface",25,false)
            guildTab=tab("Guild rules",185,true)
            interfacePage=CreateFrame("Frame",nil,panel)
            interfacePage:SetPoint("TOPLEFT",25,-100); interfacePage:SetSize(790,530)
            local intro=interfacePage:CreateFontString(nil,"OVERLAY",addon.Font("Normal"))
            intro:SetPoint("TOPLEFT"); intro:SetWidth(755); intro:SetJustifyH("LEFT")
            intro:SetText("Your preferences")
            local introNote=interfacePage:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            introNote:SetPoint("TOPLEFT",0,-24); introNote:SetWidth(755); introNote:SetJustifyH("LEFT")
            introNote:SetText("These toggles affect this installation only, not DKP or guild rules.")
            toggles={}
            local function toggle(key,label,y,description,callback)
                local b=CreateFrame("CheckButton",nil,interfacePage,"UICheckButtonTemplate")
                b:SetSize(28,28); b:SetPoint("TOPLEFT",0,y)
                local text=b:CreateFontString(nil,"OVERLAY",addon.Font("Normal"))
                text:SetPoint("LEFT",b,"RIGHT",6,0); text:SetText(label)
                b.note=interfacePage:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
                b.note:SetPoint("TOPLEFT",34,y-30); b.note:SetWidth(710); b.note:SetJustifyH("LEFT")
                b.note:SetText(description)
                b:SetScript("OnClick",function()
                    safe(function() callback(b:GetChecked()==true) end)
                    self:Refresh()
                    if controls.onChange then controls.onChange() end
                end)
                toggles[key]=b
                return b
            end
            toggle("debug","Debug mode",-60,"Show technical status, the command box and routine messages. Errors and warnings always show.",
                addon.Preferences.SetDebug)
            toggle("minimap","Show minimap button",-135,"Open PwB Loot from the minimap. /cdkp settings works even when the button is hidden.",
                function(enabled)
                    addon.Check(controls.setMinimap,"Minimap button unavailable; setting unchanged")
                    controls.setMinimap(enabled)
                end)
            toggle("rolls","Suggest rolls from chat (unverified)",-210,"",function(enabled)
                addon.Check(ledger and status.canWrite and not ledger.practice and hasRole(ledger,"lootmasters"),
                    "Roll hints unavailable here; enter observed rolls manually")
                addon.Check(controls.rollCapture,"Roll hints unavailable")
                local ok,why=controls.rollCapture:SetEnabled(enabled)
                addon.Check(ok,why or "Roll hints could not start; enter rolls manually")
            end)
            toggle("share","Share my consumables in raid checks",-285,"When the raid leader or an assistant runs a raid check, your addon tells them how many of the consumables on their list are in your bags (no other items). Off: they see only your PwB Loot version, spec and buffs.",
                addon.Preferences.SetShareConsumables)
            toggle("metal","Game-style metal window frames (unverified)",-375,"",function(enabled)
                addon.Check(not enabled or addon.MetalFramesAvailable(),
                    "This game client has no metal frame art; the classic border stays")
                addon.Preferences.SetMetalFrames(enabled)
                local ok,why=addon.ApplyFrameStyle()
                if not ok then
                    addon.Preferences.SetMetalFrames(false)
                    addon.Check(false,"The game's metal frame failed; the classic border stays: "..tostring(why))
                end
            end)
            local resize=interfacePage:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            resize:SetPoint("TOPLEFT",0,-455); resize:SetWidth(755); resize:SetJustifyH("LEFT")
            resize:SetText("Drag a window's bottom-right corner to resize it; drag its background to move it. Size changes keep the layout in proportion.")
            local reset=CreateFrame("Button",nil,interfacePage,"UIPanelButtonTemplate")
            reset:SetSize(180,26); reset:SetPoint("TOPLEFT",0,-500); reset:SetText("Reset window layouts")
            reset:SetScript("OnClick",function() safe(addon.Preferences.ResetLayouts) end)
            local diagnostics=CreateFrame("Button",nil,interfacePage,"UIPanelButtonTemplate")
            diagnostics:SetSize(140,26); diagnostics:SetPoint("TOPLEFT",195,-500); diagnostics:SetText("Diagnostics")
            diagnostics:SetScript("OnClick",function() safe(function() panel:Hide(); run("diagnostics") end) end)
            self.toggles=toggles
            scroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            content=CreateFrame("Frame",nil,scroll); content:SetWidth(755); content:SetHeight(300)
            rulePanel=CreateFrame("Frame",nil,content); rulePanel:SetPoint("TOPLEFT"); rulePanel:SetWidth(755)
            local heading=rulePanel:CreateFontString(nil,"OVERLAY",addon.Font("Normal"))
            heading:SetPoint("TOPLEFT"); heading:SetText("Loot method")
            for i,key in ipairs({"council","capped","bids"}) do
                local method=key
                local b=CreateFrame("Button",nil,rulePanel,"UIPanelButtonTemplate")
                b:SetPoint("TOPLEFT",(i-1)*245,-28); b:SetSize(230,32)
                b:SetText(addon.Rulesets.MODE_NAMES[method])
                b:SetScript("OnClick",function()
                    safe(function() run("lootmode|"..method.."|Selected "..addon.Rulesets.MODE_NAMES[method].." defaults in Guild rules") end)
                    self:Refresh()
                end)
                methodButtons[method]=b
            end
            ruleNote=rulePanel:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            ruleNote:SetPoint("TOPLEFT",0,-70); ruleNote:SetWidth(730); ruleNote:SetJustifyH("LEFT"); ruleNote:SetWordWrap(true)
            for _,key in ipairs(addon.Rulesets.OPTION_ORDER) do
                local option=key
                local field=addon.Rulesets.OPTION_FIELDS[option]
                local row=CreateFrame("Frame",nil,rulePanel); row:SetSize(730,32)
                local function record(value)
                    safe(function()
                        local checked=addon.Rulesets.OptionValue(option,value)
                        run("lootsetting|"..option.."|"..tostring(checked).."|Updated "..field[1].." in Guild rules")
                    end)
                    self:Refresh()
                end
                local label=row:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
                label:SetJustifyH("LEFT")
                if not field[2] then
                    row.toggle=CreateFrame("CheckButton",nil,row,"UICheckButtonTemplate")
                    row.toggle:SetPoint("LEFT"); row.toggle:SetSize(28,28)
                    label:SetPoint("LEFT",row.toggle,"RIGHT",6,0); label:SetText(field[1])
                    row.toggle:SetScript("OnClick",function() record(row.toggle:GetChecked()==true) end)
                    row.toggle.ruleKey=option
                else
                    label:SetPoint("LEFT"); label:SetText(field[1].." ("..field[2].."-"..field[3]..")")
                    row.edit=CreateFrame("EditBox",nil,row,"InputBoxTemplate")
                    row.edit:SetPoint("LEFT",440,0); row.edit:SetSize(90,25); row.edit:SetAutoFocus(false)
                    row.edit:SetMaxLetters(8); row.edit.ruleKey=option
                    row.edit:SetScript("OnEnterPressed",function() record(row.edit:GetText()); row.edit:ClearFocus() end)
                    row.edit:SetScript("OnEscapePressed",function() row.edit:ClearFocus(); row.value=nil; self:Refresh() end)
                    row.save=CreateFrame("Button",nil,row,"UIPanelButtonTemplate")
                    row.save:SetPoint("LEFT",555,0); row.save:SetSize(90,25); row.save:SetText("Save")
                    row.save:SetScript("OnClick",function() record(row.edit:GetText()) end)
                end
                ruleFields[option]=row
            end
            self.methodButtons,self.guildFields=methodButtons,ruleFields
            text=content:CreateFontString(nil,"ARTWORK",addon.Font("Highlight"))
            text:SetPoint("TOPLEFT"); text:SetWidth(755); text:SetJustifyH("LEFT")
            text:SetJustifyV("TOP"); text:SetWordWrap(true); addon.Spaced(text)
            scroll:SetScrollChild(content)
            local function button(width,x,y,callback)
                local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
                b:SetSize(width,25); b:SetPoint("BOTTOMLEFT",x,y)
                b:SetScript("OnClick",function() safe(callback) end)
                return b
            end
            primary=button(180,25,25,function()
                addon.Check(primary.action,"Nothing to set up right now")
                open(primary.action)
            end)
            detailsButton=button(130,215,25,function()
                showDetails=not showDetails
                self:Refresh(); scroll:SetVerticalScroll(0)
            end)
            allButton=button(120,355,25,function()
                showAll=not showAll
                self:Refresh()
            end)
            hint=panel:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
            hint:SetPoint("BOTTOMLEFT",25,60); hint:SetWidth(790); hint:SetJustifyH("LEFT")
            actionButtons={}
            for i,group in ipairs(groups) do
                local b=button(180,25+(i-1)*195,185,function()
                    settingGroup=group
                    self:Refresh()
                end)
                b.group=group; b:SetText(group)
                groupButtons[#groupButtons+1]=b
            end
            for i=1,20 do
                local index=i
                local column=(i-1)%5
                local row=math.floor((i-1)/5)
                actionButtons[i]=button(150,25+column*160,150-row*30,function()
                    local action=groupedActions()[index]
                    addon.Check(action,"Setting no longer available; reopen Settings")
                    open(action)
                    self:Refresh()
                end)
            end
            if ledger and ledger.dispatcher then
                ledger.dispatcher:Subscribe(function()
                    if panel:IsShown() then safe(function() self:Refresh() end) end
                end)
            end
        end
        self:Refresh(); scroll:SetVerticalScroll(0); addon.FocusWindow(panel)
    end
    function self:ResetContext()
        if panel then panel:Hide() end
    end
    return self
end

addon.Settings=Settings
