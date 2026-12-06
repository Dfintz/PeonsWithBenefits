-- SPDX-License-Identifier: Apache-2.0
-- Read-only branch-and-merge timeline of raid weeks, runs, kills and wipes. Nothing here writes the journal.
local _, addon = ...
local UI = {}
local Check = addon.Check
local PAGE_SIZE = 14
local ROW_HEIGHT, LANE_STEP = 28, 14
local TEXT_X = 8 + (addon.Timeline.maxLanes + 1) * LANE_STEP

local LANE_COLORS = {
    [0] = {0.75, 0.75, 0.78, 1}, {0.35, 0.65, 1, 1}, {0.45, 0.85, 0.5, 1}, {1, 0.7, 0.3, 1},
    {0.85, 0.5, 1, 1}, {1, 0.5, 0.6, 1}, {0.4, 0.85, 0.85, 1}
}
local TAG_COLORS = {
    KILL = {0.5, 1, 0.5}, WIPE = {1, 0.45, 0.45}, RUN = {0.5, 0.75, 1}, MERGE = {0.5, 0.75, 1},
    WEEK = {1, 0.82, 0.3}, SIGNUP = {0.75, 0.7, 0.95}, FACT = {1, 0.7, 0.35}
}
-- Row and detail labels only; copied text keeps the journal tags.
local TAG_LABELS = {
    KILL = "Kill", WIPE = "Wipe", RUN = "Run", MERGE = "Run end", WEEK = "Week", SIGNUP = "Sign-up", FACT = "Note"
}

local function paint(texture, color)
    if type(texture.SetColorTexture) == "function" then
        texture:SetColorTexture(color[1], color[2], color[3], color[4] or 1)
    else
        texture:SetTexture("Interface\\Buttons\\WHITE8X8")
        if type(texture.SetVertexColor) == "function" then
            texture:SetVertexColor(color[1], color[2], color[3], color[4] or 1)
        end
    end
end

