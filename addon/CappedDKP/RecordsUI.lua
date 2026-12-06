-- SPDX-License-Identifier: Apache-2.0
-- One read-only home for journal history, raid timelines and external reconciliation.
local _, addon = ...
local UI = {}
local Check = addon.Check

local VIEWS = {
    {key = "journal", label = "Journal"},
    {key = "timeline", label = "Timeline"},
    {key = "reconciliation", label = "Reconcile"}
}
local VIEW_KEYS = {journal = true, timeline = true, reconciliation = true}

function UI.New(ledger, report)
    local self = {}
    local panel, title, scope, clearContext
    local pages, tabs, views = {}, {}, {}
    local active, context = "journal", nil
    local WIDTH, HEIGHT = 1080, 730

    local function contextText()
        if not context then return "" end
        local value = context.runID and ("Run: " .. context.runID)
            or context.accountID and ("Account: " .. context.accountID) or ""
        if active == "reconciliation" and value ~= "" then
            return value .. " (reconciliation is guild-wide)"
        end
        return value
    end
    local function updateHeader()
        if not title then return end
        title:SetText("Records")
        scope:SetText(contextText())
        if context then clearContext:Show() else clearContext:Hide() end
        for _, entry in ipairs(VIEWS) do addon.MarkTab(tabs[entry.key], active == entry.key) end
    end
    local function create()
        if panel then return end
        panel = CreateFrame("Frame", "CappedDKPRecords", UIParent, "BackdropTemplate")
        panel:Hide()
        panel:SetSize(WIDTH, HEIGHT)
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
        addon.Preferences.Attach(panel, "history", WIDTH, HEIGHT, report, function()
            self:ResetContext()
            for _, view in pairs(views) do
                if view.ResetContext then view:ResetContext() end
            end
        end)
        if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPRecords" end
        local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
        close:SetPoint("TOPRIGHT", -5, -5)
        title = panel:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
        title:SetPoint("TOPLEFT", 25, -25)
        title:SetWidth(280)
        scope = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
        scope:SetPoint("TOPLEFT", 305, -25)
        scope:SetWidth(225)
        scope:SetJustifyH("LEFT")
        local function tab(key, label, x)
            local button = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
            button:SetSize(122, 25)
            button:SetPoint("TOPLEFT", x, -22)
            button:SetText(label)
            button:SetScript("OnClick", function() self:Switch(key) end)
            tabs[key] = button
        end
        tab("journal", "Journal", 550)
        tab("timeline", "Timeline", 675)
        tab("reconciliation", "Reconcile", 800)
        clearContext = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
        clearContext:SetSize(105, 25)
        clearContext:SetPoint("TOPLEFT", 925, -22)
        clearContext:SetText("Clear filter")
        clearContext:SetScript("OnClick", function()
            context = nil
            self:Switch(active)
        end)
        for _, entry in ipairs(VIEWS) do
            local page = CreateFrame("Frame", "CappedDKP" .. (entry.key == "journal" and "History"
                or entry.key == "timeline" and "Timeline" or "RaidHelper"), panel)
            page:SetAllPoints(panel)
            page:Hide()
            pages[entry.key] = page
        end
        panel:SetScript("OnHide", function()
            for _, page in pairs(pages) do page:Hide() end
        end)
        addon.Preferences.Apply(panel, WIDTH, HEIGHT, panel.layoutPrefs)
    end

    function self:Page(key)
        Check(VIEW_KEYS[key], "Unknown Records view")
        return function()
            create()
            return pages[key]
        end
    end
    function self:SetViews(journal, timeline, reconciliation)
        views.journal, views.timeline, views.reconciliation = journal, timeline, reconciliation
    end
    local function show(key, preserveContext)
        Check(ledger, "Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state, ledger.actor)
        if key == "reconciliation" then
            Check(not ledger.practice, "Raid-Helper balances are not used in TEST MODE; exit practice first.")
        end
        create()
        addon.Preferences.Apply(panel, WIDTH, HEIGHT, panel.layoutPrefs)
        Check(views[key], "Records view unavailable")
        if not preserveContext then context = nil end
        for _, page in pairs(pages) do page:Hide() end
        active = key
        updateHeader()
        local viewContext = key == "reconciliation" and nil or context
        views[key]:Show(viewContext)
        pages[key]:Show()
        panel:Show()
        addon.FocusWindow(panel)
    end
    function self:Show(key, nextContext)
        Check(type(key) == "string" and VIEW_KEYS[key], "Unknown Records view")
        if nextContext ~= nil then
            Check(type(nextContext) == "table"
                and (nextContext.runID == nil or type(nextContext.runID) == "string")
                and (nextContext.accountID == nil or type(nextContext.accountID) == "string"),
                "Records filter is invalid")
            context = nextContext
            show(key, true)
        else
            show(key, false)
        end
    end
    function self:Switch(key)
        show(key, true)
    end
    function self:ResetContext()
        context = nil
        if panel then panel:Hide() end
    end
    return self
end

addon.RecordsUI = UI
