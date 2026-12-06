-- SPDX-License-Identifier: Apache-2.0
-- Ephemeral editable observations. Only explicit reviewed confirmation journals drops.
-- Opened from Raid night since 0.1.51.
local _,addon=...
local UI={}
local Check=addon.Check
function UI.New(ledger,status,report,commit,itemLabel,onEnter,onLeave,discard)
    local self={}
    local panel,runInput,bossInput,details,ack,rows,child,itemScroll
    local pending,ackRevision,revision
    local function authorized()
        Check(not ledger.practice, "TEST MODE: loot capture review is off")
        addon.Rules.RequireOverview(ledger.state,ledger.actor)
        Check(status.canWrite,"Writes disabled; check diagnostics")
    end
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then
            report("Capture review ERROR: "..tostring(reason))
            if details then details:SetText("ERROR: "..tostring(reason)) end
        end
    end
    local function label(parent,x,y,width,value)
        local f=parent:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
        f:SetPoint("TOPLEFT",x,y); f:SetWidth(width); f:SetJustifyH("LEFT"); f:SetText(value)
        return f
    end
    local function edit(parent,x,y,width)
        local e=CreateFrame("EditBox",nil,parent,"InputBoxTemplate"); e:SetSize(width,25)
        e:SetPoint("TOPLEFT",x,y); e:SetAutoFocus(false); e:SetMaxLetters(200)
        e:SetScript("OnEscapePressed",function() e:ClearFocus() end)
        return e
    end
    local function button(parent,title,x,y,width,callback)
        local b=CreateFrame("Button",nil,parent,"UIPanelButtonTemplate"); b:SetSize(width,25)
        b:SetPoint("TOPLEFT",x,y); b:SetText(title); b:SetScript("OnClick",function() safe(callback) end)
        return b
    end
    local function invalidateAck()
        ackRevision=nil
        if ack then ack:SetText("Duplicate check: NO") end
    end
    local function values()
        Check(pending,"No captured items to review")
        local items={}
        for _,row in ipairs(rows) do
            if row.item and not row.removed then
                items[#items+1]={item=row.item,quantity=tonumber(row.quantity:GetText())}
            end
        end
        local run,boss=runInput:GetText(),tonumber(bossInput:GetText())
        addon.Text(run,"Reviewed run ID"); addon.Integer(boss,"Reviewed boss number",1)
        local warnings,copies=addon.Overview.ReviewCapture(ledger,run,boss,items)
        return items,run,boss,warnings,copies
    end
    local function refreshWarnings()
        if not pending then return end
        local ok,items,run,boss,warnings,copies=pcall(values)
        if not ok then details:SetText("Review incomplete: "..tostring(items)); return end
        details:SetText("Run: "..run.." | Credited boss: "..boss.." | "..#items.." retained rows / "..copies.." copies\n"
            .."Possible duplicates are warnings, not proof. Reopened corpses cannot be identified automatically.\n"
            ..(#warnings>0 and table.concat(warnings,"\n") or "No matching recorded copies; still verify the actual corpse and quantities.")
            .."\nCheck every retained row, source and duplicates before acknowledging. Nothing has been saved.")
    end
    function self:Invalidate()
        pending=nil; invalidateAck()
        if panel then panel:Hide() end
    end
    function self:Show(source,run,boss)
        authorized()
        Check(source and #source>0,"No captured items to review")
        if not panel then
            panel=CreateFrame("Frame","CappedDKPCaptureReview",UIParent,"BackdropTemplate"); panel:Hide()
            panel:SetSize(900,690); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:SetFrameStrata("FULLSCREEN_DIALOG"); panel:EnableMouse(true)
            panel:SetScript("OnHide",onLeave)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.SolidWindow(panel,"FULLSCREEN_DIALOG")
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPCaptureReview" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            label(panel,25,-25,830,"Review captured loot - you can edit these; they aren't awards")
            label(panel,25,-65,60,"Run ID"); runInput=edit(panel,85,-60,270)
            label(panel,380,-65,60,"Boss #"); bossInput=edit(panel,440,-60,70)
            label(panel,25,-105,830,"Item (hover for base tooltip)                 Actual quantity                    Retain / exclude row")
            local scroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            itemScroll=scroll
            scroll:SetPoint("TOPLEFT",25,-130); scroll:SetSize(830,280)
            child=CreateFrame("Frame",nil,scroll); child:SetSize(810,280); scroll:SetScrollChild(child)
            local output=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            output:SetPoint("TOPLEFT",25,-435); output:SetSize(830,150)
            details=CreateFrame("EditBox",nil,output); details:SetMultiLine(true); details:SetAutoFocus(false)
            details:SetMaxLetters(0); details:SetFontObject(addon.FontObject("Highlight")); details:SetWidth(800); details:SetHeight(180)
            details:SetScript("OnTextChanged",function()
                details:SetHeight(addon.Overview.TextHeight(details:GetText(),90,24,180))
            end)
            output:SetScrollChild(details)
            ack=button(panel,"Duplicate check: NO",25,-620,200,function()
                authorized(); values()
                if ackRevision then ackRevision=nil else ackRevision=#ledger.database.events end
                ack:SetText(ackRevision and "Duplicate check: YES" or "Duplicate check: NO")
            end)
            button(panel,"Record reviewed",245,-620,160,function()
                authorized()
                local items,reviewRun,reviewBoss=values()
                Check(ackRevision==#ledger.database.events,"Review changed or duplicate check not acknowledged; inspect warnings and acknowledge")
                commit(pending,items,reviewRun,reviewBoss)
                self:Invalidate()
            end)
            button(panel,"Back to Raid night",425,-620,170,function() panel:Hide() end)
            if discard then
                button(panel,"Discard capture",615,-620,160,function() discard(); self:Invalidate() end)
            end
            rows={}
            local function changed() invalidateAck(); refreshWarnings() end
            runInput:SetScript("OnTextChanged",changed); bossInput:SetScript("OnTextChanged",changed)
            local elapsed=0
            panel:SetScript("OnUpdate",function(_,delta)
                if not panel:IsShown() then return end
                elapsed=elapsed+delta; if elapsed<0.5 then return end; elapsed=0
                local ok,reason=pcall(function()
                    authorized()
                    if revision~=#ledger.database.events then
                        revision=#ledger.database.events; invalidateAck(); refreshWarnings()
                    end
                end)
                if not ok then
                    report("Capture review closed: "..tostring(reason))
                    self:Invalidate()
                end
            end)
            self.panel,self.runInput,self.bossInput,self.rows,self.details=panel,runInput,bossInput,rows,details
        end
        if source~=pending then
            pending=nil
            invalidateAck()
            runInput:SetText(run or ""); bossInput:SetText(boss or "")
            for i,item in ipairs(source) do
                local row=rows[i]
                if not row then
                    row=CreateFrame("Frame",nil,child); row:SetSize(810,36); row:SetPoint("TOPLEFT",0,-(i-1)*36)
                    row:EnableMouse(true)
                    row:SetScript("OnEnter",function() if row.item then onEnter(row) end end)
                    row:SetScript("OnLeave",onLeave)
                    row.name=label(row,0,-6,230,"")
                    row.name:SetMaxLines(2)
                    row.quantity=edit(row,250,-2,110)
                    row.remove=button(row,"Exclude",400,-2,130,function()
                        row.removed=not row.removed
                        row.remove:SetText(row.removed and "Restore row" or "Exclude")
                        if row.removed then row.quantity:Disable() else row.quantity:Enable() end
                        invalidateAck(); refreshWarnings()
                    end)
                    row.quantity:SetScript("OnTextChanged",function() invalidateAck(); refreshWarnings() end)
                    rows[i]=row
                end
                row.item,row.removed=item.item,false
                row.data={item=item.item}
                row.name:SetText(itemLabel(item.item)); row.quantity:SetText(tostring(item.quantity))
                row.quantity:Enable(); row.remove:SetText("Exclude"); row:Show()
            end
            for i=#source+1,#rows do rows[i].item=nil; rows[i].data=nil; rows[i]:Hide() end
            child:SetHeight(math.max(280,#source*36))
            itemScroll:SetVerticalScroll(0)
            pending=source
        end
        if revision~=#ledger.database.events then invalidateAck() end
        revision=#ledger.database.events
        refreshWarnings()
        addon.Preferences.Apply(panel,900,690,{size=1,x=0,y=0})
        panel:Show()
    end
    local events=CreateFrame("Frame")
    addon.SafeRegisterEvent(events,"ITEM_DATA_LOAD_RESULT","capture-review item refresh")
    events:SetScript("OnEvent",function()
        if panel and panel:IsShown() then safe(function()
            authorized()
            for _,row in ipairs(rows) do if row.item then row.name:SetText(itemLabel(row.item)) end end
        end) end
    end)
    return self
end
addon.CaptureReviewUI=UI
