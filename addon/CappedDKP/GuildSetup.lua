-- SPDX-License-Identifier: Apache-2.0
local _, addon = ...
local W, R, C = {}, addon.Rulesets, addon.Client
local steps = {"Guild & ranks", "Loot method", "Method values", "Guild roles", "Review & publish"}
local roles = {"officers", "raidleaders", "lootmasters"}
local roleNames = {officers="Officers", raidleaders="Raid leaders", lootmasters="Loot Masters"}
local dependencies = {allowance="allowanceEnabled", fullCap="capEnabled", trialCap="capEnabled",
    decay="decayEnabled", latePenalty="penaltiesEnabled", noShowPenalty="penaltiesEnabled",
    consumablesPenalty="consumablesEnabled", resistanceCost="specialEnabled"}
local primary={bids={"minimum","window"},capped={"capEnabled","fullCap","trialCap","specialEnabled","weaponNeed","weaponGreed",
    "trinketNeed","trinketGreed","otherNeed","otherGreed"},council={"mainSpecFirst"}}
local function order(method)
    local result,seen={},{}
    for _,k in ipairs(primary[method]) do result[#result+1]=k; seen[k]=true end
    for _,k in ipairs(R.OPTION_ORDER) do if not seen[k] then result[#result+1]=k end end
    return result
end

function W.OptionLabel(key,method)
    if key=="specialEnabled" and method=="capped" then return "Progression assignments (half Need price)" end
    return R.OPTION_FIELDS[key][1]
end

function W.Visible(key, method, tracks, options)
    if not tracks then return key=="mainSpecFirst" end
    if key=="minimum" or key=="window" then return method=="bids" end
    if key:match("Need$") or key:match("Greed$") then return method=="capped" end
    if method=="capped" and (key=="mainSpecFirst" or key=="resistanceCost") then return false end
    return not dependencies[key] or options[dependencies[key]]
end

local function sorted(t)
    local keys={}
    for key in pairs(t) do keys[#keys+1]=key end
    table.sort(keys)
    return keys
end

local function verify(ledger,key)
    addon.Check(ledger and not ledger.practice and not ledger.guildLock and not ledger.state.config
        and ledger.database.version==addon.Ledger.VERSION and #ledger.database.events==0,
        "Guild setup requires an empty, current guild journal. Existing copies are not replaced.")
    addon.Check(C.IsGuildMaster()==true and C.UnitCharacter("player")==ledger.actor,
        "Only the verified in-game Guild Master can publish as their own character.")
    local current=C.GuildKey()
    addon.Check(current and (not key or current==key),"Guild identity unavailable or changed. Reopen setup.")
    addon.Check(not (addon.MemberView and addon.MemberView:HasJoined(current)),
        "This guild already has a joined recorder. Use Member view; do not start a second guild journal.")
    return current
end

local function roster(ledger)
    local r=C.GuildRanks()
    addon.Check(r and r.fresh and not r.issue and r.ranks[ledger.actor],
        "Waiting for a fresh readable guild roster. Open the guild roster, then press Refresh ranks.")
    local ranks=C.GuildRankIndices()
    for _,rank in pairs(r.ranks) do ranks[rank]=true end
    return r.ranks,ranks
end

local function names(text,members)
    local result,seen={},{}
    addon.Check(not text:match("^%s*$"),"Assign at least one current guild member to each role.")
    for value in (text..","):gmatch("(.-),") do
        local name=value:match("^%s*(.-)%s*$")
        addon.Check(members[name],"Role name not found in the current roster: "..name)
        addon.Check(not seen[name],"Duplicate role name: "..name)
        seen[name]=true; result[#result+1]=name
    end
    return result
end

function W.New(ledger,status,onPublished)
    local self,p,d={},nil,nil
    local pages,rankRows,head,caption,notice,scroll,review,identity,tracking,refreshRanks
    local draw
    local function guarded(fn)
        return function()
            local ok,why=pcall(fn)
            if not ok then notice:SetText(tostring(why)) end
        end
    end
    local function label(parent,font,x,y,width,text)
        local f=parent:CreateFontString(nil,"OVERLAY",addon.Font(font))
        f:SetPoint("TOPLEFT",x,-y); f:SetWidth(width); f:SetJustifyH("LEFT"); f:SetJustifyV("TOP")
        f:SetWordWrap(true); f:SetText(text or ""); return f
    end
    local function button(parent,x,y,width,text,fn)
        local b=CreateFrame("Button",nil,parent,"UIPanelButtonTemplate")
        b:SetPoint("TOPLEFT",x,-y); b:SetSize(width,28); b:SetText(text); b:SetScript("OnClick",guarded(fn))
        return b
    end
    local function input(parent,x,y,width,limit)
        local e=CreateFrame("EditBox",nil,parent,"InputBoxTemplate")
        e:SetPoint("TOPLEFT",x,-y); e:SetSize(width,26); e:SetAutoFocus(false); e:SetMaxLetters(limit)
        e:SetScript("OnEscapePressed",function() e:ClearFocus() end)
        e:SetScript("OnEnterPressed",function() e:ClearFocus() end)
        return e
    end
    local function selectMethod(method,tracks)
        if d.method==method and d.trackDKP==tracks then return end
        d.method,d.trackDKP=method,tracks
        d.options=R.Defaults(method,tracks)
        for key,row in pairs(p.values) do
            if row.edit then row.edit:SetText(tostring(d.options[key])) end
        end
    end
    local function readRanks()
        local _,ranks=roster(ledger)
        local map={}
        for rank in pairs(ranks) do map[rank]=d.rankMappings[rank] or "trial" end
        d.rankMappings=map
    end
    local function checkRanks()
        local members,ranks=roster(ledger)
        for rank in pairs(ranks) do
            addon.Check(d.rankMappings[rank],"Guild ranks changed. Go back to Guild & ranks and refresh.")
        end
        for rank in pairs(d.rankMappings) do
            addon.Check(ranks[rank],"Guild ranks changed. Go back to Guild & ranks and refresh.")
        end
        return members
    end
    local function reviewLines()
        local lines={C.GuildLabel() or "Guild",d.guildKey.."   |   Guild Master: "..ledger.actor,
            "\nRANK MAPPINGS"}
        for _,k in ipairs(sorted(d.rankMappings)) do lines[#lines+1]=k..": "..d.rankMappings[k] end
        lines[#lines+1]="\n"..R.MODE_NAMES[d.method].."   |   DKP: "..(d.trackDKP and "Tracked" or "Not used")
        lines[#lines+1]="\nGUILD ROLES"
        for _,k in ipairs(roles) do lines[#lines+1]=roleNames[k]..": "..(#d[k]>0 and table.concat(d[k],", ") or "None") end
        lines[#lines+1]="\nMETHOD VALUES"
        for _,k in ipairs(order(d.method)) do
            if W.Visible(k,d.method,d.trackDKP,d.options) then
                local v=d.options[k]; lines[#lines+1]=W.OptionLabel(k,d.method)..": "..(v==true and "On" or v==false and "Off" or v)
            end
        end
        return table.concat(lines,"\n")
    end
    local function nextStep()
        addon.Check(d and status.canWrite,"Recording is unavailable.")
        verify(ledger,d.guildKey)
        if p.step==1 then checkRanks()
        elseif p.step==3 then
            for _,k in ipairs(R.OPTION_ORDER) do
                local row=p.values[k]
                if row.edit and W.Visible(k,d.method,d.trackDKP,d.options) then d.options[k]=R.OptionValue(k,row.edit:GetText()) end
            end
        elseif p.step==4 then
            local members=checkRanks()
            for _,k in ipairs(roles) do d[k]=names(p.roles[k]:GetText(),members) end
        elseif p.step==5 then
            local members=checkRanks()
            for _,k in ipairs(roles) do for _,name in ipairs(d[k]) do
                addon.Check(members[name],"Guild roster changed. Review role assignments again.")
            end end
            ledger:Execute("setup",addon.Copy(d))
            self:Cancel()
            if onPublished then onPublished() end
            return
        end
        p.step=p.step+1; draw(true)
    end
    draw=function(reset)
        local i=p.step
        head:SetText("Guild setup   /   "..steps[i])
        caption:SetText("STEP "..i.." OF 5     "..table.concat(steps,"   >   "))
        notice:SetText("")
        for n,page in ipairs(pages) do if n==i then page:Show() else page:Hide() end end
        if reset then scroll:SetVerticalScroll(0) end
        local height=300
        if i==1 then
            identity:SetText((C.GuildLabel() or "Guild").."   |   "..d.guildKey.."   |   Guild Master: "..ledger.actor)
            for _,row in ipairs(rankRows) do row:Hide() end
            local keys=sorted(d.rankMappings)
            if #keys==0 then notice:SetText("Waiting for guild ranks. Open your guild roster, then refresh.") end
            for n,k in ipairs(keys) do
                local row=rankRows[n]
                if not row then
                    row=CreateFrame("Frame",nil,pages[1]); row:SetSize(650,32); row:SetPoint("TOPLEFT",0,-103-(n-1)*34)
                    row.name=label(row,"Highlight",2,5,350)
                    row.choice=button(row,370,0,138,"",function()
                        d.rankMappings[row.key]=d.rankMappings[row.key]=="full" and "trial" or "full"; draw()
                    end)
                    rankRows[n]=row
                end
                row.key=k; row.name:SetText(k); row.choice:SetText(d.rankMappings[k]=="full" and "Full" or "Trial"); row:Show()
            end
            height=115+#keys*34
        elseif i==2 then
            for k,b in pairs(p.methodChoices) do addon.MarkTab(b,k==d.method) end
            if d.method=="council" then
                tracking:SetText(d.trackDKP and "DKP tracking: On" or "DKP tracking: Not used"); tracking:Show()
            else tracking:Hide() end
        elseif i==3 then
            p.valuesNote:SetText(d.trackDKP and (R.MODE_NAMES[d.method]..": review the defaults. Change only the values your guild wants.")
                or "DKP: Not used. Council records attendance, loot and responses without balances or prices.")
            local y=60
            for _,k in ipairs(order(d.method)) do
                local row=p.values[k]
                if W.Visible(k,d.method,d.trackDKP,d.options) then
                    row:ClearAllPoints(); row:SetPoint("TOPLEFT",0,-y); row:Show()
                    if row.toggle then
                        row.label:SetText(W.OptionLabel(k,d.method))
                        row.toggle:SetText(d.options[k] and "On" or "Off")
                    end
                    y=y+34
                else row:Hide() end
            end
            height=y+4
        elseif i==5 then
            local text=reviewLines(); review:SetText(text)
            height=60+math.max(review.GetStringHeight and review:GetStringHeight() or 0,
                addon.Overview.TextHeight(text,80,20,20))
        end
        for _,page in ipairs(pages) do page:SetHeight(height) end
        p.content:SetHeight(math.max(300,height)); p.back:SetEnabled(i>1)
        p.nextStep:SetText(i==5 and "Publish guild setup" or "Next")
    end
    local function create()
        p=CreateFrame("Frame","CappedDKPGuildSetup",UIParent,"BasicFrameTemplateWithInset")
        p:SetSize(760,520); p:SetPoint("CENTER"); p:SetClampedToScreen(true); addon.MajorWindow(p)
        head=label(p,"Normal",30,35,680); caption=label(p,"Highlight",30,63,690)
        scroll=addon.ScrollArea(p); scroll:SetPoint("TOPLEFT",30,-106); scroll:SetPoint("BOTTOMRIGHT",-38,98)
        p.content=CreateFrame("Frame",nil,scroll); p.content:SetSize(665,300); scroll:SetScrollChild(p.content)
        pages,rankRows,p.methodChoices,p.values,p.roles={},{},{},{},{}
        for n=1,5 do
            pages[n]=CreateFrame("Frame",nil,p.content); pages[n]:SetSize(660,300); pages[n]:SetPoint("TOPLEFT")
        end
        identity=label(pages[1],"Normal",0,0,650)
        label(pages[1],"Highlight",0,30,654,"Choose Full or Trial for each current rank. New choices start at Trial. Nothing is saved until you publish.")
        refreshRanks=button(pages[1],0,66,145,"Refresh ranks",function() readRanks(); draw() end)
        label(pages[2],"Highlight",0,0,650,"Choose once for this journal. Council starts with counts only; both DKP methods track points.")
        for n,k in ipairs({"council","bids","capped"}) do
            local method=k
            p.methodChoices[k]=button(pages[2],0,52+(n-1)*51,180,R.MODE_NAMES[k],function()
                if d.method~=method then selectMethod(method,method~="council") end
                draw()
            end)
            label(pages[2],"Highlight",198,59+(n-1)*51,440,({"Officers choose a recipient from player responses.",
                "Eligible players submit bids against their DKP.","Need and Greed use fixed prices and balance limits."})[n])
        end
        tracking=button(pages[2],0,224,230,"",function() selectMethod("council",not d.trackDKP); draw() end)
        p.valuesNote=label(pages[3],"Highlight",0,0,650)
        for _,k in ipairs(R.OPTION_ORDER) do
            local key=k
            local row=CreateFrame("Frame",nil,pages[3]); row:SetSize(650,32)
            local spec=R.OPTION_FIELDS[k]
            row.label=label(row,"Highlight",3,6,400,spec[1]..(spec[2] and (" ("..spec[2].." - "..spec[3]..")") or ""))
            if spec[2] then row.edit=input(row,414,1,105,8)
            else row.toggle=button(row,410,0,110,"",function() d.options[key]=not d.options[key]; draw() end) end
            p.values[k]=row
        end
        label(pages[4],"Highlight",0,0,650,"Assign at least one member per role. Use exact guild character names, separated by commas. The same person may hold several roles. These permissions belong to the addon.")
        for n,k in ipairs(roles) do
            label(pages[4],"Normal",0,60+(n-1)*57,180,roleNames[k])
            p.roles[k]=input(pages[4],165,55+(n-1)*57,440,2048)
        end
        label(pages[5],"Normal",0,0,640,"Publish saves this setup once and tries to announce your recorder to the guild. If messaging is unavailable, retry the notice from Member view.")
        review=label(pages[5],"Highlight",0,43,630)
        notice=label(p,"Highlight",30,430,690)
        p.cancel=button(p,30,472,100,"Cancel",function() self:Cancel() end)
        p.back=button(p,432,472,100,"Back",function() if d and p.step>1 then p.step=p.step-1; draw(true) end end)
        p.nextStep=button(p,545,472,180,"Next",nextStep)
        p:SetScript("OnHide",function() d=nil end)
        p:Hide()
        self.panel=p
    end
    function self:Cancel()
        d=nil
        if p then p:Hide() end
    end
    function self:Show()
        addon.Check(status.canWrite,"Recording is unavailable. See Diagnostics.")
        local key=verify(ledger)
        if not p then create() end
        if not d then
            d={leader=ledger.actor,guildKey=key,rankMappings={}}
            selectMethod("council",false)
            for _,k in ipairs(roles) do p.roles[k]:SetText("") end
            p.step=1; pcall(readRanks)
        end
        draw(true); addon.FocusWindow(p)
    end
    return self
end
addon.GuildSetup=W
