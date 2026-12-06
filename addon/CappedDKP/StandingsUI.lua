-- SPDX-License-Identifier: Apache-2.0
-- People: read-only local standings plus the role-aware doors to people administration.
-- Shared-account balances must never be summed across alts.
local _,addon=...
local UI={}
local PAGE_SIZE=15

function UI.New(ledger,report,openHistory,status,openForm,run)
    local self={}
    local panel,search,summary,detail,detailScroll,pageLabel,previous,nextPage,groupButton,actionsButton
    local rows,headers={},{}
    local page,revision,selected,privileged,groupOnly=1,nil,nil,nil,false
    local prefs=addon.Preferences.Window("standings")
    -- Older saved layouts kept the name sort; DKP order is the default until a header is clicked.
    if not prefs.sortChosen and prefs.sort=="character" and not prefs.descending then
        prefs.sort,prefs.descending="balance",true
    end
    local memberMenu
    local columns={
        {"character","Player",290},{"balance","DKP",150},{"weeklyNeed","Need this week",165},
        {"membershipStatus","Status",255},{"alts","Characters",120}
    }
    local function statusText(record)
        if record.departed then return "Departed" end
        local value=record.membershipStatus
        if value=="full" then return "Full member" end
        if value=="trial" then
            if not addon.Rulesets.TracksDKP(ledger.state) then return "Trial" end
            if addon.Rulesets.CapForStatus(ledger.state,"trial")==math.huge then
                return "Trial (no cap, floor "..tostring(record.normalFloor)..")"
            end
            return "Trial (cap "..tostring(record.activeCap)..", floor "..tostring(record.normalFloor)..")"
        end
        if value=="unverified" then return "Rank not verified" end
        return value~="" and tostring(value) or "Unknown"
    end
    local function cellText(record,key)
        if key=="balance" then return addon.Rulesets.TracksDKP(ledger.state) and (record.balance..(record.atCap and "  at cap" or "")) or "Not used" end
        if key=="weeklyNeed" then return record.weeklyNeed and "Used" or "-" end
        if key=="membershipStatus" then return statusText(record) end
        if key=="alts" then
            return #record.characters..(record.alts>0
                and (" ("..record.alts.." alt"..(record.alts==1 and ")" or "s)")) or "")
        end
        return record[key]
    end
    local function clean(value)
        return tostring(value):gsub("|","||"):gsub("[%c]"," ")
    end
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then
            report("Standings ERROR: "..tostring(reason))
            if summary then summary:SetText("ERROR: "..tostring(reason)) end
        end
        return ok
    end
    local function text(parent,x,y,width,value)
        local label=parent:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
        label:SetPoint("TOPLEFT",x,y); label:SetWidth(width); label:SetJustifyH("LEFT")
        if value then label:SetText(value) end
        return label
    end
    local function button(title,x,y,width,callback)
        local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
        b:SetSize(width,25); b:SetPoint("TOPLEFT",x,y); b:SetText(title)
        b:SetScript("OnClick",function() safe(callback) end)
        return b
    end
    local function details(row)
        local alts={}
        for character,id in pairs(ledger.state.characters) do
            if id==row.account then alts[#alts+1]=clean(character) end
        end
        table.sort(alts)
        local content="Player: "..clean(row.character).." | Shared account: "..clean(row.account)
            .."\nRegistered characters: "..table.concat(alts,", ")
            .."\nRecorded spec: "..clean(row.spec or "Not recorded")
            .." | Membership: "..clean(row.membershipStatus)
            ..(row.departed and " | Departed" or "")
            .."\n"..clean(row.membershipWarning)
        if pcall(addon.Rules.RequireOverview,ledger.state,ledger.actor) then
            content=addon.Overview.PlayerDetails(ledger,nil,row.character,function(id)
                return addon.Client.ItemName(id,ledger.practice) or "Item #"..id
            end)
            content=content:gsub("|","||")
        end
        detail:SetText(content); detail:SetCursorPosition(0)
    end
    function self:Refresh()
        addon.Check(ledger,"Local ledger unavailable")
        if memberMenu then memberMenu:Hide() end
        addon.LearnClasses(ledger)
        local pwb=addon.Rulesets.PWB(ledger.state)
        if pwb and prefs.sort=="weeklyNeed" then prefs.sort,prefs.descending="balance",true end
        local x=25
        for cell,col in ipairs(columns) do
            local shown=not (pwb and col[1]=="weeklyNeed")
            local width=col[3]+(pwb and col[1]=="balance" and 165 or 0)
            local header=headers[col[1]]
            header:ClearAllPoints(); header:SetPoint("TOPLEFT",x,-140); header:SetWidth(width-4)
            if shown then header:Show() else header:Hide() end
            for _,row in ipairs(rows) do
                local text=row.cells[cell]
                local inset=cell==1 and addon.TICK_INSET or 0
                text:ClearAllPoints(); text:SetPoint("TOPLEFT",x-25+inset,-5); text:SetWidth(width-8-inset)
                if shown then text:Show() else text:Hide() end
            end
            if shown then x=x+width end
        end
        privileged=pcall(addon.Rules.RequireOverview,ledger.state,ledger.actor)
        local manage=status and status.canWrite and pcall(addon.Rules.RequireRole,ledger.state,ledger.actor,"lootmasters")
        if self.addPeople then
            if manage and ledger.state.config then self.addPeople:Show() else self.addPeople:Hide() end
        end
        if self.rolesButton then
            if addon.MemberMenu.HasAdmin(ledger,status or {canWrite=false}) then self.rolesButton:Show()
            else self.rolesButton:Hide() end
        end
        if self.historyButton then
            if privileged then self.historyButton:Show() else self.historyButton:Hide() end
        end
        local only
        if groupOnly then
            local ok,names=pcall(addon.Client.GroupCharacters)
            local present={}
            for _,name in ipairs(ok and type(names)=="table" and names or {}) do present[name]=true end
            only=function(row)
                for _,character in ipairs(row.characters) do if present[character] then return true end end
                return false
            end
        end
        if groupButton then groupButton:SetText(groupOnly and "In my group" or "Everyone") end
        local ordered=addon.Overview.Standings(ledger,search:GetText(),prefs.sort,prefs.descending,only)
        local pages=math.max(1,math.ceil(#ordered/PAGE_SIZE))
        page=math.min(page,pages)
        local first=(page-1)*PAGE_SIZE+1
        local selectedRow
        for index,row in ipairs(rows) do
            local record=ordered[first+index-1]
            row.record=record
            addon.SelectRow(row,record~=nil and selected==record.character)
            if record then
                for cell,col in ipairs(columns) do
                    row.cells[cell]:SetText(clean(cellText(record,col[1])))
                end
                addon.PaintName(row.cells[1],record.character)
                if selected==record.character then selectedRow=record end
                row:Show()
            else row:Hide() end
        end
        for _,col in ipairs(columns) do
            headers[col[1]]:SetText(col[2]..(prefs.sort==col[1] and (prefs.descending and " v" or " ^") or ""))
        end
        summary:SetText((ledger.practice and "TEST MODE | " or "")..(#ordered==0
            and (next(ledger.state.characters)==nil
                and (ledger.state.config and (manage and "No players yet. Add them with Add people."
                    or "No players in this copy; ask a Loot Master to register them.")
                    or addon.Client.IsGuildMaster()==true and "No players yet. Set up the guild, then add people."
                    or "No guild records on this PC. Join the read-only member view or check the published guild page.")
                or groupOnly and "Nobody in your group matches. Choose Everyone to show all players."
                or "No players match. Clear search to show all players.")
            or #ordered.." players"..(groupOnly and " in your group" or "")
                ..(addon.Rulesets.TracksDKP(ledger.state) and ". One row per player; alts share the main's DKP."
                    or ". One row per player; DKP: Not used.")))
        if selectedRow then details(selectedRow)
        else selected=nil; detail:SetText("Select a player for details. Actions (or right-click) lists what you can do.") end
        if actionsButton then addon.Gate(actionsButton,selectedRow==nil and "Select a player first" or nil) end
        pageLabel:SetText(("Showing %d-%d of %d | Page %d/%d"):format(
            #ordered==0 and 0 or first,math.min(#ordered,first+PAGE_SIZE-1),#ordered,page,pages))
        previous:SetEnabled(page>1); nextPage:SetEnabled(page<pages)
        revision=#ledger.database.events
    end
    function self:Show()
        addon.Check(ledger,"Local ledger unavailable")
        if not panel then
            panel=CreateFrame("Frame","CappedDKPStandings",UIParent,"BackdropTemplate"); panel:Hide()
            panel:SetSize(1040,730); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
            panel:SetScript("OnDragStart",panel.StartMoving)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.MajorWindow(panel)
            addon.Preferences.Attach(panel,"standings",1040,730,report,function() self:Refresh() end)
            memberMenu=addon.MemberMenu.New(panel,ledger,status or {canWrite=false},report,openForm,openHistory,
                function(character) selected=character; self:Refresh(); detailScroll:SetVerticalScroll(0) end,run)
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPStandings" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            text(panel,25,-24,480,"People")
            -- Two doors only: register people in the guild roster, and guild-wide roles and teams.
            -- Everything about one person sits in that person's Actions menu.
            if run then
                self.addPeople=button("Add people",695,-20,145,function()
                    addon.Check(status and status.canWrite,"Recording is disabled")
                    addon.Rules.RequireRole(ledger.state,ledger.actor,"lootmasters")
                    run("roster|members")
                end)
                self.rolesButton=button("Roles & teams",850,-20,145,function()
                    memberMenu:ShowAdmin(self.rolesButton)
                end)
            end
            text(panel,25,-65,65,"Search")
            search=CreateFrame("EditBox",nil,panel,"InputBoxTemplate")
            search:SetSize(390,25); search:SetPoint("TOPLEFT",90,-60)
            search:SetAutoFocus(false); search:SetMaxLetters(120)
            local function applySearch() page=1; self:Refresh(); search:ClearFocus() end
            search:SetScript("OnEnterPressed",function() safe(applySearch) end)
            search:SetScript("OnEscapePressed",function() search:ClearFocus() end)
            -- Results follow the typing; Enter only leaves the box.
            search:SetScript("OnTextChanged",function() page=1; safe(function() self:Refresh() end) end)
            groupButton=button("Everyone",500,-60,150,function() groupOnly=not groupOnly; page=1; self:Refresh() end)
            button("Clear search",660,-60,115,function() search:SetText(""); applySearch() end)
            if openHistory then
                local history=button("History",895,-60,120,function()
                    openHistory(selected and ledger.state.characters[selected] or nil)
                end)
                self.historyButton=history
            end
            summary=text(panel,25,-100,980)
            summary:SetHeight(35)
            local x=25
            for _,col in ipairs(columns) do
                local key=col[1]
                headers[key]=button(col[2],x,-140,col[3]-4,function()
                    if prefs.sort==key then prefs.descending=not prefs.descending
                    else prefs.sort=key; prefs.descending=key=="balance" end
                    prefs.sortChosen=true
                    page=1; self:Refresh()
                end)
                x=x+col[3]
            end
            for index=1,PAGE_SIZE do
                local row=CreateFrame("Button",nil,panel); row:SetSize(990,26)
                row:SetPoint("TOPLEFT",25,-170-(index-1)*26); row.cells={}
                addon.StyleRow(row,index)
                local x=0
                for cell,col in ipairs(columns) do
                    local inset=cell==1 and addon.TICK_INSET or 0
                    row.cells[cell]=text(row,x+inset,-5,col[3]-8-inset,"")
                    row.cells[cell]:SetMaxLines(1); row.cells[cell]:SetWordWrap(false); x=x+col[3]
                end
                row:RegisterForClicks("LeftButtonUp","RightButtonUp")
                row:SetScript("OnClick",function(_,mouseButton) safe(function()
                    if row.record then
                        selected=row.record.character; self:Refresh(); detailScroll:SetVerticalScroll(0)
                        if mouseButton=="RightButton" then memberMenu:Show(row,selected) end
                    end
                end) end)
                rows[index]=row
            end
            pageLabel=text(panel,25,-575,690)
            previous=button("Previous",775,-570,115,function() page=math.max(1,page-1); self:Refresh() end)
            nextPage=button("Next",900,-570,115,function() page=page+1; self:Refresh() end)
            local scroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            detailScroll=scroll
            scroll:SetPoint("TOPLEFT",25,-610); scroll:SetSize(800,95)
            detail=CreateFrame("EditBox",nil,scroll); detail:SetWidth(775); detail:SetHeight(95)
            detail:SetMultiLine(true); detail:SetAutoFocus(false); detail:SetMaxLetters(0)
            detail:SetFontObject(addon.FontObject("Highlight")); detail:SetScript("OnEscapePressed",function() detail:ClearFocus() end)
            detail:SetScript("OnTextChanged",function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(),95,22,95))
            end)
            scroll:SetScrollChild(detail)
            actionsButton=button("Actions",870,-612,145,function()
                addon.Check(selected,"Select a player first")
                memberMenu:Show(actionsButton,selected)
            end)
            self.actionsButton=actionsButton
            local elapsed=0
            panel:SetScript("OnUpdate",function(_,delta)
                if not panel:IsShown() then return end
                elapsed=elapsed+delta; if elapsed<0.5 then return end; elapsed=0
                if revision~=#ledger.database.events
                    or privileged~=pcall(addon.Rules.RequireOverview,ledger.state,ledger.actor) then
                    safe(function() self:Refresh() end)
                end
            end)
            -- Classes often arrive with the guild roster after login; recolour names without a full refresh.
            addon.Client.OnRosterUpdate(function()
                if not panel:IsShown() then return end
                for _,row in ipairs(rows) do
                    if row.record then addon.PaintName(row.cells[1],row.record.character) end
                end
            end)
            self.panel,self.search,self.summary,self.rows,self.detail,self.headers=panel,search,summary,rows,detail,headers
        end
        addon.Preferences.Apply(panel,1040,730,prefs)
        self:Refresh(); addon.FocusWindow(panel)
    end
    function self:ResetContext()
        if panel then panel:Hide(); search:SetText(""); detail:SetText("") end
        for _,row in ipairs(rows) do row.record=nil; row:Hide() end
        page,revision,selected=1,nil,nil
    end
    return self
end
addon.StandingsUI=UI
