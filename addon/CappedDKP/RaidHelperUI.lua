-- SPDX-License-Identifier: Apache-2.0
-- Read-only Raid-Helper balance check. The journal is the record and Raid-Helper mirrors it; nothing is written here.
local _, addon = ...
local UI = {}
local Check = addon.Check
local PAGE_SIZE = 10

function UI.New(ledger, status, report, openForm, host)
    local self = {}
    local embedded = host ~= nil
    local panel, summary, filterButton, pageLabel, previous, nextPage, selectedText, actionButton, rows
    local page, onlyAttention, selectedKey = 1, true, nil
    local data, dataReason, result

    local function authorized()
        Check(ledger, "Local ledger unavailable")
        Check(not ledger.practice, "Raid-Helper balances are not used in TEST MODE; exit practice first.")
        addon.Rules.RequireOverview(ledger.state, ledger.actor)
    end
    local function safe(callback)
        local ok, reason = pcall(callback)
        if not ok then
            report("Raid-Helper ERROR: " .. tostring(reason))
            if summary then summary:SetText("ERROR: " .. tostring(reason)) end
        end
        return ok
    end
    local function key(row) return row.id .. ":" .. row.state end
    local function visibleRows()
        local list = {}
        for _, row in ipairs(result and result.rows or {}) do
            if not onlyAttention or row.state ~= "match" and row.state ~= "absent" then list[#list + 1] = row end
        end
        return list
    end
    local function selected(list)
        for _, row in ipairs(list) do if key(row) == selectedKey then return row end end
    end
    local function actionFor(row)
        if not row then return nil, "Select a row." end
        if row.state == "unlinked" then
            return "Link Discord ID", function()
                openForm("discord", {row.suggestion, row.id, "Raid-Helper member " .. row.id})
            end
        end
        return nil, row.reason or "Nothing to do for this row."
    end
    local function load()
        local clockOK, now = pcall(addon.Client.Clock)
        data, dataReason = addon.RaidHelper.Load(clockOK and now or nil)
        result = data and addon.RaidHelper.Reconcile(ledger.state, data) or nil
    end
    local function render()
        authorized()
        if not result then
            summary:SetText(tostring(dataReason or "No snapshot.")
                .. " Build one offline with tools\\capped_dkp_raidhelper.py, copy it into the addon folder, then /reload.")
        else
            local c = result.counts
            summary:SetText(("Snapshot %s | %s | %d need attention, %d match%s"):format(
                addon.Timeline.Format(data.generated), addon.RaidHelper.AgeText(data.age), c.attention,
                c.match or 0, #data.issues > 0 and (" | " .. data.issues[1]) or ""))
        end
        local list = visibleRows()
        local pages = math.max(1, math.ceil(#list / PAGE_SIZE))
        page = math.max(1, math.min(page, pages))
        local first = (page - 1) * PAGE_SIZE
        for index, row in ipairs(rows) do
            local item = list[first + index]
            if item then
                row.item = item
                local label = addon.RaidHelper.stateLabels[item.state] or item.state
                row.name:SetText(item.name)
                addon.SelectRow(row, selectedKey == key(item))
                row.values:SetText(("Raid-Helper %s | Journal %s"):format(
                    item.value ~= nil and tostring(item.value) or "-", item.balance ~= nil and tostring(item.balance) or "-"))
                row.state:SetText(label)
                row:Show()
            else
                row.item = nil
                addon.SelectRow(row, false)
                row:Hide()
            end
        end
        filterButton:SetText(onlyAttention and "Showing: needs action" or "Showing: all")
        pageLabel:SetText(("%d row(s) | Page %d/%d"):format(#list, page, pages))
        previous:SetEnabled(page > 1)
        nextPage:SetEnabled(page < pages)
        local row = selected(list)
        local label, action = actionFor(row)
        if row then
            selectedText:SetText(row.name .. ": " .. (row.reason or "Journal and Raid-Helper agree."))
        else
            selectedText:SetText(#list == 0 and (result and "Nothing needs action." or "") or "Select a row to see what to do.")
        end
        actionButton.action = label and action or nil
        actionButton:SetText(label or "No action")
        actionButton:SetEnabled(label ~= nil)
    end
    function self:Refresh()
        if not panel or not panel:IsShown() then return end
        safe(function()
            if data then result = addon.RaidHelper.Reconcile(ledger.state, data) end
            render()
        end)
    end
    function self:Show()
        authorized()
        if not panel then
            if embedded then
                panel = type(host) == "function" and host() or host
            else
                panel = CreateFrame("Frame", "CappedDKPRaidHelper", UIParent, "BackdropTemplate")
                panel:Hide(); panel:SetSize(760, 560); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
                panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
                panel:SetScript("OnDragStart", panel.StartMoving); panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
                panel:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
                addon.MajorWindow(panel)
                addon.Preferences.Attach(panel,"raidhelper",760,560,report)
                if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPRaidHelper" end
                local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
                local title = panel:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
                title:SetPoint("TOPLEFT", 25, -25); title:SetText("Raid-Helper balances")
            end
            summary = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            summary:SetPoint("TOPLEFT", 25, -55); summary:SetWidth(690); summary:SetJustifyH("LEFT")
            filterButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
            filterButton:SetSize(170, 24); filterButton:SetPoint("TOPLEFT", 25, -90)
            filterButton:SetScript("OnClick", function()
                onlyAttention = not onlyAttention; page = 1; selectedKey = nil; self:Refresh()
            end)
            rows = {}
            for index = 1, PAGE_SIZE do
                local y = -125 - (index - 1) * 31
                local row = CreateFrame("Button", nil, panel)
                row:SetSize(710, 28); row:SetPoint("TOPLEFT", 25, y)
                addon.StyleRow(row, index)
                row.name = row:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
                row.name:SetPoint("TOPLEFT", addon.TICK_INSET, -6); row.name:SetWidth(222); row.name:SetJustifyH("LEFT")
                row.name:SetMaxLines(1); row.name:SetWordWrap(false)
                row.values = row:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
                row.values:SetPoint("TOPLEFT", 250, -6); row.values:SetWidth(330); row.values:SetJustifyH("LEFT")
                row.state = row:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
                row.state:SetPoint("TOPRIGHT", -4, -6); row.state:SetWidth(110); row.state:SetJustifyH("RIGHT")
                row:SetScript("OnClick", function()
                    if row.item then selectedKey = key(row.item); safe(render) end
                end)
                rows[index] = row
            end
            pageLabel = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            pageLabel:SetPoint("TOPLEFT", 25, -445)
            previous = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
            previous:SetSize(90, 24); previous:SetPoint("TOPRIGHT", -125, -440); previous:SetText("Previous")
            previous:SetScript("OnClick", function() page = math.max(1, page - 1); self:Refresh() end)
            nextPage = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
            nextPage:SetSize(90, 24); nextPage:SetPoint("TOPRIGHT", -30, -440); nextPage:SetText("Next")
            nextPage:SetScript("OnClick", function() page = page + 1; self:Refresh() end)
            selectedText = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            selectedText:SetPoint("TOPLEFT", 25, -475); selectedText:SetWidth(540); selectedText:SetJustifyH("LEFT")
            actionButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
            actionButton:SetSize(160, 26); actionButton:SetPoint("TOPRIGHT", -30, -472)
            actionButton:SetScript("OnClick", function()
                if actionButton.action then safe(actionButton.action) end
            end)
            local help = panel:CreateFontString(nil, "OVERLAY", addon.Font("Disable"))
            help:SetPoint("TOPLEFT", 25, -510); help:SetWidth(700); help:SetJustifyH("LEFT")
            help:SetText("The addon's records count; Raid-Helper only mirrors them. This window compares a snapshot and "
                .. "changes nothing; correct Raid-Helper outside the game with tools\\capped_dkp_raidhelper_push.py.")
            self.panel = panel
        end
        load()
        page, selectedKey = 1, nil
        panel:Show()
        if not embedded then addon.FocusWindow(panel) end
        safe(render)
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        data, dataReason, result, selectedKey, page = nil, nil, nil, nil, 1
        for _, row in ipairs(rows or {}) do row.item = nil; row:Hide() end
    end
    return self
end

addon.RaidHelperUI = UI
