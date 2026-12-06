-- SPDX-License-Identifier: Apache-2.0
-- Original local-only raid dashboard. Since 0.1.51 loot capture, manual drops and voids are handled in Raid night;
-- staged capture rows are still listed here as UNCONFIRMED.
local _, addon = ...
local UI = {}
local Check, Read=addon.Check,addon.Client.Read

function UI.New(ledger,status,report,openIdentityForm,openHistory,openInRaidNight,capture)
    local self={}
    local panel,runInput,search,summary,detail,title
    local playerTable,dropTable
    local selectedPlayer,selectedDrop,revision
    local prefs=addon.Preferences.Window("overview")
    local quickFilter="all"
    local filterButton,playerDetail,playerDetailText
    local gates={}
    local itemEvents=CreateFrame("Frame")
    local refreshing=false
    local itemWarnings,itemRequests={},{}
    local function itemWarning(id,reason)
        local key=id..":"..tostring(reason)
        if not itemWarnings[key] then itemWarnings[key]=true; report("Overview item data: "..tostring(reason)) end
    end
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then
            report("Overview ERROR: "..tostring(reason))
            if summary then summary:SetText((ledger and ledger.practice and "TEST MODE | " or "").."ERROR: "..tostring(reason)) end
        end
        return ok
    end
    local function authorized(write)
        Check(ledger,"Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state,ledger.actor)
        if write then Check(status.canWrite,"Recording is off; see Diagnostics") end
    end
    local function text(parent,font,x,y,width,value)
        local f=parent:CreateFontString(nil,"OVERLAY",font)
        f:SetPoint("TOPLEFT",x,y); f:SetWidth(width); f:SetJustifyH("LEFT")
        if value then f:SetText(value) end
        return f
    end
    local function button(parent,label,x,y,width,callback)
        local b=CreateFrame("Button",nil,parent,"UIPanelButtonTemplate")
        b:SetSize(width,25); b:SetPoint("TOPLEFT",x,y); b:SetText(label)
        b:SetScript("OnClick",function() safe(callback) end)
        return b
    end
    local function edit(parent,x,y,width)
        local e=CreateFrame("EditBox",nil,parent,"InputBoxTemplate")
        e:SetSize(width,25); e:SetPoint("TOPLEFT",x,y); e:SetAutoFocus(false)
        e:SetMaxLetters(200)
        e:SetScript("OnEscapePressed",function() e:ClearFocus() end)
        return e
    end
    local function tableView(y,height,columns,sortable)
        local scroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
        scroll:SetPoint("TOPLEFT",20,y); scroll:SetSize(1070,height)
        local child=CreateFrame("Frame",nil,scroll)
        child:SetSize(1050,height)
        scroll:SetScrollChild(child)
        local offset=0
        for _, col in ipairs(columns) do
            if sortable then
                col.header=button(panel,col.title,20+offset,y+23,col.width,function()
                    if prefs.sort==col.key then prefs.descending=not prefs.descending
                    else prefs.sort=col.key; prefs.descending=false end
                    scroll:SetVerticalScroll(0)
                    self:Refresh()
                end)
            else col.header=text(panel,addon.Font("Normal"),20+offset,y+20,col.width,col.title) end
            offset=offset+col.width
        end
        return {scroll=scroll,child=child,rows={},columns=columns,height=height,sortable=sortable,y=y}
    end
    local function itemLabel(id)
        local named,reason=addon.Client.ItemName(id,ledger and ledger.practice)
        if not named and reason then itemWarning(id,reason) end
        if not named and not itemRequests[id] then
            itemRequests[id]=true
            local api=type(C_Item)=="table" and C_Item or {}
            local loaded,loadReason=Read("RequestLoadItemDataByID",api.RequestLoadItemDataByID,id)
            if not loaded then itemWarning(id,loadReason) end
        end
        return named and named.." (#"..id..")" or "Item #"..id
    end
    local tooltipOwned=false
    local function hideTooltip()
        if not tooltipOwned then return end
        tooltipOwned=false
        safe(function()
            local values,reason=Read("GameTooltip.Hide",GameTooltip and GameTooltip.Hide,GameTooltip)
            Check(values,reason)
        end)
    end
    local function showTooltip(row)
        safe(function()
            if not row.data then return end
            Check(type(GameTooltip)=="table","Native item tooltip unavailable")
            tooltipOwned=true
            local owner,reason=Read("GameTooltip.SetOwner",GameTooltip.SetOwner,GameTooltip,row,"ANCHOR_RIGHT")
            Check(owner,reason)
            local values,linkReason=Read("GameTooltip.SetHyperlink",GameTooltip.SetHyperlink,
                GameTooltip,"item:"..row.data.item)
            if not values then hideTooltip(); error(linkReason,0) end
            if type(GameTooltip.AddLine) == "function" then
                -- A handed-out or open copy shows the price it was recorded with (a tier token is 75, not 50).
                local award=row.data.award and ledger.state.awards[row.data.award]
                local loot=ledger.state.loot
                local class=award and award.price or loot and loot.drop==row.data.id and loot.price
                    or addon.Client.ItemPriceClass(row.data.item)
                local price=addon.Rules.ItemCostLabel(ledger.state,row.data.item,class)
                local line,lineReason=Read("GameTooltip.AddLine",GameTooltip.AddLine,GameTooltip,price,1,0.82,0)
                Check(line,lineReason)
                local note,noteReason=Read("GameTooltip.AddLine",GameTooltip.AddLine,GameTooltip,
                    "Eligibility and affordability are checked separately when loot opens.",0.9,0.9,0.9)
                Check(note,noteReason)
            end
            local shown,showReason=Read("GameTooltip.Show",GameTooltip.Show,GameTooltip)
            Check(shown,showReason)
        end)
    end
    -- picked(rowData) puts the green tick on the selected row.
    local function fill(view,data,values,onClick,itemTooltips,picked)
        local offset=0
        local hiddenWidth=0
        if view.sortable then
            for _,col in ipairs(view.columns) do
                if prefs.hidden[col.key] or view.policyHidden and view.policyHidden[col.key] then
                    hiddenWidth=hiddenWidth+col.width
                end
            end
        end
        for i,col in ipairs(view.columns) do
            col.visible=not view.sortable
                or not prefs.hidden[col.key] and not (view.policyHidden and view.policyHidden[col.key])
            col.displayWidth=col.width+(view.sortable and i==1 and hiddenWidth or 0)
            col.offset=offset
            if col.visible then
                local inset=i==1 and addon.TICK_INSET or 0
                col.header:ClearAllPoints()
                col.header:SetPoint("TOPLEFT",20+offset+inset,view.y+(view.sortable and 28 or 20))
                col.header:SetWidth(col.displayWidth-inset)
                if view.sortable then col.header:SetText(col.title..(prefs.sort==col.key and (prefs.descending and " v" or " ^") or "")) end
                col.header:Show(); offset=offset+col.displayWidth
            else col.header:Hide() end
        end
        view.child:SetHeight(math.max(view.height,#data*25))
        for i,rowData in ipairs(data) do
            local row=view.rows[i]
            if not row then
                row=CreateFrame("Button",nil,view.child)
                row:SetSize(1050,25); row:SetPoint("TOPLEFT",0,-(i-1)*25)
                addon.StyleRow(row,i)
                row.cells={}
                local offset=0
                for j,col in ipairs(view.columns) do
                    local inset=(j==1 and addon.TICK_INSET or 0)+(itemTooltips and j==2 and 26 or 0)
                    local label=text(row,addon.Font("Highlight"),offset+inset,-4,col.width-8-inset)
                    label:SetMaxLines(1)
                    row.cells[j]=label
                    offset=offset+col.width
                end
                row:SetScript("OnClick",function() safe(function() onClick(row.data) end) end)
                if itemTooltips then
                    row.icon=row:CreateTexture(nil,"ARTWORK")
                    row.icon:SetSize(22,22); row.icon:SetPoint("TOPLEFT",view.columns[1].width,-1)
                    row:SetScript("OnEnter",function() showTooltip(row) end)
                    row:SetScript("OnLeave",hideTooltip)
                end
                view.rows[i]=row
            end
            row.data=rowData
            addon.SelectRow(row,picked~=nil and picked(rowData))
            local cells=values(rowData)
            for j,value in ipairs(cells) do
                local col=view.columns[j]
                local inset=(j==1 and addon.TICK_INSET or 0)+(itemTooltips and j==2 and 26 or 0)
                row.cells[j]:SetText(tostring(value))
                row.cells[j]:ClearAllPoints()
                row.cells[j]:SetPoint("TOPLEFT",col.offset+inset,-4)
                row.cells[j]:SetWidth(col.displayWidth-8-inset)
                if col.visible then row.cells[j]:Show() else row.cells[j]:Hide() end
            end
            if row.icon then
                local api=type(C_Item)=="table" and C_Item or {}
                local icon,reason=Read("GetItemIconByID",api.GetItemIconByID,rowData.item)
                if not icon then itemWarning(rowData.item,reason) end
                local value=icon and icon[1]
                local valid=type(value)=="number" and value>0 or type(value)=="string" and value~=""
                row.icon:SetTexture(valid and value or "Interface\\Icons\\INV_Misc_QuestionMark")
            end
            row:Show()
        end
        for i=#data+1,#view.rows do view.rows[i].data=nil; addon.SelectRow(view.rows[i],false); view.rows[i]:Hide() end
    end
    local function activeFilters()
        local filters={{"all","All"},{"noLoot","No loot/run"}}
        if not addon.Rulesets.PWB(ledger.state) then
            filters[#filters+1]={"needUsed","Need used/week"}
        end
        filters[#filters+1]={"unanswered","Unanswered active offer"}
        return filters
    end
    local function selectedFilterLabel()
        for _,filter in ipairs(activeFilters()) do
            if quickFilter==filter[1] then return filter[2] end
        end
        return "All"
    end
    function self:Refresh()
        authorized()
        if not panel or refreshing then return end
        refreshing=true
        local ok,reason=pcall(function()
            hideTooltip()
            local pwb=addon.Rulesets.PWB(ledger.state)
            if pwb and quickFilter=="needUsed" then quickFilter="all" end
            if pwb and prefs.sort=="need" then prefs.sort="balance"; prefs.descending=true end
            playerTable.policyHidden=pwb and {need=true} or nil
            if filterButton then filterButton:SetText("Filter: "..selectedFilterLabel()) end
            local run=runInput:GetText()
            if run=="" then
                run=addon.Overview.LatestRun(ledger.state)
                if run then runInput:SetText(run) end
            end
            local data=addon.Overview.Build(ledger,run,search:GetText(),
                {sort=prefs.sort,descending=prefs.descending,filter=quickFilter})
            for i,item in ipairs(capture and capture.pending or {}) do
                data.drops[#data.drops+1]={id="pending:"..i,item=item.item,boss="-",status="Staged x"..item.quantity,
                    recipient="-",balance="-",source="UNCONFIRMED"}
            end
            self.data=data
            summary:SetText((ledger.practice and "TEST MODE | " or "")..(data.run and "Run: "..data.run or "No recorded run")
                ..". Showing "..#data.players.." of "..data.totalCharacters.." characters ("..data.accounts.." players). Items: "
                ..#data.drops)
            local selected
            addon.LearnClasses(ledger)
            fill(playerTable,data.players,function(row)
                if row.character==selectedPlayer then selected=row end
                return {row.character,row.membershipCharacter or row.account,addon.Rulesets.TracksDKP(ledger.state) and row.balance or "Not used",row.need and "Yes" or "No",row.count,
                    row.departed and "Departed" or row.present and "Recorded" or "-"}
            end,function(row) selectedPlayer=row.character; selectedDrop=nil; self:Refresh() end,false,
                function(row) return row.character==selectedPlayer end)
            for _,row in ipairs(playerTable.rows) do
                if row.data then addon.PaintName(row.cells[1],row.data.character) end
            end
            local drop
            fill(dropTable,data.drops,function(row)
                if row.id==selectedDrop then drop=row end
                return {row.id,itemLabel(row.item),row.boss,row.status,row.recipient,addon.Rulesets.TracksDKP(ledger.state) and row.balance or "Not used",row.source}
            end,function(row) selectedDrop=row.id; selectedPlayer=nil; self:Refresh() end,true,
                function(row) return row.id==selectedDrop end)
            for _,row in ipairs(dropTable.rows) do
                if row.data then addon.PaintName(row.cells[5],row.data.recipient) end
            end
            if not selected then selectedPlayer=nil end
            if not drop then selectedDrop=nil end
            if selected then
                local full=addon.Overview.PlayerDetails(ledger,run,selected.character,itemLabel)
                detail:SetText(full)
                if playerDetailText then playerDetailText:SetText(full) end
            elseif drop then
                detail:SetText("Drop "..drop.id.." | "..itemLabel(drop.item).." | "..drop.status
                    .." | Recipient: "..drop.recipient.."\nSource: "..drop.source
                    .." | Observed drops do not prove an award. Open it in Raid night to handle it.")
            else
                detail:SetText("Click a player for full identity and loot details; click an item to select it.\n"
                    .."Balances and loot counts repeat for alts: do not sum them. Attendance means a boss credit record, not a live roster.")
            end
            if not selected and playerDetail then playerDetail:Hide() end
            local observed=drop and ledger.state.drops[drop.id]
            addon.Gate(gates.details,not selected and "Select a player in the list first" or nil)
            addon.Gate(gates.raid,not drop and "Select an observed copy in the item list first"
                or not observed and "Captured loot is reviewed in Raid night" or nil)
            revision=#ledger.database.events
        end)
        refreshing=false
        if not ok then error(reason,0) end
    end
    local columnPanel
    -- Overview subdialogs share the centre of the window; only one may be open at a time.
    local function closeSubdialogs(keep)
        local dialogs={columnPanel,playerDetail}
        for i=1,2 do
            if dialogs[i] and dialogs[i]~=keep then dialogs[i]:Hide() end
        end
    end
    local function showPlayerDetail()
        authorized()
        Check(selectedPlayer,"Select a registered character first")
        if not playerDetail then
            playerDetail=CreateFrame("Frame","CappedDKPPlayerDetails",UIParent,"BackdropTemplate"); playerDetail:Hide()
            playerDetail:SetSize(800,520); playerDetail:SetPoint("CENTER"); playerDetail:SetClampedToScreen(true)
            playerDetail:SetFrameStrata("FULLSCREEN_DIALOG"); playerDetail:EnableMouse(true)
            playerDetail:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.SolidWindow(playerDetail,"FULLSCREEN_DIALOG")
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPPlayerDetails" end
            local close=CreateFrame("Button",nil,playerDetail,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            text(playerDetail,addon.Font("NormalLarge"),25,-25,740,"Player details: shared DKP and this run")
            local scroll=CreateFrame("ScrollFrame",nil,playerDetail,"UIPanelScrollFrameTemplate")
            scroll:SetPoint("TOPLEFT",25,-70); scroll:SetSize(730,400)
            playerDetailText=CreateFrame("EditBox",nil,scroll); playerDetailText:SetMultiLine(true)
            playerDetailText:SetAutoFocus(false); playerDetailText:SetMaxLetters(0)
            playerDetailText:SetFontObject(addon.FontObject("Highlight")); playerDetailText:SetWidth(710); playerDetailText:SetHeight(400)
            playerDetailText:SetScript("OnTextChanged",function()
                playerDetailText:SetHeight(addon.Overview.TextHeight(playerDetailText:GetText(),75,25,400))
            end)
            scroll:SetScrollChild(playerDetailText)
            playerDetail:SetScript("OnUpdate",function()
                if playerDetail:IsShown() then
                    if not safe(function()
                        authorized()
                        if revision~=#ledger.database.events then self:Refresh() end
                    end) then playerDetail:Hide() end
                end
            end)
            self.playerDetailText=playerDetailText
        end
        self:Refresh()
        addon.Preferences.Apply(playerDetail,800,520,{size=1,x=0,y=0})
        closeSubdialogs(playerDetail)
        playerDetail:Show()
    end
    local function showColumns()
        if not columnPanel then
            columnPanel=CreateFrame("Frame",nil,panel,"BackdropTemplate")
            columnPanel:SetSize(400,270); columnPanel:SetPoint("CENTER"); columnPanel:EnableMouse(true)
            columnPanel:SetFrameStrata("FULLSCREEN_DIALOG")
            columnPanel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.SolidWindow(columnPanel,"FULLSCREEN_DIALOG")
            local close=CreateFrame("Button",nil,columnPanel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            text(columnPanel,addon.Font("Normal"),25,-30,350,"Optional roster columns (saved locally)")
            columnPanel.toggles={}
            for i,col in ipairs({{key="account",title="Main"},{key="presence",title="Presence"}}) do
                local b
                b=button(columnPanel,col.title,25,-65-(i-1)*42,330,function()
                    prefs.hidden[col.key]=not prefs.hidden[col.key]
                    if prefs.hidden[col.key] and prefs.sort==col.key then prefs.sort="character"; prefs.descending=false end
                    b:SetText(col.title..(prefs.hidden[col.key] and ": hidden" or ": shown"))
                    self:Refresh()
                end)
                columnPanel.toggles[#columnPanel.toggles+1]={button=b,key=col.key,title=col.title}
            end
        end
        for _,toggle in ipairs(columnPanel.toggles) do
            toggle.button:SetText(toggle.title..(prefs.hidden[toggle.key] and ": hidden" or ": shown"))
        end
        closeSubdialogs(columnPanel)
        columnPanel:Show()
    end
    function self:Show(contextRun)
        authorized()
        if not panel then
            panel=CreateFrame("Frame","CappedDKPRaidOverview",UIParent,"BackdropTemplate")
            panel:Hide()
            panel:SetSize(1140,820); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:SetFrameStrata("DIALOG"); panel:EnableMouse(true); panel:SetMovable(true)
            panel:RegisterForDrag("LeftButton"); panel:SetScript("OnDragStart",panel.StartMoving)
            panel:SetScript("OnDragStop",panel.StopMovingOrSizing)
            addon.Preferences.Attach(panel,"overview",1140,820,report,function()
                quickFilter="all"
                if filterButton then filterButton:SetText("Filter: All") end
                self:Refresh()
                if columnPanel then columnPanel:Hide() end
            end)
            panel:SetScript("OnHide",hideTooltip)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",tile=true,tileSize=32,edgeSize=32})
            addon.MajorWindow(panel)
            if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPRaidOverview" end
            local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
            title=text(panel,addon.Font("NormalLarge"),20,-20,1000)
            text(panel,addon.Font("Highlight"),20,-52,60,"Run ID")
            runInput=edit(panel,80,-48,210)
            text(panel,addon.Font("Highlight"),310,-52,60,"Search")
            search=edit(panel,375,-48,230)
            button(panel,"Refresh",630,-48,100,function() self:Refresh() end)
            summary=text(panel,addon.Font("Highlight"),20,-87,1080)
            filterButton=button(panel,"Filter: All",20,-108,250,function()
                local filters=activeFilters()
                for i,filter in ipairs(filters) do if quickFilter==filter[1] then
                    local nextFilter=filters[i%#filters+1]
                    quickFilter=nextFilter[1]; filterButton:SetText("Filter: "..nextFilter[2]); break
                end end
                playerTable.scroll:SetVerticalScroll(0); self:Refresh()
            end)
            button(panel,"Columns",285,-108,110,showColumns)
            gates.details=button(panel,"Player details",410,-108,125,showPlayerDetail)
            button(panel,"History",550,-108,110,function()
                Check(type(openHistory)=="function","History window unavailable")
                openHistory()
            end)
            text(panel,addon.Font("Normal"),20,-145,1080,"Registered players - click a column to sort; filters affect display only")
            playerTable=tableView(-187,195,{
                {title="Character",key="character",width=260},{title="Main",key="account",width=230},
                {title="DKP",key="balance",width=90},{title="Need/week",key="need",width=110},
                {title="Loot/run",key="count",width=100},{title="Presence",key="presence",width=120}
            },true)
            text(panel,addon.Font("Normal"),20,-400,1080,"Dropped items - observed copies and recorded outcomes")
            dropTable=tableView(-442,150,{
                {title="Drop ID",width=95},{title="Item (hover for tooltip)",width=280},{title="Boss",width=55},
                {title="Status",width=185},{title="Recipient",width=205},{title="DKP",width=60},{title="Source",width=130}
            })
            gates.raid=button(panel,"Handle in Raid night",20,-610,180,function()
                authorized()
                local id=selectedDrop
                local observed=id and ledger.state.drops[id]
                Check(observed,"Select an observed copy in the item list first")
                Check(type(openInRaidNight)=="function","Raid night unavailable; see Diagnostics")
                openInRaidNight(observed.run,id)
            end)
            text(panel,addon.Font("Highlight"),215,-614,870,
                "Loot capture, manual drops, voids and awards are handled in Raid night.")
            local detailScroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            detailScroll:SetPoint("TOPLEFT",20,-650); detailScroll:SetSize(1070,130)
            detail=CreateFrame("EditBox",nil,detailScroll)
            detail:SetMultiLine(true); detail:SetAutoFocus(false); detail:SetMaxLetters(0)
            detail:SetFontObject(addon.FontObject("Highlight")); detail:SetWidth(1040); detail:SetHeight(160)
            detail:SetScript("OnTextChanged",function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(),90,24,160))
            end)
            detailScroll:SetScrollChild(detail)
            local elapsed=0
            panel:SetScript("OnUpdate",function(_,delta)
                if not panel:IsShown() then return end
                elapsed=elapsed+delta
                if elapsed<0.5 then return end
                elapsed=0
                if not safe(function()
                    authorized()
                    if revision~=#ledger.database.events then self:Refresh() end
                end) then
                    panel:Hide()
                    if playerDetail then playerDetail:Hide() end
                end
            end)
            self.panel,self.runInput,self.search=panel,runInput,search
            self.players,self.drops,self.detail,self.summary=playerTable,dropTable,detail,summary
        end
        if contextRun~=nil then runInput:SetText(contextRun) end
        title:SetText((ledger.practice and "TEST MODE | " or "").."Loot & attendance - players, drops and attendance")
        addon.Preferences.Apply(panel,1140,820,prefs)
        self:Refresh(); addon.FocusWindow(panel)
    end
    function self:ResetContext()
        self.data=nil
        if panel then panel:Hide() end
        if playerDetail then playerDetail:Hide() end
        if columnPanel then columnPanel:Hide() end
        hideTooltip()
        selectedPlayer,selectedDrop,revision=nil,nil,nil
        if runInput then runInput:SetText(""); search:SetText("") end
    end
    addon.SafeRegisterEvent(itemEvents,"ITEM_DATA_LOAD_RESULT","overview item refresh")
    itemEvents:SetScript("OnEvent",function(_,event)
        if event=="ITEM_DATA_LOAD_RESULT" and panel and panel:IsShown() then
            safe(function() self:Refresh() end)
        end
    end)
    return self
end

addon.OverviewUI=UI
