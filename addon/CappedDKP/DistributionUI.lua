-- SPDX-License-Identifier: Apache-2.0
-- Original local distribution view; inspecting a queue entry never opens it.
local _,addon=...
local UI={}
local Check,Read=addon.Check,addon.Client.Read

local AWARD_EVIDENCE="Loot Master confirmed the in-game award in Distribution"
local TRADE_WINDOW=7200
local APPROVAL_WAIT=600
local APPROVAL_POLL=1.5

local function needSummary(data)
    local labels={"no win yet, can pay","no win yet, short on DKP","already won, can pay",
        "already won, short on DKP","negative DKP"}
    local counts={}
    for i,label in ipairs(labels) do
        if data.groups[i]>0 then counts[#counts+1]=label.." ("..data.groups[i]..")" end
    end
    local loot=data.loot
    local text="Need priority this week: "..(#counts==0 and "no active Need claims" or table.concat(counts,"; ")).."."
    if loot.ruleset=="confirmed-v2" then
        local standard,major=false,false
        for _,claim in pairs(loot.claims) do
            if claim.active and claim.mode=="need" then
                if claim.floorException then major=true else standard=true end
            end
        end
        if standard and major then return text.." See each claimant's Need floor below." end
        if standard or major then return text.." Floor for these claims: "..(major and "-200" or "-100").." DKP." end
        return text
    end
    return text..(loot.rot and " ROT list: Need may go below the floor."
        or loot.needResolution=="balance-v1" and " Order: group, then DKP, then a roll."
        or " Old rules: group, then a roll.")
end

function UI.New(ledger,status,report,command,openForm,rollCapture,getSync,hooks)
    hooks=hooks or {}
    local self={}
    -- Loot intake state and helpers share one table: Raid night's Refresh is at Lua 5.1's 60-upvalue limit.
    local intake={capture=hooks.capture}
    local panel,titleText,header,outcome,timer,groups,detail,hint,queue,candidates,icon,rollToggle,chatStatus
    local nowText,nowButton,olderButton,newerButton,activeButton
    local currentRun,followedToken,announcement,historyLine
    local awardReview,awardReviewText,awardReviewContext
    local awardOfficerText,awardWaitText,awardConfirm,awardOfficerChange,awardFullForm
    local lastNoticedAward
    local selection,selectedAccount,revision,elapsed,clockUnavailable
    local startButton,closeButton,scoreButton,reviewButton,sharingLabel,recordBidsButton
    local dismissedNotice
    local buttons={}
    local sharingButtons={}
    local warnings={}
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then
            report("Distribution ERROR: "..tostring(reason))
            if hint then hint:SetText("ERROR: "..tostring(reason)) end
            if awardReview and awardReview:IsShown() and awardReviewText then
                awardReviewText:SetText("Cannot continue: "..tostring(reason).."\n\nClose this review, refresh the item and review it again.")
            end
        end
        return ok
    end
    local function authorize(write)
        Check(ledger,"Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state,ledger.actor)
        if write then
            Check(status.canWrite,"Writes disabled; check diagnostics")
            addon.Rules.RequireRole(ledger.state,ledger.actor,"lootmasters")
            addon.Rules.ActiveWeek(ledger.state,addon.Client.Clock())
        end
    end
    local function label(parent,x,y,width,value,font)
        local f=parent:CreateFontString(nil,"OVERLAY",font or addon.Font("Highlight"))
        f:SetPoint("TOPLEFT",x,y); f:SetWidth(width); f:SetJustifyH("LEFT")
        if value then f:SetText(value) end
        return f
    end
    local function warn(id,reason)
        local key=id..":"..tostring(reason)
        if not warnings[key] then warnings[key]=true; report("Distribution item data: "..tostring(reason)) end
    end
    local requested={}
    local function itemName(id)
        local named,reason=addon.Client.ItemName(id,ledger.practice)
        if named then return named end
        if reason then warn(id,reason) end
        if not requested[id] then
            requested[id]=true
            local api=type(C_Item)=="table" and C_Item or {}
            local loaded,why=Read("RequestLoadItemDataByID",api.RequestLoadItemDataByID,id)
            if not loaded then warn(id,why) end
        end
        return "Item #"..id
    end
    local tooltipOwned=false
    local function hideTooltip()
        if not tooltipOwned then return end
        tooltipOwned=false
        safe(function()
            local result,reason=Read("GameTooltip.Hide",GameTooltip and GameTooltip.Hide,GameTooltip)
            Check(result,reason)
        end)
    end
    local function showTooltip(owner,id)
        safe(function()
            Check(type(GameTooltip)=="table","Native tooltip unavailable")
            tooltipOwned=true
            for _,call in ipairs({
                {"SetOwner",owner,"ANCHOR_RIGHT"},{"SetHyperlink","item:"..id}
            }) do
                local result,reason=Read("GameTooltip."..call[1],GameTooltip[call[1]],GameTooltip,unpack(call,2))
                Check(result,reason)
            end
            if type(GameTooltip.AddLine) == "function" then
                local loot=ledger.state.loot
                local class=loot and loot.item==id and loot.price or addon.Client.ItemPriceClass(id)
                local price=addon.Rules.ItemCostLabel(ledger.state,id,class)
                local result,reason=Read("GameTooltip.AddLine",GameTooltip.AddLine,GameTooltip,price,1,0.82,0)
                Check(result,reason)
                local note,noteReason=Read("GameTooltip.AddLine",GameTooltip.AddLine,GameTooltip,
                    "Eligibility and affordability are checked separately when loot opens.",0.9,0.9,0.9)
                Check(note,noteReason)
            end
            local shown,showReason=Read("GameTooltip.Show",GameTooltip.Show,GameTooltip)
            Check(shown,showReason)
        end)
    end
    local function setIcon(texture,id)
        local api=type(C_Item)=="table" and C_Item or {}
        local values,reason=Read("GetItemIconByID",api.GetItemIconByID,id)
        if not values then warn(id,reason) end
        local value=values and values[1]
        local valid=type(value)=="number" and value>0 or type(value)=="string" and value~=""
        texture:SetTexture(valid and value or "Interface\\Icons\\INV_Misc_QuestionMark")
    end
    local MODES={need="Need",greed="Greed",disenchant="Disenchant",["progression-need"]="Progression Need",
        allocation="Progression (half price)",bid="Bid",auction="Auction"}
    local STAGES={collect="Taking choices",bidding="Bidding",rolling="Rolling",ready="Winner chosen",
        disenchant="No claims left"}
    local SOURCES={whisper="Whisper",popup="Popup",manual="Typed",raid="Raid chat"}
    local function specName(spec) return spec=="ms" and "Main" or spec=="os" and "Off" or "-" end
    local function awardCost(loot,claim)
        local bid=claim.mode=="bid"
        Check(not bid or loot.auction and loot.auction.price,"The auction price is not decided yet")
        return bid and loot.auction.price or claim.mode=="need" and loot.need or loot.greed
    end
    local function resolvedWinner()
        local loot=ledger and ledger.state.loot
        if not (loot and loot.stage=="ready" and loot.winner) then return end
        local claim=loot.claims[loot.winner]
        Check(claim and claim.character,"Resolved winner is unavailable")
        local cost=awardCost(loot,claim)
        return table.concat({loot.drop or loot.matrixEntry,loot.item,claim.character,cost},"\0"),
            claim.character,loot.item,cost
    end
    -- Seed from the loaded journal; a restored or replicated selection must never announce on a later write.
    local lastResolvedWinner=resolvedWinner()
    function self:PostWinnerSelected(event)
        local key,character,id,cost=resolvedWinner()
        local changed=key~=lastResolvedWinner
        lastResolvedWinner=key
        if not changed or not key or ledger.practice or ledger.committing~=event.id then return end
        local raid,reason=Read("IsInRaid",IsInRaid)
        if not raid or raid[1]~=true then
            report("Winner selected. No automatic RAID announcement: "..tostring(reason or "not in a raid")
                .."; announce manually.")
            return
        end
        local api=type(C_ChatInfo)=="table" and C_ChatInfo or {}
        if type(api.InChatMessagingLockdown)=="function" then
            local locked,why=Read("InChatMessagingLockdown",api.InChatMessagingLockdown)
            if not locked or locked[1]~=false then
                report("Winner selected. No automatic RAID announcement: "..tostring(why or "chat is locked")
                    .."; announce manually.")
                return
            end
        end
        local named=itemName(id)
        local item=named:find("^Item #") and ("item #"..id) or ("["..named.."]")
        local text=("PwB Loot: "..character.." wins "..item.." for "..cost.." DKP.")
            :gsub("[%c]"," "):gsub("|","||")
        -- Long item names fall back to the ID without truncating the winner or charge.
        if #text>255 then text=("PwB Loot: "..character.." wins item #"..id.." for "..cost.." DKP.")
            :gsub("[%c]"," "):gsub("|","||") end
        Check(#text<=255,"Winner announcement is too long; announce manually")
        -- The result was marked above, before any chat call; uncertain delivery is never retried.
        local values,why=Read("SendChatMessage",SendChatMessage,text,"RAID")
        if not values or values[1]==false then
            report("Winner selected. RAID announcement not confirmed: "..tostring(why or "chat call refused")
                .."; check raid chat before you announce manually. No automatic retry.")
        else
            report("Winner selected; RAID announcement call completed, delivery unverified.")
        end
    end
    local MEMBERSHIP={full="Full member",trial="Trial member",unverified="Membership not checked"}
    -- A player's choice in words: Need, Greed or Pass; a claim typed in chat and not checked yet; or still waiting.
    local function choiceText(row)
        if row.unverified then return (row.mode=="greed" and "Greed" or "Need").." (chat)" end
        if row.response=="Awaiting choice" then return "Waiting" end
        return (tostring(row.response):gsub("^%l",string.upper))
    end
    local function shortName(character)
        return type(character)=="string" and character:match("^([^%-]+)") or tostring(character)
    end
    local function modeName(mode) return MODES[mode] or tostring(mode) end
    -- One readable line per queue row instead of internal copy ids.
    local function queueResult(row)
        local award=row.award and ledger.state.awards[row.award]
        if row.status=="Awarded" and award then
            return shortName(row.recipient).."\n"..modeName(award.mode)..(addon.Rulesets.TracksDKP(ledger.state) and (" "..award.cost) or "")
        elseif row.status=="Disenchanted" then return "Disenchanted\n"..shortName(row.recipient)
        elseif row.status=="Reversed" then return "Reversed"
        elseif row.status=="Unassigned" then return "Not opened"
        elseif row.status=="Voided" then return "Voided"
        elseif tostring(row.status):find("^Guild bank") then return "Guild bank"
        elseif row.status=="Resolved - not awarded" or row.status=="ready" then
            return "Winner chosen"
        end
        return STAGES[row.status] or tostring(row.status)
    end
    local function storyOutcome(row,story)
        local award=story and story.award
        if row.status=="Awarded" and award then
            return "Awarded to "..row.recipient.." - "..modeName(award.mode)
                ..(addon.Rulesets.TracksDKP(ledger.state) and (", "..award.cost.." DKP") or "")
        elseif row.status=="Disenchanted" then return "Disenchanted by "..row.recipient.." (guild enchanter)"
        elseif row.status=="Reversed" and award then
            return "Reversed: was "..modeName(award.mode).." to "..row.recipient
        elseif tostring(row.status):find("^Guild bank") then
            return row.status..(row.proceeds and (" | proceeds: "..tostring(row.proceeds)) or "")
        elseif row.status=="Voided" then return "Voided copy: recorded by mistake or as a duplicate"
        elseif row.status=="Unassigned" then return "Not opened yet"
        end
        return tostring(row.status).." | Recipient: "..tostring(row.recipient)
    end
    local function storyPrice(row,story)
        if not addon.Rulesets.TracksDKP(ledger.state) then return "DKP: Not used" end
        local award=story and story.award
        if award then
            return "Need "..tostring(award.needPrice).." / Greed "..tostring(award.greedPrice).." DKP | "
                ..addon.FormatTime(award.time,"%a %d %b %H:%M")
        end
        local need,greed,name=addon.Rules.AutoPrice(addon.Client.ItemPriceClass(row.item),ledger.state)
        return need and ("Need "..need.." / Greed "..greed.." DKP ("..name:lower().." price)")
            or "Price: picked by the Loot Master when the item opens"
    end
    local function storyDetail(story)
        local award=story and story.award
        if not award then return "" end
        local trade=(award.tradeUntil or 0)>0 and ("tradable until "..addon.FormatTime(award.tradeUntil,"%H:%M"))
            or "not tradable"
        local lines={"Recorded by "..tostring(award.actor).." on "..addon.FormatTime(award.time,"%a %d %b %H:%M")
            .." | "..trade,
            "Second officer: "..(award.checker or "none").." | Note: "..tostring(award.reason or "-")}
        if award.reversalOf then lines[#lines+1]="Recorded as a trade correction of entry #"..award.reversalOf.."." end
        if #story.rows==0 then lines[#lines+1]="No claims or rolls were recorded for this copy." end
        return table.concat(lines,"\n")
    end
    -- States in words what Start call is about to decide, from the real rules run on a copy.
    local function previewText(preview,loot)
        local function who(id)
            local claim=loot.claims[id]
            return claim and claim.character or tostring(id)
        end
        if preview and preview.stage=="ready" and preview.winner then
            return "Start call picks "..who(preview.winner)..(preview.mode=="greed"
                and (preview.fallback and " (Greed: highest DKP, nobody can pay the price)." or " (Greed).")
                or " (top Need priority).")
        elseif preview and preview.stage=="rolling" then
            local names={}
            for id in pairs(preview.called) do names[#names+1]=who(id) end
            table.sort(names)
            local shown=table.concat(names,", ",1,math.min(#names,4))..(#names>4 and (" and "..(#names-4).." more") or "")
            return "Start call asks "..shown.." to /roll for "..(preview.mode=="greed" and "Greed" or "Need")
                ..(preview.tie and " (tied)." or ".")
        elseif preview and preview.stage=="disenchant" then
            return "Start call finds no one who can take it: the item goes to "
                ..(addon.Policy.Active(ledger.state) and "the guild bank." or "the guild enchanter.")
        end
        return "Start call resolves the highest DKP, or calls only the tied balances."
    end
    local function tableView(x,y,width,height,columns,rowHeight)
        local scroll=addon.ScrollArea(panel)
        scroll:SetPoint("TOPLEFT",x,y); scroll:SetSize(width,height)
        local child=CreateFrame("Frame",nil,scroll); child:SetSize(width-20,height); scroll:SetScrollChild(child)
        local offset,headers=0,{}
        for j,col in ipairs(columns) do
            local inset=j==1 and addon.TICK_INSET or 0
            headers[j]=label(panel,x+offset+inset,y+20,col.width-inset,col.title,addon.Font("Normal"))
            offset=offset+col.width
        end
        return {child=child,rows={},columns=columns,headers=headers,width=width-20,height=height,rowHeight=rowHeight or 30}
    end
    local function retitle(view,titles)
        for j,font in ipairs(view.headers) do font:SetText(titles[j] or "") end
    end
    -- Each row is its own shaded band; picked(data) puts the green tick on the selected row and marked(data) shows a
    -- row in gold (the winner). items: the first column starts with the item's icon.
    local function fill(view,rows,values,click,items,picked,marked)
        local height=view.rowHeight
        view.child:SetHeight(math.max(view.height,#rows*height))
        for i,data in ipairs(rows) do
            local row=view.rows[i]
            if not row then
                row=CreateFrame("Button",nil,view.child); row:SetSize(view.width,height)
                row:SetPoint("TOPLEFT",0,-(i-1)*height); row.cells={}
                addon.StyleRow(row,i)
                local offset=0
                for j,col in ipairs(view.columns) do
                    local inset=j==1 and addon.TICK_INSET+(items and 32 or 0) or 0
                    local cell=label(row,offset+inset,-2,col.width-inset-6)
                    cell:SetHeight(height-4); cell:SetJustifyV("MIDDLE"); cell:SetMaxLines(items and 2 or 1)
                    row.cells[j]=cell
                    offset=offset+col.width
                end
                row:SetScript("OnClick",function() safe(function() click(row.data) end) end)
                if items then
                    row.icon=row:CreateTexture(nil,"ARTWORK"); row.icon:SetSize(28,28)
                    row.icon:SetPoint("TOPLEFT",addon.TICK_INSET,-(height-28)/2)
                    row:SetScript("OnEnter",function() if row.data then showTooltip(row,row.data.item) end end)
                    row:SetScript("OnLeave",hideTooltip)
                end
                view.rows[i]=row
            end
            row.data=data
            for j,value in ipairs(values(data)) do row.cells[j]:SetText(tostring(value)) end
            addon.SelectRow(row,picked~=nil and picked(data))
            addon.MarkRow(row,marked~=nil and marked(data))
            if row.icon then setIcon(row.icon,data.item) end
            row:Show()
        end
        for i=#rows+1,#view.rows do
            view.rows[i].data=nil; addon.SelectRow(view.rows[i],false); addon.MarkRow(view.rows[i],false)
            view.rows[i]:Hide()
        end
    end
    local function fingerprint(data)
        local loot=data.loot
        return table.concat({data.token or "-",loot and loot.stage or "-",loot and loot.round or 0,
            loot and loot.winner or "-"},":")
    end
    local function guard(data,active)
        local expected=fingerprint(data)
        local id=data.selected and data.selected.id
        return function()
            authorize(true)
            Check(selection==id,"Selection changed; reopen the action for the intended item")
            local current=addon.Overview.Distribution(ledger,currentRun,selection)
            Check(current.selected and current.selected.id==id,"Selected item no longer available")
            if active then
                Check(current.isActive and fingerprint(current)==expected,"Item/call changed; review and reopen this action")
            else
                Check(not ledger.state.loot,"Finish or cancel the current item before opening another")
                Check(current.selected.status=="Unassigned","Only an unassigned observed copy can be opened")
            end
        end
    end
    -- Loot intake (since 0.1.51, moved here from Loot & attendance). Capture loot only stages the open loot
    -- window and Add drop records one copy by hand; staged loot is never a drop until its review is recorded.
    -- Recording drops needs the same overview role as the ledger's drop commands, not the Loot Master role.
    function intake.reason(live)
        local ok,why=pcall(function()
            Check(ledger,"Local ledger unavailable")
            addon.Rules.RequireOverview(ledger.state,ledger.actor)
            Check(status.canWrite,"Recording is off; see Diagnostics")
        end)
        if not ok then return tostring(why) end
        if live and not intake.capture then return "Loot capture unavailable; use Add drop" end
        if live and addon.Practice.Offline(ledger) then
            return "TEST MODE: live loot capture is disabled; use Add drop with fictional items"
        end
    end
    function intake.staged() return intake.capture~=nil and intake.capture:Staged() end
    -- The selected copy's boss, else the run's most recently credited boss.
    function intake.boss(run)
        local selected=self.data and self.data.run==run and self.data.selected
        if selected and type(selected.boss)=="number" then return selected.boss end
        local runState=run and ledger.state.runs[run]
        local boss,entry
        for ordinal,id in pairs(runState and runState.bosses or {}) do
            if not entry or (tonumber(id) or 0)>entry then boss,entry=ordinal,tonumber(id) or 0 end
        end
        return boss
    end
    function intake.openReview()
        local capture=intake.capture
        Check(intake.staged(),"Nothing captured yet: open the loot window, then Capture loot")
        if not intake.review then
            intake.review=addon.CaptureReviewUI.New(ledger,status,report,function(source,items,run,boss)
                capture:Commit(source,items,run,boss)
                currentRun,selection,selectedAccount,dismissedNotice,intake.voidArm=run,nil,nil,nil,nil
                if panel and panel:IsShown() then self:Refresh() end
            end,function(id)
                local named=itemName(id)
                return named:find("^Item #") and named or named.." (#"..id..")"
            end,function(row) showTooltip(row,row.data.item) end,hideTooltip,function()
                capture:Discard()
                if panel and panel:IsShown() then self:Refresh() end
            end)
            capture:SetReview(intake.review)
        end
        local boss=intake.boss(currentRun)
        intake.review:Show(capture.pending,currentRun or "",boss and tostring(boss) or "")
    end
    function intake.captureOrReview()
        if intake.staged() then intake.openReview(); return end
        local reason=intake.reason(true); Check(not reason,reason)
        if intake.capture:Capture() then intake.openReview() end
    end
    function intake.addDrop()
        local reason=intake.reason(false); Check(not reason,reason)
        local run=currentRun
        Check(run and ledger.state.runs[run],"Start a run first; drops belong to a run")
        local boss=intake.boss(run)
        openForm("drop",{run,boss},function()
            local why=intake.reason(false); Check(not why,why)
        end,{title="Add drop for run "..run.." | boss #"..(boss and tostring(boss) or "(pick)")})
    end
    function intake.refresh()
        if not intake.captureButton then return end
        local capture=intake.capture
        local rows,copies=0,0
        if intake.staged() then rows,copies=capture:Count() end
        local base,live=intake.reason(false),intake.reason(true)
        if rows>0 then
            intake.captureButton:SetText("Review loot ("..rows..")"); addon.Gate(intake.captureButton,base)
            addon.Gate(intake.discardButton,nil); intake.discardButton:Show()
            intake.text:SetText("Captured: "..rows..(rows==1 and " row, " or " rows, ")..copies
                ..(copies==1 and " copy" or " copies")..". Not recorded until you review it.")
        else
            intake.captureButton:SetText("Capture loot"); addon.Gate(intake.captureButton,live)
            intake.discardButton:Hide()
            intake.text:SetText(capture and capture.enabled and "Auto capture is on: opening a corpse stages its loot."
                or "Loot in: capture the open loot window, or add a drop by hand.")
        end
        addon.Gate(intake.addButton,base
            or not (currentRun and ledger.state.runs[currentRun]) and "Start a run first; drops belong to a run" or nil)
        intake.autoButton:SetText("Auto capture: "..(capture and capture.enabled and "ON" or "OFF"))
        addon.Gate(intake.autoButton,live or rows>0 and not capture.enabled
            and "Review or discard the staged capture before enabling capture" or nil)
    end
    -- Officers who may check this award: not the recorder's or the winner's account, same rules the ledger enforces.
    local function eligibleCheckers(winnerId)
        local s=ledger.state
        local own=s.characters[ledger.actor]
        local config=s.config or {}
        local synced=config.syncedRoles and config.syncedRoles.officers
        local inGroup={}
        local groupOK,group=pcall(addon.Client.GroupCharacters)
        if groupOK and type(group)=="table" then for _,name in ipairs(group) do inGroup[name]=true end end
        local list,seen={},{}
        for _,names in ipairs({config.officers or {},synced or {}}) do
            for _,listedName in ipairs(names) do
                -- A name recorded before 0.1.45 is offered as the name its character is registered under now.
                local name=addon.Rules.RegisteredName(s,listedName)
                local id=name and s.characters[name]
                local account=id and s.accounts[id]
                if account and not account.departed and id~=own and id~=winnerId and not seen[name]
                    and addon.Rules.RoleSource(s,name,"officers") then
                    seen[name]=true; list[#list+1]=name
                end
            end
        end
        table.sort(list,function(a,b)
            local x,y=inGroup[a] and 1 or 0,inGroup[b] and 1 or 0
            if x~=y then return x>y end
            return a<b
        end)
        -- A group test offers the fictional test checker first (it records at once), then only players who
        -- joined the test, because nobody else can answer an approval request on the test channel.
        if addon.Practice.Networked(ledger) then
            local joined,filtered={},{}
            for _,name in ipairs(hooks and hooks.groupJoined and hooks.groupJoined() or {}) do joined[name]=true end
            for _,name in ipairs(list) do
                if name==addon.Practice.GROUP_CHECKER then table.insert(filtered,1,name)
                elseif joined[name] then filtered[#filtered+1]=name end
            end
            list=filtered
        end
        return list,inGroup
    end
    local function remoteApproval()
        if not getSync then return false end
        local ok,state=pcall(function()
            local sync=getSync()
            return sync and sync:Status()
        end)
        return ok and type(state)=="table" and state.mode=="host" and state.enforce==true
    end
    local function renderReview()
        local context=awardReviewContext
        if not (awardReview and context) then return end
        local waiting=context.frozen~=nil
        local officer=context.required and context.officers[context.officerIndex] or nil
        if not context.required then
            awardOfficerText:SetText("Second officer: not required for this award")
        elseif officer then
            awardOfficerText:SetText("Second officer: "..officer..(context.inGroup[officer] and " (in your group)" or ""))
        else
            awardOfficerText:SetText("Second officer: none eligible")
        end
        local ready=not waiting and (not context.required or officer~=nil)
        for _,control in ipairs(awardConfirm) do control:SetEnabled(ready) end
        awardOfficerChange:SetEnabled(not waiting and context.required and #context.officers>1 or false)
        if context.required then awardOfficerChange:Show() else awardOfficerChange:Hide() end
        local function height(font,width)
            return font.GetStringHeight and font:GetStringHeight() or addon.Overview.TextHeight(font:GetText(),width,18,18)
        end
        local officerY=64+height(awardReviewText,66)
        awardOfficerText:SetPoint("TOPLEFT",25,-officerY)
        awardOfficerChange:SetPoint("TOPLEFT",445,-officerY+3)
        local noteY=officerY+math.max(26,height(awardOfficerText,48))+6
        awardWaitText:SetPoint("TOPLEFT",25,-noteY)
        awardReview:SetHeight(noteY+height(awardWaitText,66)+104)
    end
    local function reviewIntro(context)
        local officer=context.required and context.officers[context.officerIndex] or nil
        if not context.required then
            return "Nothing is recorded until you press Confirm."
        elseif officer and officer==addon.Practice.GROUP_CHECKER and addon.Practice.Networked(ledger) then
            return "Group test: the test checker approves at once. Use Change officer to pick a player who joined "
                .."and try the real one-tap approval on their PC."
        elseif not officer then
            return "No second officer can check this. It needs an officer who is neither you nor the winner. "
                .."Add one in Settings, or use Open full form."
        elseif context.remote then
            return "Confirm sends "..officer.." a one-tap request. The award is recorded when they approve it."
        end
        if addon.Practice.Offline(ledger) then return "Use the fictional checker for this rehearsal. No approval request is sent." end
        return "Ask "..officer.." to check the award before you confirm. No approval request is sent from this PC."
    end
    local function stopWaiting(context,message)
        context.frozen,context.poll=nil,nil
        awardWaitText:SetText(message)
        renderReview()
    end
    local function attemptAward(context)
        local ok,result,receipt=pcall(addon.Console.Run,ledger,context.frozen,status.canWrite)
        if ok then
            if awardReview then awardReview:Hide() end
            -- Chat gets the one-line receipt; the full ledger state behind it is a tab-separated table.
            report(receipt)
            if hooks.awardReceipt then hooks.awardReceipt(result,receipt) end
            return
        end
        local reason=tostring(result)
        local checker=context.frozen and context.checkerName
        if checker and (reason:find("Remote approval requested from",1,true)
            or reason:find("Waiting for "..checker.." to approve",1,true)) then
            context.waitingSince=context.waitingSince or addon.Client.Clock()
            context.poll=0
            awardWaitText:SetText("Waiting for "..checker.." to approve with one tap. "
                .."The award is recorded as soon as they do (up to 10 minutes).")
            renderReview()
            return
        end
        stopWaiting(context,"Not recorded: "..reason)
    end
    local function pollAward(context)
        local ok,why=pcall(function()
            authorize(true)
            if addon.Client.Clock()-(context.waitingSince or 0)>=APPROVAL_WAIT then
                error("No answer from "..tostring(context.checkerName).." in 10 minutes. "
                    .."Cancel and confirm again, or pick another second officer.",0)
            end
            if #ledger.database.events~=context.events then
                error("The journal changed while waiting. Review the award again.",0)
            end
            context.check()
        end)
        if not ok then return stopWaiting(context,"Not recorded: "..tostring(why)) end
        attemptAward(context)
    end
    local function confirmAward(tradable)
        authorize(true)
        local context=awardReviewContext
        Check(context,"Award review expired; reopen it")
        Check(#ledger.database.events==context.events,"Journal changed; review the award again")
        context.check()
        Check(not context.frozen,"Waiting for an approval; Cancel to start over")
        local checker=context.required and context.officers[context.officerIndex] or nil
        Check(not context.required or checker,"No eligible second officer for this award")
        -- The first press fixes the payload; a retry must be identical or the officer is asked again.
        local tradeUntil=tradable and addon.Client.Clock()+TRADE_WINDOW or 0
        context.frozen=table.concat({"award",context.character,context.mainSpec and "yes" or "no",tradeUntil,
            AWARD_EVIDENCE,checker or "-"},"|")
        context.checkerName,context.waitingSince=checker,nil
        attemptAward(context)
    end
    local function showAwardReview(data)
            authorize(true)
            local check=guard(data,true)
            check()
            local loot=data.loot
            Check(loot and loot.stage=="ready" and loot.winner,"No resolved winner to review")
            local claim=loot.claims[loot.winner]
            Check(claim and claim.character,"Resolved winner is unavailable")
            local account=ledger.state.accounts[loot.winner]
            Check(account,"Winner account is unavailable")
            local current=addon.Rules.Balance(account)
            local bid=claim.mode=="bid"
            local cost=awardCost(loot,claim)
            local roll=loot.rolls and loot.rolls[loot.winner]
                or loot.roundRolls and loot.roundRolls[loot.winner]
            local expectedEvents=#ledger.database.events
            local required=addon.Policy.Active(ledger.state) or addon.Rules.RecipientIsLM(ledger.state,loot.winner)
            local officers,inGroup=eligibleCheckers(loot.winner)
            awardReviewContext={check=check,events=expectedEvents,character=claim.character,required=required,
                officers=officers,inGroup=inGroup,officerIndex=1,remote=remoteApproval(),
                mainSpec=bid and claim.bidSpec=="ms" or claim.mode=="need" and claim.mainSpecNeed==true}
            if not awardReview then
                awardReview=CreateFrame("Frame","CappedDKPAwardReview",UIParent,"BackdropTemplate")
                awardReview:Hide(); awardReview:SetSize(610,420); awardReview:SetPoint("CENTER")
                awardReview:SetClampedToScreen(true); awardReview:SetFrameStrata("FULLSCREEN_DIALOG")
                awardReview:EnableMouse(true)
                awardReview:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                    edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
                -- A dialog over Raid night, like the record forms: it never hides the window it came from.
                addon.SolidWindow(awardReview,"FULLSCREEN_DIALOG")
                if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPAwardReview" end
                local close=CreateFrame("Button",nil,awardReview,"UIPanelCloseButton")
                close:SetPoint("TOPRIGHT",-5,-5)
                label(awardReview,25,-25,550,"Confirm award",addon.Font("NormalLarge"))
                awardReviewText=label(awardReview,25,-52,550,"")
                awardOfficerText=label(awardReview,25,-150,410,"",addon.Font("Normal"))
                awardWaitText=label(awardReview,25,-180,550,"")
                local function button(title,x,y,width,callback)
                    local control=CreateFrame("Button",nil,awardReview,"UIPanelButtonTemplate")
                    control:SetSize(width,27); control:SetPoint("BOTTOMLEFT",x,y)
                    control:SetText(title); control:SetScript("OnClick",function() safe(callback) end)
                    return control
                end
                awardOfficerChange=CreateFrame("Button",nil,awardReview,"UIPanelButtonTemplate")
                awardOfficerChange:SetSize(130,25); awardOfficerChange:SetPoint("TOPLEFT",445,-200)
                awardOfficerChange:SetText("Change officer")
                awardOfficerChange:SetScript("OnClick",function()
                    safe(function()
                        local context=awardReviewContext
                        Check(context and context.required and not context.frozen,"Nothing to change")
                        context.officerIndex=context.officerIndex%#context.officers+1
                        awardWaitText:SetText(reviewIntro(context))
                        renderReview()
                    end)
                end)
                awardConfirm={
                    button("Confirm - not tradable",25,62,265,function() confirmAward(false) end),
                    button("Confirm - tradable 2h",305,62,265,function() confirmAward(true) end)
                }
                awardFullForm=button("Open full form",25,22,190,function()
                    authorize(true)
                    local context=awardReviewContext
                    Check(context,"Award review expired; reopen it")
                    Check(#ledger.database.events==context.events,"Journal changed; review the award again")
                    context.check()
                    Check(not context.frozen,"Waiting for an approval; Cancel to start over")
                    awardReview:Hide()
                    openForm("award",{context.character},function()
                        Check(#ledger.database.events==context.events,"Journal changed; review the award again")
                        context.check()
                    end)
                end)
                button("Cancel",235,22,110,function()
                    awardReview:Hide()
                    awardReviewContext=nil
                end)
                awardReview:SetScript("OnHide",function()
                    local context=awardReviewContext
                    if context and context.frozen then context.frozen=nil end
                end)
                awardReview:SetScript("OnUpdate",function(_,delta)
                    local context=awardReviewContext
                    if not (awardReview:IsShown() and context and context.frozen) then return end
                    context.poll=(context.poll or 0)+(delta or 0)
                    if context.poll<APPROVAL_POLL then return end
                    context.poll=0
                    safe(function() pollAward(context) end)
                end)
                -- Hooked last: a later SetScript would drop the dimmer's OnShow/OnHide hooks.
                addon.Dimmed(awardReview)
            end
            awardReviewText:SetText(
                "Item: "..itemName(loot.item).."\n"
                .."Winner: "..claim.character.."\n"
                ..(bid and ("Bid: "..claim.bid.." DKP, "..(claim.bidSpec=="ms" and "main" or "off").." spec. Pays "
                    ..cost.." DKP ("..addon.Auction.PRICE_NAMES[loot.auction.rule]..")\n")
                    or "Choice: "..modeName(claim.mode).." for "..cost.." DKP\n")
                .."DKP: "..current.." now, "..(current-cost).." after\n"
                ..(loot.major and not bid and "Marked a major upgrade when opened: Need can go down to -200. Check this too.\n" or "")
                .."Roll: "..tostring(roll or "not needed")
            )
            awardWaitText:SetText(reviewIntro(awardReviewContext))
            renderReview()
            awardReview:Show()
            if type(awardReview.Raise)=="function" then awardReview:Raise() end
    end
    -- Inline post-commit announcement: opt-in, attempted once, never retried, outcome shown as observed.
    local function announce()
        Check(not ledger.practice,"TEST MODE: announcements are disabled")
        local pending=announcement
        Check(pending,"No recorded award to announce")
        Check(pending.attempted~=true,"Announcement already attempted; verify chat before any manual retry")
        pending.attempted=true
        local values,reason=Read("SendChatMessage",SendChatMessage,pending.message,"RAID")
        if not values then
            local noCall=type(SendChatMessage)~="function"
                or reason and reason:find("cannot be safely inspected",1,true)
            if noCall then
                pending.outcome="No message was sent: this PC can't safely send or check the chat call. "
                    .."Announce manually; automatic retry is disabled for this award."
                report("Award recorded. No RAID message sent; use the displayed text manually.")
            else
                pending.outcome="Send was attempted but could not be verified: "..tostring(reason)
                    ..". Check raid chat before announcing manually; do not retry blindly."
                report("Award recorded. RAID announcement outcome is uncertain; check chat before retrying.")
            end
        else
            pending.outcome="SendChatMessage returned without an error. Delivery is not verified; "
                .."check raid chat before any manual retry."
            report("Award recorded; RAID announcement call completed, delivery unverified.")
        end
        self:Refresh()
    end
    -- After a commit Raid night shows the awarded copy with its optional announcement, instead of a separate window.
    -- Only an award this client just recorded offers it; replicated ones (even this character's own, returned by a
    -- peer after a lost session) only refresh the view, because the recording client announces.
    function self:PostAwardCommitted(event)
            Check(not ledger.practice,"TEST MODE: announcements are disabled")
            local stored=type(event)=="table" and type(event.id)=="number"
                and ledger.database.events[event.id]
            Check(stored and stored.kind=="award" and stored.result,
                "Only a committed award can be announced")
            if lastNoticedAward==stored.id then return end
            lastNoticedAward=stored.id
            -- Any committed award leaves an open review stale: its item is finished or the journal moved on.
            awardReviewContext=nil
            if awardReview and awardReview:IsShown() then awardReview:Hide() end
            if ledger.committing~=stored.id then return end
            local result=stored.result
            local character=stored.data and stored.data.character
            Check(type(character)=="string" and type(result.item)=="number"
                and type(result.cost)=="number" and type(result.mode)=="string",
                "Committed award details are incomplete; announce manually")
            local named=itemName(result.item)
            local item=named:find("^Item #") and ("item #"..result.item) or ("["..named.."]")
            local text="PwB Loot: "..character.." received "..item.." ("..modeName(result.mode)
                ..", "..result.cost.." DKP)."
            text=text:gsub("[%c]"," "):gsub("|","||")
            announcement={award=stored.id,message=text,attempted=false}
            local record=ledger.state.awards[stored.id]
            if record then
                currentRun=record.run
                selection=record.drop and ledger.state.drops[record.drop] and record.drop or ("award:"..stored.id)
            end
            selectedAccount,dismissedNotice=nil,nil
            if panel and panel:IsShown() then self:Refresh() else self:Show() end
    end
    local function action(index,title,callback)
        local b=buttons[index]; b:SetText(title); b.callback=callback; b:SetEnabled(true); b:Show()
        return b
    end
    local function waitingFor(loot)
        local waiting=0
        for id in pairs(loot.offers or {}) do if not loot.claims[id] then waiting=waiting+1 end end
        return waiting
    end
    -- Automatic roll parsing is unverified and off in test mode (a group test reads real rolls), so the control
    -- states that before it is clicked.
    local function syncRollToggle()
        if not rollToggle then return end
        if addon.Practice.Offline(ledger) then
            rollToggle:SetText("Roll hints: n/a in test mode"); rollToggle:Disable()
        elseif rollCapture then
            rollToggle:SetText("Roll hints: "..(rollCapture:IsEnabled() and "ON" or "OFF")); rollToggle:Enable()
        else
            rollToggle:SetText("Roll hints: unavailable"); rollToggle:Disable()
        end
    end
    -- Runs in the order they were started; Older / Newer step through them, newest first by default.
    local function orderedRuns()
        local list={}
        for id,state in pairs(ledger.state.runs or {}) do list[#list+1]={id=id,entry=tonumber(state.entry) or 0} end
        table.sort(list,function(a,b) return a.entry<b.entry end)
        return list
    end
    local function refreshNow()
        if not nowText then return end
        local ok,text,label,action=pcall(hooks.now or function() end)
        if not ok or not text then nowText:SetText(""); nowButton.action=nil; nowButton:Hide(); return end
        nowText:SetText("Now: "..text)
        -- Loot steps already have their buttons below; Continue loot would only reopen this window.
        if label and action and label~="Continue loot" and not ledger.state.loot then
            nowText:SetWidth(555); nowButton:SetText(label); nowButton.action=action; nowButton:Show()
        else nowText:SetWidth(735); nowButton.action=nil; nowButton:Hide() end
    end
    self.RefreshNow=refreshNow
    function self:Refresh()
        authorize()
        hideTooltip()
        syncRollToggle()
        refreshNow()
        local chatText,chatWarning=""
        local auctionLoot=ledger.state.loot and ledger.state.loot.auction and ledger.state.loot
        if auctionLoot then
            if ledger.auctionBids and (auctionLoot.stage=="collect" or auctionLoot.stage=="bidding") then
                chatText,chatWarning=ledger.auctionBids:Status()
            end
        elseif ledger.state.loot and ledger.state.loot.council then
            if ledger.councilAnswers then chatText,chatWarning=ledger.councilAnswers:Status() end
        elseif ledger.chatClaims and ledger.state.loot then chatText,chatWarning=ledger.chatClaims:Status() end
        if chatStatus then
            chatStatus:SetText(chatText)
            if chatWarning then chatStatus:SetTextColor(1,0.55,0.1) else chatStatus:SetTextColor(1,1,1) end
        end
        if currentRun and not ledger.state.runs[currentRun] then currentRun=nil end
        local data=addon.Overview.Distribution(ledger,currentRun,selection)
        -- A newly opened item takes over the view, so its actions are on screen without pressing Active item.
        -- Browsing other copies stays possible while that same item is open.
        if ledger.state.loot and data.token and data.token~=followedToken then
            followedToken=data.token
            if not data.isActive then
                currentRun,selection,selectedAccount,dismissedNotice=nil,nil,nil,nil
                data=addon.Overview.Distribution(ledger,nil,nil)
            end
        end
        if not data.selected then
            selection=nil; data=addon.Overview.Distribution(ledger,currentRun)
        end
        currentRun=data.run
        selection=data.selected and data.selected.id
        self.data=data
        local runs,position=orderedRuns(),0
        for i,entry in ipairs(runs) do if entry.id==data.run then position=i end end
        olderButton:SetEnabled(position>1); newerButton:SetEnabled(position>0 and position<#runs)
        activeButton:SetEnabled(ledger.state.loot~=nil)
        local runState=data.run and ledger.state.runs[data.run]
        titleText:SetText((ledger.practice and "TEST MODE | " or "").."Raid night - "..(runState
            and ((addon.Rules.RaidNames()[runState.raid] or runState.raid)..", group "..runState.group
                ..", "..addon.FormatTime(runState.started,"%a %d %b"))
            or "no runs yet"))
        -- Staged capture rows lead the list until they are reviewed; they are not drops yet.
        local queueRows={}
        if intake.staged() then
            for i,row in ipairs(intake.capture.pending) do
                queueRows[#queueRows+1]={staged=true,index=i,item=row.item,quantity=row.quantity}
            end
        end
        for _,row in ipairs(data.drops) do queueRows[#queueRows+1]=row end
        fill(queue,queueRows,function(row)
            if row.staged then return {itemName(row.item),"Captured x"..row.quantity.."\nnot recorded"} end
            return {itemName(row.item),queueResult(row)}
        end,function(row)
            if row.staged then intake.openReview(); return end
            selection=row.id; selectedAccount=nil; dismissedNotice=nil; self:Refresh()
        end,true,
            function(row) return not row.staged and selection==row.id end)
        intake.refresh()
        local selected=data.selected
        local story=not data.isActive and data.story or nil
        historyLine=""
        if selected then
            header:SetText((ledger.practice and "TEST MODE | " or "")..itemName(selected.item))
            setIcon(icon,selected.item); icon:Show()
            outcome:SetText(data.isActive and (data.loot.winner and
                "Winner: "..data.loot.claims[data.loot.winner].character.." (not awarded yet)"
                or data.loot.stage=="disenchant" and (addon.Policy.Active(ledger.state)
                    and "Nobody can take it: record what the guild bank gets for it"
                    or "Nobody can take it: it goes to the guild enchanter")
                or "Open item: no winner yet")
                or storyOutcome(selected,story))
            if not data.isActive then historyLine=storyPrice(selected,story) end
        else
            header:SetText((ledger.practice and "TEST MODE | " or "")..(data.run and "No loot recorded for this run yet" or "No runs yet"))
            outcome:SetText(data.run and "Loot appears here after Capture loot or Add drop (bottom left)."
                or "Start run when the raid begins; kills and loot then collect here.")
            icon:Hide()
        end
        local awarded,open=0,0
        for _,row in ipairs(data.drops) do
            if row.status=="Awarded" or row.status=="Disenchanted" or tostring(row.status):find("^Guild bank") then awarded=awarded+1
            elseif row.status~="Voided" and row.status~="Reversed" then open=open+1 end
        end
        local bosses=0
        for _ in pairs(runState and runState.bosses or {}) do bosses=bosses+1 end
        groups:SetText(data.isActive and data.loot.council and ("Officer council: players answer main spec, off spec or pass. "
                ..(data.loot.council.mainSpecFirst==false and "Both specs compete together. " or "Main spec comes first. ")
                ..(addon.Rulesets.TracksDKP(ledger.state) and "An officer sets the cost (at most the player's DKP). " or "DKP: Not used. ")
                .."A second officer checks. "
                .."Nobody interested: guild bank.")
            or data.isActive and data.loot.auction and (addon.Rulesets.Label(ledger.state)..": minimum "..data.loot.auction.minimum
                .." DKP; the winner pays "..addon.Auction.PRICE_NAMES[data.loot.auction.rule]
                ..(data.loot.auction.mainSpecFirst==false and ". Both specs compete together; equal top bids /roll."
                    or ". Main-spec bids beat off-spec bids; equal top bids /roll."))
            or data.isActive and needSummary(data)
            or (runState and ("This run: "..bosses..(bosses==1 and " boss" or " bosses").." credited, "
                ..#data.drops..(#data.drops==1 and " item, " or " items, ")..awarded.." handed out, "
                ..open.." still open.") or ""))
        local chosen
        local function pick(row) selectedAccount=row.account; dismissedNotice=nil; self:Refresh() end
        addon.LearnClasses(ledger)
        if data.isActive and data.loot.stage=="bidding" then
            -- Receipts stay private; the officer confirms the complete list after the deadline.
            local rows,s={},ledger.state
            for _,bid in ipairs(ledger.auctionBids and ledger.auctionBids:List() or {}) do
                local a=s.accounts[bid.id]
                rows[#rows+1]={account=bid.id,character=bid.character,bid=bid.amount,bidSpec=bid.spec,
                    source=bid.source,balance=a and addon.Rules.Balance(a) or "-",
                    membershipStatus=a and addon.Rules.Status(s,a),
                    eligibility="Bid "..bid.amount.." DKP, "..(bid.spec=="ms" and "main spec" or "off spec")
                        .." ("..(SOURCES[bid.source] or bid.source):lower()..")"}
            end
            retitle(candidates,{"Character","Spec","Bid","From","DKP","","",""})
            fill(candidates,rows,function(row)
                if row.account==selectedAccount then chosen=row end
                return {row.character,specName(row.bidSpec),row.bid,SOURCES[row.source] or row.source,row.balance,"","",""}
            end,pick,false,function(row) return row.account==selectedAccount end)
        elseif data.isActive and data.loot.council then
            retitle(candidates,{"Character","Answer","From","DKP","Items won","","",""})
            fill(candidates,data.candidates,function(row)
                if row.account==selectedAccount then chosen=row end
                return {row.character,row.answer=="pass" and "Pass" or specName(row.answer),
                    SOURCES[row.source] or row.source,row.balance,row.count,"","",""}
            end,pick,false,function(row) return row.account==selectedAccount end)
        elseif data.isActive and data.loot.auction then
            local stage=data.loot.stage
            retitle(candidates,{"Character","Spec","Bid",stage=="ready" and "Result" or "Called","Roll","First roll",
                "DKP","Items won"})
            fill(candidates,data.candidates,function(row)
                if row.account==selectedAccount then chosen=row end
                local fourth=stage=="ready" and (row.account==data.loot.winner and "Winner" or "-")
                    or row.called and "Yes" or "-"
                return {row.character,specName(row.bidSpec),row.bid and (row.active and row.bid or "Withdrawn") or "-",
                    fourth,row.roll or "-",row.standing or "-",row.balance,row.count}
            end,pick,false,function(row) return row.account==selectedAccount end,
                function(row) return stage=="ready" and row.account==data.loot.winner end)
        elseif data.isActive then
            local stage=data.loot.stage
            retitle(candidates,{"Character","Group","Choice",stage=="collect" and "Outcome"
                or stage=="ready" and "Result" or "Called","Roll","First roll","DKP","Items won"})
            fill(candidates,data.candidates,function(row)
                if row.account==selectedAccount then chosen=row end
                local fourth=stage=="collect" and (row.outlook or "-")
                    or stage=="ready" and (row.account==data.loot.winner and "Winner" or "-")
                    or row.called and "Yes" or "-"
                return {row.character,row.group or "-",
                    choiceText(row),fourth,row.roll or "-",row.standing or "-",row.balance,row.count}
            end,pick,false,function(row) return row.account==selectedAccount end,
                function(row) return stage=="ready" and row.account==data.loot.winner end)
        else
            retitle(candidates,story and #story.rows>0
                and {"Character","","Choice","Result","Last roll","First roll","",""} or {})
            fill(candidates,story and story.rows or {},function(row)
                local mine=row.account~=nil and row.account==selectedAccount
                if mine then chosen=row end
                return {row.character,"",(tostring(row.choice):gsub("^%l",string.upper)),
                    row.won and "Won" or row.withdrawn and "Withdrawn" or "",
                    row.roll or "",row.standing or "","",""}
            end,pick,false,function(row) return row.account~=nil and row.account==selectedAccount end,
                function(row) return row.won end)
        end
        for _,row in ipairs(candidates.rows) do
            if row.data then addon.PaintName(row.cells[1],row.data.character) end
        end
        if not chosen then selectedAccount=nil end
        if chosen then
            local ok,text=pcall(addon.Overview.PlayerDetails,ledger,data.run,chosen.character,itemName)
            detail:SetText((chosen.eligibility and (chosen.eligibility..". "
                ..(MEMBERSHIP[chosen.membershipStatus] or tostring(chosen.membershipStatus)).."\n") or "")
                ..(ok and text or ("No current details for "..chosen.character..".")))
        elseif data.isActive and data.loot.council then
            detail:SetText("Click a player to see their DKP and loot. Answers stay with the officers; "
                .."the council decides and a second officer checks the award.")
        elseif data.isActive and data.loot.auction then
            detail:SetText(data.loot.auction.profile=="pwb"
                and "Select a bid for player details. Private officer receipts; tied top bids /roll."
                or "Click a bid to see that player's DKP and loot. Bids stay private until Record bids; equal top bids /roll.")
        elseif data.isActive then
            detail:SetText("Click a player to see their DKP and loot. A claim typed in chat counts only after you verify it.\n"
                .."Roll is this roll call; First roll is the first one (a tie uses Roll).")
        else
            detail:SetText(story and storyDetail(story) or "")
        end
        if chosen and data.isActive and data.loot.stage=="rolling" and rollCapture then
            local suggestion=rollCapture:For(data.loot,chosen.character)
            if suggestion then
                detail:SetText(detail:GetText().."\nSeen in chat: /roll "..suggestion.value
                    ..". Check it in chat before you enter it.")
            end
        end
        for _,b in ipairs(buttons) do b.callback=nil; b:Hide() end
        for _,b in ipairs(sharingButtons) do b:Hide() end
        sharingLabel:Hide()
        startButton,closeButton,scoreButton,recordBidsButton=nil,nil,nil,nil
        if reviewButton then reviewButton:Hide(); hint:SetWidth(735) end
        if not (data.isActive and data.loot.stage=="collect") then dismissedNotice=nil end
        local writable,why=pcall(function() authorize(true) end)
        local okClock,now=pcall(addon.Client.Clock)
        local s=ledger.state
        -- Announcing is raid chat, not a ledger write, so its button and outcome stay visible when writes are not.
        local pending=not data.isActive and not s.loot and announcement and story and story.finish
            and announcement.award==story.finish.id and announcement or nil
        if pending and not pending.attempted then
            hint:SetText("Award recorded. Announce it in raid chat if you like"
                ..(writable and ", then open the next item." or "."))
            action(1,"Announce in RAID",announce)
        elseif pending then
            hint:SetText(pending.outcome or "Announcement sent once; check raid chat before you try again.")
        elseif not writable and (not s.week or okClock and now>=s.week.finish) then
            hint:SetText("Start the raid week first (see Now above). Then runs and loot can be recorded.")
        elseif not writable then hint:SetText("Read-only: "..tostring(why))
        elseif not selected then
            hint:SetText(intake.staged() and "Captured loot is waiting: press Review loot to check it before recording."
                or "Open the corpse and press Capture loot, or use Add drop. Nothing opens by itself.")
        elseif not data.isActive then
            if s.loot then
                hint:SetText("Just looking: another item is open. Active item goes back to it.")
            elseif selected.status=="Unassigned" then
                hint:SetText("Not opened yet. Announce it in raid, then press Open item.")
            else
                hint:SetText("Finished. Pick another item on the left, or Capture loot for the next drop.")
            end
            if not s.loot and selected.status=="Unassigned" and s.drops[selection] then
                action(1,"Open item",function()
                    local check=guard(data,false); check(); openForm("opendrop",{selection},check)
                end)
            end
        else
            local loot=data.loot
            -- Buttons fill from slot 1; the first one added is the next step and renders as the wide primary action.
            local slot=0
            local function add(title,callback)
                slot=slot+1
                return action(slot,title,callback)
            end
            local function formAction(title,name,prefill)
                return add(title,function()
                    local check=guard(data,true); check(); openForm(name,prefill,check)
                end)
            end
            local function runAction(title,name)
                return add(title,function() guard(data,true)(); command(name); self:Refresh() end)
            end
            -- An auction or council item shares Host popups and Publish; the Invite offer is for Need/Greed
            -- eligibility only. A group test hosts popups by itself on the test channels; a solo test has none.
            local function sharing(collect)
                local auction=loot.auction~=nil or loot.council~=nil
                local text="Popup sharing"
                if addon.Practice.Networked(ledger) then
                    text=loot.council and "Group test: everyone in the test gets the council popup and can answer in chat."
                        or auction and "Group test: everyone in the test gets the bid popup and can whisper you a bid."
                        or "Group test: popups reach the test group through the Group test panel."
                elseif ledger.practice then
                    text=loot.council and "Popups are off in test mode; use Record answer."
                        or auction and "Popups are off in test mode; use Add bid."
                        or "Popups are off in test mode; use Manual choice."
                end
                sharingLabel:SetText(text)
                sharingLabel:SetWidth(ledger.practice and 735 or 120)
                sharingLabel:Show()
                if ledger.practice then return end
                for i,b in ipairs(sharingButtons) do
                    if i==3 or collect and (i==1 or not auction) then b:Show(); b:Enable() end
                end
            end
            if loot.council then
                local interest=addon.Rulesets.CouncilInterest(loot)
                hint:SetText(interest
                    and ("Officer council. Choose who gets it ("
                        ..(loot.council.mainSpecFirst==false and "both specs compete together" or "main spec before off spec")
                        .."), then press Council award ")
                        ..(addon.Rulesets.TracksDKP(ledger.state) and "and enter the cost: whole DKP, at most their balance."
                            or "and record the checked handover. DKP: Not used.")
                    or "Officer council. Announce the item; answers arrive from the popup, raid chat or whispers, "
                        .."or record one yourself. If nobody wants it, send it to the guild bank.")
                if chosen and chosen.awardable then
                    formAction("Council award","councilaward",{chosen.character})
                end
                formAction("Record answer","councilanswer",chosen and {chosen.character})
                if addon.Rulesets.Specials(ledger.state) then formAction("Special assignment","specialaward") end
                if not interest then formAction("Guild bank / proceeds","bank") end
                sharing(true)
            elseif loot.auction and loot.stage=="collect" then
                hint:SetText(addon.Rulesets.Label(ledger.state)..". Announce the item in raid, then press Open bidding. Bidding stays open "
                    ..loot.auction.window.." seconds.")
                formAction("Open bidding","bidopen")
                if addon.Rulesets.Specials(ledger.state) then formAction("Special assignment","specialaward") end
                sharing(true)
            elseif loot.stage=="bidding" then
                local count=ledger.auctionBids and ledger.auctionBids:Count() or 0
                hint:SetText((count==0 and "No bids yet." or count..(count==1 and " bid so far." or " bids so far."))
                    .." Private receipts are saved now. Changes lock at the deadline; an officer checks the final bids.")
                recordBidsButton=add("Record bids",function()
                    guard(data,true)()
                    openForm("confirmbids",nil,guard(data,true))
                    selectedAccount=nil
                    self:Refresh()
                end)
                local addBid=formAction("Add bid","addbid",chosen and {chosen.character})
                addBid.bidEdit=true
                if chosen then
                    local removeBid=add("Remove bid",function()
                        guard(data,true)()
                        ledger.auctionBids:Remove(chosen.account)
                        selectedAccount=nil
                        self:Refresh()
                    end)
                    removeBid.bidEdit=true
                end
                sharing(true)
            elseif loot.stage=="collect" then
                local waiting=waitingFor(loot)
                local unverified=ledger.chatClaims and ledger.chatClaims:Count() or 0
                local cues={}
                if dismissedNotice then cues[#cues+1]=dismissedNotice end
                if unverified>0 and chosen and chosen.unverified then
                    cues[#cues+1]="Check "..chosen.character.."'s "..(chosen.mode=="greed" and "Greed" or "Need")
                        .." from chat before Start call: Verify chat records it, Dismiss chat drops it (no Pass)."
                elseif unverified>0 then
                    cues[#cues+1]=unverified.." chat claim"..(unverified==1 and " needs" or "s need")
                        .." checking. Press Review next claim, then Verify chat or Dismiss chat. Start call waits until then."
                elseif waiting>0 then
                    cues[#cues+1]="Waiting for "..waiting.." player"..(waiting==1 and "" or "s")
                        .." to choose. Start call unlocks when everyone has answered."
                elseif #data.candidates==0 then
                    cues[#cues+1]="No choices yet. Use Manual choice or Record pass as players answer."
                else
                    cues[#cues+1]="All choices are in. "..previewText(data.preview,loot)
                end
                hint:SetText(table.concat(cues," "))
                if unverified>0 and not (chosen and chosen.unverified) and reviewButton then
                    hint:SetWidth(565); reviewButton:Show()
                end
                startButton=runAction("Start call","start")
                if chosen and chosen.unverified then
                    add("Verify chat",function()
                        local check=guard(data,true)
                        local expected=chosen.chatReport
                        local function verify()
                            check()
                            Check(ledger.chatClaims:Pending()[chosen.account]==expected,
                                "Chat claim changed; select it again")
                        end
                        verify()
                        dismissedNotice=nil
                        openForm("claim",{chosen.character,chosen.mode},verify,{
                            title="Verify reported "..(chosen.mode=="greed" and "Greed" or "Need").." from "..chosen.character,
                            note="Chat only reports a choice. Check main spec and duplicate tier "
                                .."yourself; Record verified claim still applies every rule.",
                            apply="Record verified claim"
                        })
                    end)
                    add("Dismiss chat",function()
                        guard(data,true)()
                        ledger.chatClaims:Dismiss(chosen.account,chosen.chatReport)
                        dismissedNotice="Dismissed "..chosen.character.."'s chat report; no Pass recorded."
                        self:Refresh()
                    end)
                    formAction("Manual choice","claim",{chosen.character})
                    formAction("Record pass","pass",{chosen.character})
                else
                    formAction("Manual choice","claim"); formAction("Record pass","pass")
                    sharing(true)
                end
            elseif loot.stage=="rolling" then
                local missing={}
                for _,row in ipairs(data.candidates) do
                    if row.called and row.roll==nil then missing[#missing+1]=row.character end
                end
                local cue
                if chosen and chosen.called then
                    cue=chosen.roll==nil and "Press Enter score and type "..chosen.character.."'s /roll from chat."
                        or chosen.character.."'s score is entered."
                elseif #missing>0 then
                    cue="Click a called player to enter their /roll."
                end
                hint:SetText((cue and cue.." " or "")
                    ..(#missing==0 and "All called scores are entered."
                        or "Missing scores: "..table.concat(missing,", ",1,math.min(#missing,4))
                            ..(#missing>4 and " and "..(#missing-4).." more." or "."))
                    .." Only called players roll. Close call unlocks when the time is up.")
                closeButton=runAction("Close call","close")
                if chosen and chosen.called then
                    local suggestion=rollCapture and rollCapture:For(loot,chosen.character)
                    scoreButton=formAction("Enter score","roll",suggestion
                        and {chosen.character,suggestion.value}
                        or {chosen.character})
                end
                formAction("Record pass","pass",chosen and {chosen.character})
                sharing(false)
            elseif loot.stage=="ready" then
                hint:SetText(loot.auction and loot.auction.price
                    and ("Winner pays "..loot.auction.price.." DKP"
                        ..(loot.auction.group=="all" and " with both specs pooled." or " for a "
                            ..(loot.auction.group=="ms" and "main" or "off").."-spec bid.")
                        .." Trade the item in game, then press Review & confirm award.")
                    or "Winner chosen. Trade the item in game, then press Review & confirm award.")
                add("Review & confirm award",function()
                    local check=guard(data,true); check(); showAwardReview(data)
                end)
                if chosen and chosen.roll then formAction("Correct score","rollrepair",{chosen.character}) end
                formAction("Record pass","pass",chosen and {chosen.character})
                sharing(false)
            elseif loot.stage=="disenchant" then
                hint:SetText(addon.Policy.Active(ledger.state)
                    and "Give it to the guild bank and record what it gets for it. Never force an item on a player."
                    or "Hand it to the guild enchanter, then confirm it here.")
                if addon.Policy.Active(ledger.state) then formAction("Guild bank / proceeds","bank")
                else formAction("Disenchant","disenchant") end
                sharing(false)
            end
        end
        -- A duplicate or mistaken copy can be voided with the same rights as recording drops (overview role and
        -- recording on), so it stays offered when the Loot Master actions are read-only. Two clicks: arm, then confirm.
        local voidID=not data.isActive and selected and selected.status=="Unassigned" and s.drops[selection]
            and not (s.loot and s.loot.drop==selection) and not pending and not intake.reason(false) and selection or nil
        if intake.voidArm~=voidID then intake.voidArm=nil end
        if voidID then
            local slot=1
            for i,b in ipairs(buttons) do if b.callback then slot=i+1 end end
            if intake.voidArm then
                hint:SetText("Void this copy? Only for a duplicate or mistaken observation; it stays listed as Voided.")
            end
            action(slot,intake.voidArm and "Confirm void" or "Void copy",function()
                if intake.voidArm~=voidID then intake.voidArm=voidID; self:Refresh(); return end
                intake.voidArm=nil
                local why=intake.reason(false); Check(not why,why)
                Check(selection==voidID,"Selection changed; pick the copy again")
                Check(ledger.state.drops[voidID] and not ledger.state.drops[voidID].void,"Copy no longer available")
                ledger:Execute("dropvoid",{id=voidID,reason="Leader/LM marked duplicate or mistaken observation in Raid night"})
                self:Refresh()
            end)
        end
        revision=#ledger.database.events
        self:UpdateTimer()
    end
    function self:UpdateTimer()
        local data=self.data
        if not data or not data.isActive then timer:SetText(historyLine or ""); return end
        local loot=data.loot
        local now
        local text=loot.council and (addon.Rulesets.TracksDKP(ledger.state) and "Officer council | Officers set the cost | " or "Loot Council | DKP: Not used | ")
            or loot.auction and (addon.Rulesets.Label(ledger.state).." | Minimum "..loot.auction.minimum.." DKP | Pays "
                ..addon.Auction.PRICE_NAMES[loot.auction.rule].." | ")
            or "Need "..loot.need.." DKP, Greed "..loot.greed.." DKP | "..(loot.major and "Major upgrade | " or "")
        if loot.stage=="rolling" or loot.stage=="bidding" then
            local clockOK
            clockOK,now=pcall(addon.Client.Clock)
            if not clockOK then
                clockUnavailable=true
                timer:SetText("Server time unavailable")
                for _,b in ipairs(buttons) do b:SetEnabled(false) end
                for _,b in ipairs(sharingButtons) do b:SetEnabled(false) end
                hint:SetText("The server time can't be read, so the buttons are off. You can still look at this item.")
                return
            end
            if clockUnavailable then
                clockUnavailable=nil
                self:Refresh()
                return
            end
            local seconds=math.max(0,loot.deadline-now)
            if loot.stage=="bidding" then
                text=text.."Bidding: "..seconds.."s"..(seconds==0 and " - time is up, press Record bids" or "")
            else
                text=text..(loot.tie and "Tie roll" or loot.secondCall and "Second roll call" or "Roll call")..": "..seconds.."s"
                    ..(seconds==0 and " - press Close call" or "")
            end
        else text=text..(STAGES[loot.stage] or loot.stage) end
        timer:SetText(text)
        local writable,why=pcall(function() authorize(true) end)
        if not writable then
            for _,b in ipairs(buttons) do b:SetEnabled(false) end
            for _,b in ipairs(sharingButtons) do b:SetEnabled(false) end
            hint:SetText("Read-only: "..tostring(why))
            return
        end
        if loot.stage=="bidding" then
            local open=now<loot.deadline
            if recordBidsButton then recordBidsButton:SetEnabled(not open) end
            if loot.auction.profile=="pwb" then
                for _,b in ipairs(buttons) do if b.bidEdit then b:SetEnabled(open) end end
            end
            if not open then
                local count=ledger.auctionBids and ledger.auctionBids:Count() or 0
                hint:SetText("Time is up; new whispers and popup bids are no longer taken. "
                    ..(count==0 and "No bids. " or count..(count==1 and " bid. " or " bids. "))
                    ..(loot.auction.profile=="pwb"
                        and "Bids are locked. Press Record bids for independent officer review."
                        or "Add any late bid you accept, then press Record bids."))
            end
        elseif loot.stage=="rolling" then
            local open=now<loot.deadline
            if scoreButton then scoreButton:SetEnabled(open) end
            if closeButton then closeButton:SetEnabled(not open) end
            if not open then
                local missing=0
                for _,row in ipairs(data.candidates) do
                    if row.called and row.roll==nil then missing=missing+1 end
                end
                hint:SetText("Time is up; scores can't be entered now. "
                    ..(missing>0 and missing.." called player"..(missing==1 and " has" or "s have").." no score. "
                        or "All called scores are entered. ")
                    .."Press Close call; missing rolls follow the rules.")
            end
        elseif loot.stage=="collect" then
            if startButton then
                startButton:SetEnabled(waitingFor(loot)==0 and (not ledger.chatClaims or ledger.chatClaims:Count()==0))
            end
        end
    end
    function self:Show()
        authorize()
        if not panel then
            panel=CreateFrame("Frame","CappedDKPDistribution",UIParent,"BackdropTemplate"); panel:Hide()
            panel:SetSize(1140,760); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:SetFrameStrata("DIALOG"); panel:EnableMouse(true); panel:SetMovable(true)
            panel:RegisterForDrag("LeftButton"); panel:SetScript("OnDragStart",panel.StartMoving)
            panel:SetScript("OnDragStop",panel.StopMovingOrSizing); panel:SetScript("OnHide",hideTooltip)
            addon.Preferences.Attach(panel,"distribution",1140,760,report)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.MajorWindow(panel)
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPDistribution" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            titleText=label(panel,20,-22,900,"Raid night",addon.Font("NormalLarge")); titleText:SetWordWrap(false)
            local function button(title,x,y,width,callback)
                local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate"); b:SetSize(width,26)
                b:SetPoint("TOPLEFT",x,y); b:SetText(title); b:SetScript("OnClick",function() safe(callback) end)
                return b
            end
            local function step(delta)
                local list=orderedRuns()
                for i,entry in ipairs(list) do
                    if entry.id==currentRun then
                        local target=list[i+delta]
                        Check(target,delta<0 and "This is the oldest run" or "This is the newest run")
                        currentRun=target.id; selection=nil; selectedAccount=nil; dismissedNotice=nil
                        self:Refresh(); return
                    end
                end
            end
            -- A rarely changed chat setting, so it sits with the chat status line instead of the title row.
            rollToggle=button("Roll hints: OFF",930,-77,165,function()
                Check(rollCapture,"Roll suggestions unavailable; manual entry remains available")
                local enabled=not rollCapture:IsEnabled()
                if rollCapture:SetEnabled(enabled) then self:Refresh() end
                syncRollToggle()
            end)
            rollToggle:SetHeight(20)
            button("Menu",930,-16,110,function() Check(hooks.menu,"Menu unavailable"); hooks.menu() end)
            olderButton=button("< Older run",20,-50,100,function() step(-1) end)
            newerButton=button("Newer run >",123,-50,100,function() step(1) end)
            activeButton=button("Active item",226,-50,104,function()
                currentRun=ledger.state.loot and ledger.state.loot.run or nil
                selection=nil; selectedAccount=nil; dismissedNotice=nil; self:Refresh()
            end)
            nowText=label(panel,360,-48,735,"",addon.Font("Normal")); nowText:SetWordWrap(true)
            nowButton=button("",930,-50,165,function()
                local action=nowButton.action
                Check(action,"Nothing to do right now")
                action(); self:Refresh()
            end)
            nowButton:Hide()
            queue=tableView(20,-125,310,505,{{title="Observed item",width=167},{title="Result",width=123}},48)
            -- Loot intake sits under the list it fills: capture or add, then the rarer auto/discard controls.
            intake.text=label(panel,20,-640,310,"",addon.Font("Highlight")); intake.text:SetHeight(30); intake.text:SetMaxLines(2)
            intake.captureButton=button("Capture loot",20,-674,150,intake.captureOrReview)
            intake.addButton=button("Add drop",174,-674,156,intake.addDrop)
            intake.autoButton=button("Auto capture: OFF",20,-706,150,function()
                Check(intake.capture,"Loot capture unavailable; use Add drop")
                intake.capture:Toggle(); self:Refresh()
            end)
            intake.autoButton:SetHeight(22)
            intake.discardButton=button("Discard capture",174,-706,156,function()
                Check(intake.capture,"Loot capture unavailable")
                intake.capture:Discard(); self:Refresh()
            end)
            intake.discardButton:SetHeight(22); intake.discardButton:Hide()
            icon=panel:CreateTexture(nil,"ARTWORK"); icon:SetSize(42,42); icon:SetPoint("TOPLEFT",360,-109)
            local hover=CreateFrame("Button",nil,panel); hover:SetSize(735,48); hover:SetPoint("TOPLEFT",360,-109)
            hover:SetScript("OnEnter",function()
                if self.data and self.data.selected then showTooltip(hover,self.data.selected.item) end
            end); hover:SetScript("OnLeave",hideTooltip)
            header=label(panel,415,-109,680,nil,addon.Font("NormalLarge")); header:SetMaxLines(2)
            outcome=label(panel,360,-155,735,nil,addon.Font("Normal")); outcome:SetHeight(40); outcome:SetMaxLines(2)
            timer=label(panel,360,-202,735,nil,addon.Font("NormalLarge"))
            groups=label(panel,360,-226,735); groups:SetHeight(50); groups:SetJustifyV("TOP")
            chatStatus=label(panel,360,-87,560); chatStatus:SetMaxLines(1)
            candidates=tableView(360,-300,735,205,{
                {title="Character",width=210},{title="Group",width=52},{title="Choice",width=100},
                {title="Called",width=78},{title="Roll",width=62},{title="First roll",width=78},
                {title="DKP",width=55},{title="Items won",width=80}
            })
            local scroll=addon.ScrollArea(panel)
            -- 80px is a whole number of lines at both 16px and 20px line heights, so no line shows half cut.
            scroll:SetPoint("TOPLEFT",360,-525); scroll:SetSize(735,80)
            detail=CreateFrame("EditBox",nil,scroll); detail:SetMultiLine(true); detail:SetAutoFocus(false)
            detail:SetMaxLetters(0); detail:SetFontObject(addon.FontObject("Highlight")); detail:SetWidth(710); detail:SetHeight(20)
            detail:SetJustifyV("TOP")
            detail:SetScript("OnEscapePressed",function() detail:ClearFocus() end)
            detail:SetScript("OnTextChanged",function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(),80,24,20))
            end)
            scroll:SetScrollChild(detail)
            hint=label(panel,360,-625,735); hint:SetHeight(44); hint:SetMaxLines(3)
            reviewButton=button("Review next claim",935,-628,160,function()
                for _,row in ipairs(self.data and self.data.candidates or {}) do
                    if row.unverified then selectedAccount=row.account; break end
                end
                dismissedNotice=nil
                self:Refresh()
            end)
            reviewButton:Hide()
            for i=1,6 do
                local b
                if i==1 then
                    b=button("",360,-683,190,function() if b.callback then b.callback() end end)
                    b:SetSize(190,32)
                else
                    b=button("",560+(i-2)*108,-687,104,function() if b.callback then b.callback() end end)
                end
                buttons[i]=b
            end
            sharingLabel=label(panel,360,-730,735)
            for i,entry in ipairs({{"Host popups","host"},{"Invite","invite"},{"Publish","publish"}}) do
                local name=entry[2]
                local b=button(entry[1],490+(i-1)*120,-724,110,function()
                    Check(not ledger.practice,"Popup sharing is unavailable in TEST MODE")
                    local check=guard(self.data,true); check()
                    if name=="invite" then openForm(name,nil,check)
                    else command(name); self:Refresh() end
                end)
                b:SetSize(110,22)
                sharingButtons[i]=b
            end
            elapsed=0
            panel:SetScript("OnUpdate",function(_,delta)
                if not panel:IsShown() then return end
                elapsed=elapsed+delta; if elapsed<0.2 then return end; elapsed=0
                if not safe(function()
                    authorize()
                    if revision~=#ledger.database.events then self:Refresh() else self:UpdateTimer() end
                end) then panel:Hide() end
            end)
            self.panel,self.queue,self.candidates,self.header,self.outcome,self.timer,self.detail,self.hint=
                panel,queue,candidates,header,outcome,timer,detail,hint
        end
        syncRollToggle()
        addon.Preferences.Apply(panel,1140,760,addon.Preferences.Window("distribution"))
        self:Refresh(); addon.FocusWindow(panel)
    end
    -- Loot & attendance hands an observed copy over here, where it is opened or voided.
    function self:ShowDrop(run,id)
        currentRun,selection,selectedAccount,dismissedNotice,intake.voidArm=run,id,nil,nil,nil
        self:Show()
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        currentRun,intake.voidArm=nil,nil
        if intake.review then intake.review:Invalidate() end
        if awardReview then awardReview:Hide() end
        announcement,followedToken,historyLine=nil,nil,nil
        lastResolvedWinner=resolvedWinner()
        awardReviewContext=nil
        if rollCapture then rollCapture:Context() end
        hideTooltip()
        selection,selectedAccount,revision,self.data,dismissedNotice=nil,nil,nil,nil,nil
        for _,b in ipairs(buttons) do b.callback=nil; b.bidEdit=nil; b:Hide() end
        if reviewButton then reviewButton:Hide() end
    end
    local events=CreateFrame("Frame")
    addon.SafeRegisterEvent(events,"ITEM_DATA_LOAD_RESULT","distribution item refresh")
    events:SetScript("OnEvent",function() if panel and panel:IsShown() then safe(function() self:Refresh() end) end end)
    return self
end

addon.DistributionUI=UI