function UI.New(ledger, status, report, host)
    local self = {}
    local embedded = host ~= nil
    local panel, queryInput, summary, pageLabel, previous, nextPage, detail, detailScroll, rows
    local page, revision, built, info, bundle = 1, nil, {}, nil, nil
    local selectedKey, contextRun, contextAccount
    local rowKeys = {}
    -- A row's identity across refreshes: kind, exact time, run, raid, boss and title. A counter splits exact twins,
    -- so at most one row is ever ticked.
    local function keyRows(list)
        local keys, seen = {}, {}
        for _, item in ipairs(list) do
            local base = table.concat({tostring(item.tag), tostring(item.time), tostring(item.run), tostring(item.raid),
                tostring(item.boss), tostring(item.ordinal), tostring(item.title), tostring(item.source)}, "|")
            seen[base] = (seen[base] or 0) + 1
            keys[item] = base .. "|" .. seen[base]
        end
        return keys
    end

    local function authorized()
        Check(ledger, "Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state, ledger.actor)
    end
    local function safe(callback)
        local ok, reason = pcall(callback)
        if not ok then
            report("Timeline ERROR: " .. tostring(reason))
            if summary then summary:SetText("ERROR: " .. tostring(reason)) end
        end
        return ok
    end
    local function setDetail(value)
        detail:SetText(value)
        detail:SetCursorPosition(0)
        detailScroll:SetVerticalScroll(0)
    end
    local function describe(item)
        local lines = {item.when .. " | " .. (TAG_LABELS[item.tag] or item.tag) .. " | " .. item.title, item.detail or "",
            "Source: " .. tostring(item.source)}
        if item.run then lines[#lines + 1] = "Run: " .. item.run end
        if item.members and #item.members > 0 then
            lines[#lines + 1] = (item.signedUp and "Signed up: " or "Present: ") .. table.concat(item.members, ", ")
                .. (item.memberTotal and item.memberTotal > #item.members
                    and (" and " .. (item.memberTotal - #item.members) .. " more") or "")
        end
        return table.concat(lines, "\n")
    end
    local function render()
        authorized()
        local clockOK, now = pcall(addon.Client.Clock)
        if bundle == nil then bundle = addon.RaidHelper.Load(clockOK and now or nil) or false end
        built, info = addon.Timeline.Build(ledger, {
            query = queryInput:GetText(),
            runID = contextRun,
            accountID = contextAccount,
            bundle = bundle or nil,
            wipes = addon.WipeLog.List(ledger.practice)
        })
        rowKeys = keyRows(built)
        local pages = math.max(1, math.ceil(#built / PAGE_SIZE))
        page = math.max(1, math.min(page, pages))
        local first = (page - 1) * PAGE_SIZE
        for index, row in ipairs(rows) do
            local item = built[first + index]
            row.item = item
            addon.SelectRow(row, item ~= nil and selectedKey ~= nil and rowKeys[item] == selectedKey)
            if item then
                row.when:SetText(item.when)
                row.tag:SetText(TAG_LABELS[item.tag] or item.tag)
                local color = TAG_COLORS[item.tag] or {1, 1, 1}
                row.tag:SetTextColor(color[1], color[2], color[3])
                row.title:SetText(item.title)
                for lane = 0, addon.Timeline.maxLanes do
                    if item.active[lane] then row.rails[lane]:Show() else row.rails[lane]:Hide() end
                end
                row.node:ClearAllPoints()
                row.node:SetPoint("TOPLEFT", row, "TOPLEFT", 8 + item.lane * LANE_STEP - 4, -9)
                paint(row.node, LANE_COLORS[item.lane] or LANE_COLORS[0])
                row.node:Show()
                if item.connect then
                    row.branch:SetSize(item.lane * LANE_STEP, 2)
                    paint(row.branch, LANE_COLORS[item.lane] or LANE_COLORS[0])
                    row.branch:Show()
                else
                    row.branch:Hide()
                end
                row:Show()
            else
                row:Hide()
            end
        end
        local scope = ledger.practice and "TEST MODE | Practice records only; no wipes or Raid-Helper data. " or ""
        if contextRun then scope = scope .. "Run " .. contextRun .. " | "
        elseif contextAccount then scope = scope .. "Account " .. contextAccount .. " | " end
        if #built == 0 then
            summary:SetText(scope .. (#ledger.database.events == 0 and "Nothing recorded yet. Start a raid run to see the timeline."
                or "Nothing matches. Clear the search to show everything."))
        else
            summary:SetText(("%s%d runs | %d kills | %d observed wipes | %s%s"):format(scope, info.runs, info.kills,
                info.wipes, info.external and "Raid-Helper data loaded" or "no Raid-Helper data",
                info.truncated and (" | newest " .. info.shown .. " of " .. info.total .. " shown") or ""))
        end
        pageLabel:SetText(("%d row(s) | Page %d/%d"):format(#built, page, pages))
        previous:SetEnabled(page > 1)
        nextPage:SetEnabled(page < pages)
        revision = #ledger.database.events
    end
    function self:Refresh()
        if not panel or not panel:IsShown() then return end
        safe(render)
    end
    function self:Show(context)
        authorized()
        contextRun = type(context) == "table" and context.runID or nil
        contextAccount = type(context) == "table" and context.accountID or nil
        if not panel then
            if embedded then
                panel = type(host) == "function" and host() or host
            else
                panel = CreateFrame("Frame", "CappedDKPTimeline", UIParent, "BackdropTemplate")
                panel:Hide(); panel:SetSize(980, 700); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
                panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
                panel:SetScript("OnDragStart", panel.StartMoving); panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
                panel:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
                addon.MajorWindow(panel)
                addon.Preferences.Attach(panel,"timeline",980,700,report)
                if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPTimeline" end
                local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
                local title = panel:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
                title:SetPoint("TOPLEFT", 25, -25); title:SetText("Raid timeline")
            end
            local searchLabel = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            searchLabel:SetPoint("TOPLEFT", 25, -62); searchLabel:SetText("Search")
            queryInput = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
            queryInput:SetSize(360, 25); queryInput:SetPoint("TOPLEFT", 80, -55)
            queryInput:SetAutoFocus(false); queryInput:SetMaxLetters(120)
            local function search() page = 1; queryInput:ClearFocus(); self:Refresh() end
            queryInput:SetScript("OnEscapePressed", function() queryInput:ClearFocus() end)
            queryInput:SetScript("OnEnterPressed", search)
            local function button(label, x, y, width, callback)
                local control = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
                control:SetSize(width, 25); control:SetPoint("TOPLEFT", x, y); control:SetText(label)
                control:SetScript("OnClick", function() safe(callback) end)
                return control
            end
            button("Search", 460, -55, 90, search)
            button("Clear", 555, -55, 80, function() queryInput:SetText(""); search() end)
            button("Copy as text", 840, -55, 115, function()
                authorized()
                setDetail(addon.Timeline.Text(built, info and info.lanes or 0))
            end)
            summary = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            summary:SetPoint("TOPLEFT", 25, -92); summary:SetWidth(930); summary:SetJustifyH("LEFT")
            rows = {}
            for index = 1, PAGE_SIZE do
                local row = CreateFrame("Button", nil, panel)
                row:SetSize(930, ROW_HEIGHT)
                row:SetPoint("TOPLEFT", 25, -125 - (index - 1) * ROW_HEIGHT)
                -- The lane lines own the left edge, so the tick sits just after them.
                addon.StyleRow(row, index, TEXT_X)
                row.rails = {}
                for lane = 0, addon.Timeline.maxLanes do
                    local rail = row:CreateTexture(nil, "ARTWORK")
                    rail:SetPoint("TOPLEFT", row, "TOPLEFT", 8 + lane * LANE_STEP, 0)
                    rail:SetSize(2, ROW_HEIGHT)
                    paint(rail, {LANE_COLORS[lane][1] * 0.6, LANE_COLORS[lane][2] * 0.6, LANE_COLORS[lane][3] * 0.6, 1})
                    row.rails[lane] = rail
                end
                row.branch = row:CreateTexture(nil, "ARTWORK")
                row.branch:SetPoint("TOPLEFT", row, "TOPLEFT", 8, -13)
                row.node = row:CreateTexture(nil, "OVERLAY")
                row.node:SetSize(10, 10)
                local textX = TEXT_X + addon.TICK_INSET
                row.when = row:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
                row.when:SetPoint("TOPLEFT", textX, -7); row.when:SetWidth(140); row.when:SetJustifyH("LEFT")
                row.when:SetWordWrap(false)
                row.tag = row:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
                row.tag:SetPoint("TOPLEFT", textX + 145, -7); row.tag:SetWidth(65); row.tag:SetJustifyH("LEFT")
                row.title = row:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
                row.title:SetPoint("TOPLEFT", textX + 215, -7); row.title:SetWidth(930 - textX - 225)
                row.title:SetJustifyH("LEFT"); row.title:SetMaxLines(1); row.title:SetWordWrap(false)
                row:SetScript("OnClick", function()
                    if row.item then safe(function()
                        authorized()
                        selectedKey = rowKeys[row.item]
                        for _, other in ipairs(rows) do addon.SelectRow(other, other == row) end
                        setDetail(describe(row.item))
                    end) end
                end)
                rows[index] = row
            end
            pageLabel = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            pageLabel:SetPoint("TOPLEFT", 25, -525)
            previous = button("Previous", 735, -520, 100, function() page = math.max(1, page - 1); self:Refresh() end)
            nextPage = button("Next", 845, -520, 100, function() page = page + 1; self:Refresh() end)
            local help = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            help:SetPoint("TOPLEFT", 25, -552); help:SetWidth(930); help:SetJustifyH("LEFT")
            help:SetText("Recorded entries are the record. Wipes are seen only on this PC. Sign-ups and notes come from "
                .. "a snapshot file and aren't checked.")
            detailScroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
            detailScroll:SetPoint("TOPLEFT", 25, -585); detailScroll:SetSize(900, 90)
            detail = CreateFrame("EditBox", nil, detailScroll)
            detail:SetWidth(880); detail:SetHeight(90); detail:SetMultiLine(true)
            detail:SetAutoFocus(false); detail:SetMaxLetters(0); detail:SetFontObject(addon.FontObject("Highlight"))
            detail:SetScript("OnEscapePressed", function() detail:ClearFocus() end)
            detail:SetScript("OnTextChanged", function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(), 100, 22, 90))
            end)
            detailScroll:SetScrollChild(detail)
            local elapsed = 0
            panel:SetScript("OnUpdate", function(_, delta)
                if not panel:IsShown() then return end
                elapsed = elapsed + delta
                if elapsed < 0.5 then return end
                elapsed = 0
                if revision ~= #ledger.database.events then
                    if not safe(render) then panel:Hide() end
                end
            end)
            self.panel, self.query, self.rows, self.detail = panel, queryInput, rows, detail
        end
        page, bundle, selectedKey = 1, nil, nil
        queryInput:SetText("")
        setDetail("Select a row for details, or use Copy as text to share this timeline.")
        panel:Show()
        if not embedded then addon.FocusWindow(panel) end
        safe(render)
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        if queryInput then queryInput:SetText("") end
        if detail then detail:SetText("") end
        built, info, bundle, revision, page, selectedKey, rowKeys = {}, nil, nil, nil, 1, nil, {}
        for _, row in ipairs(rows or {}) do row.item = nil; addon.SelectRow(row, false); row:Hide() end
    end
    return self
end

addon.TimelineUI = UI
