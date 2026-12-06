-- SPDX-License-Identifier: Apache-2.0
-- Paginated read-only history browser; rows are rebuilt from journal entries.
local _, addon = ...
local UI = {}
local Check = addon.Check
local PAGE_SIZE = 15

function UI.New(ledger, status, report, host, openTimeline)
    local self = {}
    local embedded = host ~= nil
    local panel, queryInput, kindInput, summary, detail, detailScroll, pageLabel, rows, previous, nextPage
    local currentPage, revision, ordered = 1, nil, {}
    local timelineRun,timelineAccount,selectedRecord
    local runTimelineButton,accountTimelineButton,viewButton
    local prefs=addon.Preferences.Window("history")
    local sortButtons = {}
    -- History opens on handed-out loot; every journal entry stays one tab away.
    local view, lootTab, allTab, kindLabel = "loot", nil, nil, nil
    local TITLES = {
        loot = {id = "Award", time = "Date / time", action = "Item", actor = "Winner", summary = "Result"},
        all = {id = "Entry", time = "Date / time", action = "Action", actor = "Recorded by", summary = "Details"}
    }
    local function itemName(id)
        return addon.Client.ItemName(id, ledger and ledger.practice) or ("Item #" .. tostring(id))
    end
    local function when(seconds)
        local ok, text = pcall(function()
            Check(type(date) == "function", "Date formatter unavailable")
            return date("%Y-%m-%d %H:%M", seconds)
        end)
        return ok and type(text) == "string" and text or tostring(seconds)
    end

    local function authorized()
        Check(ledger, "Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state, ledger.actor)
    end
    local function safe(callback)
        local ok, reason = pcall(callback)
        if not ok then
            report("History ERROR: " .. tostring(reason))
            if detail then detail:SetText("ERROR: " .. tostring(reason)) end
        end
        return ok
    end
    local function text(parent, x, y, width, value, font)
        local label = parent:CreateFontString(nil, "OVERLAY", font or addon.Font("Highlight"))
        label:SetPoint("TOPLEFT", x, y)
        label:SetWidth(width)
        label:SetJustifyH("LEFT")
        if value then label:SetText(value) end
        return label
    end
    local function button(parent, title, x, y, width, callback)
        local control = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
        control:SetSize(width, 25)
        control:SetPoint("TOPLEFT", x, y)
        control:SetText(title)
        control:SetScript("OnClick", function() safe(callback) end)
        return control
    end
    local function edit(parent, x, y, width, maxLetters)
        local field = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
        field:SetSize(width, 25)
        field:SetPoint("TOPLEFT", x, y)
        field:SetAutoFocus(false)
        field:SetMaxLetters(maxLetters)
        field:SetScript("OnEscapePressed", function() field:ClearFocus() end)
        return field
    end
    local function refreshRows()
        authorized()
        selectedRecord=nil
        if runTimelineButton then runTimelineButton:Hide() end
        if accountTimelineButton then accountTimelineButton:Hide() end
        local loot = view == "loot"
        local options = {
            query = queryInput:GetText(),
            kind = kindInput:GetText(),
            runID=timelineRun,
            accountID=timelineAccount,
            sort = prefs.sort,
            descending = prefs.descending,
            nameOf = itemName
        }
        ordered = loot and addon.History.Loot(ledger, options) or addon.History.Build(ledger, options)
        addon.LearnClasses(ledger)
        if lootTab then
            addon.MarkTab(lootTab, loot); addon.MarkTab(allTab, not loot)
        elseif viewButton then
            viewButton:SetText(loot and "View: Loot" or "View: All entries")
        end
        if loot then kindInput:Hide(); kindLabel:Hide() else kindInput:Show(); kindLabel:Show() end
        local pages = math.max(1, math.ceil(#ordered / PAGE_SIZE))
        currentPage = math.max(1, math.min(currentPage, pages))
        local first = (currentPage - 1) * PAGE_SIZE + 1
        local last = math.min(#ordered, first + PAGE_SIZE - 1)
        for offset = 1, PAGE_SIZE do
            local rowIndex = first + offset - 1
            local record = ordered[rowIndex]
            local row = rows[offset]
            if record then
                row.record = record
                addon.SelectRow(row, selectedRecord ~= nil and selectedRecord.id == record.id)
                row.id:SetText("#" .. record.id)
                row.time:SetText(when(record.time))
                row.kind:SetText(record.action)
                row.actor:SetText(record.actor)
                addon.PaintName(row.actor, record.actor)
                row.summary:SetText(record.summary)
                row:Show()
            else
                row.record = nil
                addon.SelectRow(row, false)
                row:Hide()
            end
        end
        pageLabel:SetText(("Showing %d-%d of %d | Page %d/%d"):format(
            #ordered == 0 and 0 or first, last, #ordered, currentPage, pages))
        local scope=timelineRun and ("Run: "..timelineRun)
            or timelineAccount and ("Account: "..timelineAccount) or (loot and "Loot handed out" or "All records")
        summary:SetText(scope.." | "..(ledger.practice and "TEST MODE | " or "")..(#ordered == 0
            and (loot and (next(ledger.state.awards) == nil and "No loot handed out yet."
                    or "No loot matches. Clear filters to show every item.")
                or #ledger.database.events==0 and "Nothing recorded yet."
                or "Nothing matches. Clear the search and event type to see everything.")
            or loot and "Newest first. Select an item to see who claimed, passed and rolled."
            or "Click a row to see everything that was recorded."))
        detail:SetText(loot and "Select an item to see how it was decided." or "Click an entry to see what was recorded.")
        detailScroll:SetVerticalScroll(0)
        previous:SetEnabled(currentPage>1); nextPage:SetEnabled(currentPage<pages)
        for key, control in pairs(sortButtons) do
            control.title = TITLES[view][key]
            control:SetText(key == prefs.sort and (control.title .. (prefs.descending and " v" or " ^")) or control.title)
        end
        revision = #ledger.database.events
    end
    -- Readable first; the raw journal record only with Debug mode on.
    local function describe(record)
        local lines
        if view == "loot" then
            local award = ledger.state.awards[record.award]
            lines = {record.action .. " (#" .. tostring(record.item) .. ") -> " .. record.actor,
                record.summary .. " | " .. when(record.time)
                    .. (award and award.actor and (" | recorded by " .. award.actor) or "")}
            local ok, story = pcall(addon.Overview.ItemStory, ledger, {award = record.award})
            if ok and story and #story.rows > 0 then
                local parts = {}
                for _, r in ipairs(story.rows) do
                    parts[#parts + 1] = r.character .. " (" .. r.choice .. (r.won and ", won" or "")
                        .. (r.roll and (", rolled " .. r.roll) or "")
                        .. (r.withdrawn and ", withdrawn: missed both roll calls" or "") .. ")"
                end
                lines[#lines + 1] = "Choices: " .. table.concat(parts, ", ")
            end
        else
            lines = {("Entry #%d | %s | %s | %s"):format(record.id, record.action, when(record.time), record.actor),
                record.summary}
        end
        if addon.Preferences.DebugEnabled() then
            lines[#lines + 1] = "\nOriginal record (JSON):\n" .. ledger:EventJSON(record.id):gsub("|","||")
        end
        return table.concat(lines, "\n")
    end
    function self:Refresh()
        safe(refreshRows)
    end
    function self:Show(context)
        authorized()
        timelineRun=type(context)=="table" and context.runID or nil
        timelineAccount=type(context)=="table" and context.runID==nil and context.accountID or nil
        selectedRecord=nil
        currentPage=1
        if type(context)=="table" then view="all" end
        if not panel then
            if embedded then
                panel = type(host) == "function" and host() or host
            else
                panel = CreateFrame("Frame", "CappedDKPHistory", UIParent, "BackdropTemplate")
                panel:Hide()
                panel:SetSize(1080, 730)
                panel:SetPoint("CENTER")
                panel:SetClampedToScreen(true)
                panel:SetFrameStrata("FULLSCREEN_DIALOG")
                panel:EnableMouse(true)
                panel:SetMovable(true)
                panel:RegisterForDrag("LeftButton")
                panel:SetScript("OnDragStart", panel.StartMoving)
                panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
                panel:SetBackdrop({
                    bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
                    edgeSize = 32
                })
                addon.MajorWindow(panel)
                addon.Preferences.Attach(panel,"history",1080,730,report,function() self:Refresh() end)
                if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPHistory" end
                local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
                close:SetPoint("TOPRIGHT", -5, -5)
                text(panel, 25, -25, 560, "History", addon.Font("NormalLarge"))
                lootTab = button(panel, "Loot", 760, -22, 120, function() view = "loot"; currentPage = 1; self:Refresh() end)
                allTab = button(panel, "All entries", 885, -22, 150, function() view = "all"; currentPage = 1; self:Refresh() end)
            end
            local searchX, queryX, queryWidth, kindLabelX, kindX, kindWidth, searchButtonX, clearButtonX =
                25, 90, 390, 505, 585, 145, 815, 910
            if embedded then
                queryWidth, kindLabelX, kindX, kindWidth, searchButtonX, clearButtonX = 320, 415, 495, 115, 620, 710
            end
            text(panel, searchX, -60, 70, "Search")
            queryInput = edit(panel, queryX, -55, queryWidth, 120)
            kindLabel = text(panel, kindLabelX, -60, 78, "Event type")
            kindInput = edit(panel, kindX, -55, kindWidth, 40)
            local function applySearch()
                currentPage=1; selectedRecord=nil; self:Refresh(); queryInput:ClearFocus(); kindInput:ClearFocus()
            end
            queryInput:SetScript("OnEnterPressed",applySearch)
            kindInput:SetScript("OnEnterPressed",applySearch)
            button(panel, "Search", searchButtonX, -55, 80, applySearch)
            button(panel, "Clear filters", clearButtonX, -55, 125, function()
                queryInput:SetText(""); kindInput:SetText(""); timelineRun=nil; timelineAccount=nil; applySearch()
            end)
            if embedded then
                viewButton=button(panel,"View: Loot",845,-55,190,function()
                    view=view=="loot" and "all" or "loot"; currentPage=1; selectedRecord=nil; self:Refresh()
                end)
            end
            summary = text(panel, 25, -95, 680)
            runTimelineButton=button(panel,"Run timeline",720,-95,145,function()
                if selectedRecord and selectedRecord.run~="-" then
                    local context={runID=selectedRecord.run}
                    if openTimeline then openTimeline(context)
                    else timelineRun=context.runID; timelineAccount=nil; currentPage=1; self:Refresh() end
                end
            end)
            accountTimelineButton=button(panel,"Account timeline",875,-95,155,function()
                if selectedRecord and selectedRecord.account~="-" then
                    local context={accountID=selectedRecord.account}
                    if openTimeline then openTimeline(context)
                    else timelineAccount=context.accountID; timelineRun=nil; currentPage=1; self:Refresh() end
                end
            end)
            runTimelineButton:Hide(); accountTimelineButton:Hide()
            local columns = {
                {key = "id", title = "Entry", width = 92},
                {key = "time", title = "Date / time", width = 140},
                {key = "action", title = "Action", width = 140},
                {key = "actor", title = "Recorded by", width = 150},
                {key = "summary", title = "Details", width = 508}
            }
            local columnX = 25
            for _, column in ipairs(columns) do
                local control
                control = button(panel, column.title, columnX, -130, column.width - 4, function()
                    if prefs.sort == column.key then prefs.descending = not prefs.descending
                    else
                        prefs.sort = column.key
                        prefs.descending = prefs.sort == "id" or prefs.sort == "time"
                    end
                    currentPage = 1
                    self:Refresh()
                end)
                control.title = column.title
                sortButtons[column.key] = control
                columnX = columnX + column.width
            end
            rows = {}
            for index = 1, PAGE_SIZE do
                local row = CreateFrame("Button", nil, panel)
                row:SetSize(1030, 26)
                row:SetPoint("TOPLEFT", 25, -165 - (index - 1) * 26)
                addon.StyleRow(row, index)
                row.cells = {}
                local cellX = 0
                for cellIndex, column in ipairs(columns) do
                    local inset = cellIndex == 1 and addon.TICK_INSET or 0
                    row.cells[cellIndex] = text(row, cellX + inset, -4, column.width - 6 - inset, "")
                    row.cells[cellIndex]:SetMaxLines(1)
                    row.cells[cellIndex]:SetWordWrap(false)
                    cellX = cellX + column.width
                end
                row.id, row.time, row.kind, row.actor, row.summary =
                    row.cells[1], row.cells[2], row.cells[3], row.cells[4], row.cells[5]
                row:SetScript("OnClick", function()
                    safe(function()
                        authorized()
                        if row.record then
                            selectedRecord=row.record
                            for _, other in ipairs(rows) do addon.SelectRow(other, other == row) end
                            if row.record.run~="-" then runTimelineButton:Show() else runTimelineButton:Hide() end
                            if row.record.account~="-" then accountTimelineButton:Show() else accountTimelineButton:Hide() end
                            detail:SetText(describe(row.record))
                            detail:SetCursorPosition(0); detailScroll:SetVerticalScroll(0)
                        end
                    end)
                end)
                rows[index] = row
            end
            pageLabel = text(panel, 25, -580, 700)
            previous=button(panel, "Previous", 800, -575, 110, function()
                currentPage = math.max(1, currentPage - 1)
                self:Refresh()
            end)
            nextPage=button(panel, "Next", 920, -575, 110, function()
                currentPage = currentPage + 1
                self:Refresh()
            end)
            detailScroll=CreateFrame("ScrollFrame",nil,panel,"UIPanelScrollFrameTemplate")
            detailScroll:SetPoint("TOPLEFT",25,-620); detailScroll:SetSize(1010,90)
            detail=CreateFrame("EditBox",nil,detailScroll)
            detail:SetWidth(985); detail:SetHeight(90); detail:SetMultiLine(true)
            detail:SetAutoFocus(false); detail:SetMaxLetters(0); detail:SetFontObject(addon.FontObject("Highlight"))
            detail:SetScript("OnEscapePressed",function() detail:ClearFocus() end)
            detail:SetScript("OnTextChanged",function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(),100,22,90))
            end)
            detailScroll:SetScrollChild(detail)
            local elapsed = 0
            panel:SetScript("OnUpdate", function(_, delta)
                if not panel:IsShown() then return end
                elapsed = elapsed + delta
                if elapsed < 0.5 then return end
                elapsed = 0
                if not safe(function()
                    authorized()
                    if revision ~= #ledger.database.events then refreshRows() end
                end) then panel:Hide(); detail:SetText("") end
            end)
            self.panel,self.query,self.kind,self.rows,self.detail=panel,queryInput,kindInput,rows,detail
        end
        currentPage = 1
        if not embedded then addon.Preferences.Apply(panel,1080,730,prefs) end
        self:Refresh()
        if not embedded then addon.FocusWindow(panel) end
        panel:Show()
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        if queryInput then queryInput:SetText(""); kindInput:SetText("") end
        if detail then detail:SetText("") end
        timelineRun,timelineAccount,selectedRecord=nil,nil,nil
        view="loot"
        if runTimelineButton then runTimelineButton:Hide() end
        if accountTimelineButton then accountTimelineButton:Hide() end
        for _,row in ipairs(rows or {}) do row.record=nil; row:Hide() end
        ordered, revision, currentPage = {}, nil, 1
    end
    return self
end

addon.HistoryUI = UI
