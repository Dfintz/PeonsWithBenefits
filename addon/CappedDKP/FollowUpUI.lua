-- SPDX-License-Identifier: Apache-2.0
-- Read-only officer attention, checkup and post-raid summaries.
local _, addon = ...
local UI = {}
local Check = addon.Check
local MAX_ROWS = 12

-- `currentSync` returns the running sync, if any, so attention can name officers on another PwB Loot build.
function UI.New(ledger, status, report, command, form, openHistory, currentSync)
    local self = {}
    local panel, title, summary, rows
    local mode = "attention"

    local function authorized()
        Check(ledger, "Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state, ledger.actor)
    end
    local function safe(callback)
        local ok, reason = pcall(callback)
        if not ok then
            report("Follow-up ERROR: " .. tostring(reason))
            if summary then summary:SetText("ERROR: " .. tostring(reason)) end
        end
        return ok
    end
    local function push(list, label, detail, action)
        list[#list + 1] = {label = label, detail = detail, action = action}
    end
    local function accountCharacter(account)
        local names = {}
        for character, id in pairs(ledger.state.characters or {}) do
            if id == account then names[#names + 1] = character end
        end
        table.sort(names)
        return names[1]
    end
    local function attentionItems()
        local result, s = {}, ledger.state
        local nowOK, now = pcall(addon.Client.Clock)
        local pending = addon.EncounterReview.List(s, nowOK and now or nil, ledger.practice)
        local waiting = 0
        for _, candidate in ipairs(pending) do
            if not addon.EncounterReview.Credited(s, candidate) then waiting = waiting + 1 end
        end
        if waiting > 0 then
            push(result, waiting .. " encounter review(s)", "Attendance is a proposal; confirm the actual attendees.",
                function() command("encounters") end)
        end
        local loot = s.loot
        if loot then
            if loot.stage == "rolling" then
                local remaining = nowOK and math.max(0, loot.deadline - now) or nil
                push(result, "Loot call in progress", remaining and (remaining .. "s remain.")
                    or "Clock unavailable; check the Distribution window.", function() command("distribution") end)
            elseif loot.winner or loot.stage == "ready" or loot.stage == "disenchant" then
                push(result, "Loot handover needs review", "A resolved choice is not an award or proof of trade.",
                    function() command("distribution") end)
            end
        end
        local pendingByAccount = {}
        for _, credit in pairs(s.pendingCredits or {}) do
            if type(credit) == "table" and type(credit.account) == "string" and not credit.settled then
                pendingByAccount[credit.account] = (pendingByAccount[credit.account] or 0) + 1
            end
        end
        local accounts = {}
        for account in pairs(pendingByAccount) do accounts[#accounts + 1] = account end
        table.sort(accounts)
        for _, account in ipairs(accounts) do
            local count = pendingByAccount[account]
            local character = accountCharacter(account)
            push(result, "Pending DKP: " .. account, count .. " held earning(s); settle only after rank verification.",
                character and function() form("settlecredit", {character}) end or nil)
        end
        if s.week and nowOK and now >= s.week.finish then
            push(result, "Weekly reset is due", "Start a new week only after checking the official reset.",
                function() form("week") end)
        elseif s.week and not nowOK then
            push(result, "Reset time unavailable", "Recording that needs the weekly reset stays paused; see Diagnostics.",
                function() command("diagnostics") end)
        end
        if not s.config then
            if addon.Client.IsGuildMaster() == true then
                push(result, "Guild setup is incomplete", "Record the adopted cap and authorized roles.",
                    function() command("raidstart") end)
            else
                push(result, "No guild records on this PC",
                    "Raiders need none. Officers copy them with /cdkp sync follow| and the recorder's full name.", nil)
            end
        end
        local sync = not ledger.practice and currentSync and currentSync()
        if sync then
            local older, newer = sync:Builds()
            if #older > 0 then
                push(result, "Older PwB Loot build: " .. table.concat(older, ", "),
                    "Every officer must update before the next weekly reset.", function() command("sync") end)
            end
            if #newer > 0 then
                push(result, "This PC runs an older PwB Loot build",
                    "Update before the next weekly reset; " .. table.concat(newer, ", ")
                        .. (#newer == 1 and " runs" or " run") .. " a newer one.", function() command("sync") end)
            end
        end
        if #result == 0 then
            push(result, "No pending officer work found", "This check only looks; it records nothing.", nil)
        end
        return result
    end
    local function checkupItems()
        local result, s = {}, ledger.state
        if ledger.practice then
            push(result, "Live roster check is disabled in TEST MODE",
                "Practice data stays fictional; no live guild roster is loaded.", nil)
        else
            local roster = addon.Client.GuildRoster()
            if not roster.fresh or roster.issue then
                push(result, "Guild roster is stale or incomplete",
                    tostring(roster.issue or "Refresh the guild roster, then review it; nothing was added."),
                    function() command("roster") end)
            else
                local missing = 0
                for _, member in ipairs(roster.members) do
                    if not s.characters[member.name] then missing = missing + 1 end
                end
                if missing > 0 then
                    push(result, missing .. " guild member(s) not registered yet",
                        "Review each identity in Guild roster; names are not linked to accounts automatically.",
                        function() command("roster") end)
                end
            end
        end
        if #result == 0 then
            push(result, "Checkup complete", "Every guild member is registered.", nil)
        end
        return result
    end
    local function postRaidSummary()
        local s = ledger.state
        local runID = addon.Overview.LatestRun(s)
        if not runID then return "No recorded raid run yet. Start one from Raid start.", nil end
        local run = s.runs[runID]
        local bosses, awards, cost = 0, 0, 0
        for _, id in pairs(run.bosses or {}) do if id then bosses = bosses + 1 end end
        for _, award in pairs(s.awards or {}) do
            if award.run == runID and not award.reversed and award.mode ~= "disenchant" then
                awards, cost = awards + 1, cost + (award.cost or 0)
            end
        end
        local overview = addon.Overview.Build(ledger, runID)
        local unresolved = 0
        for _, drop in ipairs(overview.drops) do
            if drop.status == "Unassigned" or drop.status == "Resolved - not awarded"
                or drop.status == "rolling" or drop.status == "collect" then unresolved = unresolved + 1 end
        end
        return ("Run %s | %d boss record(s) | %d unreversed award(s), %d DKP | %d unresolved drop(s)")
            :format(runID, bosses, awards, cost, unresolved), runID
    end
    local function itemsFor(modeName)
        if modeName == "attention" then return attentionItems() end
        if modeName == "checkup" then return checkupItems() end
        return {}
    end
    function self:Refresh()
        if not panel or not panel:IsShown() then return end
        safe(function()
            authorized()
            if mode == "postraid" then
                title:SetText("Post-raid summary")
                local text, runID = postRaidSummary()
                summary:SetText(text or "Post-raid summary unavailable.")
                rows[1].label:SetText("How do I continue?")
                rows[1].detail:SetText(runID and "Open the exact recorded run history."
                    or "Start a recorded run before opening a run-specific history.")
                rows[1].button:SetText("Run history")
                rows[1].button:SetEnabled(runID ~= nil)
                rows[1].button.action = runID and function() openHistory({runID = runID}) end or nil
                rows[1].button:Show()
                for index = 2, #rows do rows[index].button:Hide(); rows[index].label:SetText(""); rows[index].detail:SetText("") end
                return
            end
            local items = itemsFor(mode)
            title:SetText(mode == "attention" and "Officer attention" or "Guild checkup")
            summary:SetText((ledger.practice and "TEST MODE | Practice data only. " or "")
                .. (mode == "attention" and "Review these items; no economic action is automatic."
                    or "Optional notes and roster gaps are suggestions, never identity links."))
            for index, row in ipairs(rows) do
                local item = items[index]
                if item then
                    row.label:SetText(item.label)
                    row.detail:SetText(item.detail)
                    row.button:SetText(item.action and "Open" or "Info")
                    row.button.action = item.action
                    row.button:SetEnabled(item.action ~= nil)
                    row.button:Show()
                else
                    row.label:SetText("")
                    row.detail:SetText("")
                    row.button.action = nil
                    row.button:Hide()
                end
            end
        end)
    end
    function self:Show(nextMode)
        Check(nextMode == "attention" or nextMode == "checkup" or nextMode == "postraid",
            "Unknown follow-up view")
        mode = nextMode
        authorized()
        if not panel then
            panel = CreateFrame("Frame", "CappedDKPFollowUp", UIParent, "BackdropTemplate")
            panel:Hide(); panel:SetSize(700, 620); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
            panel:SetScript("OnDragStart", panel.StartMoving); panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
            panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",edgeSize=32})
            addon.MajorWindow(panel)
            addon.Preferences.Attach(panel,"followup",700,620,report)
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPFollowUp" end
            local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
            title = panel:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 25, -25)
            summary = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            summary:SetPoint("TOPLEFT", 25, -58); summary:SetWidth(645); summary:SetJustifyH("LEFT")
            rows = {}
            for index = 1, MAX_ROWS do
                local y = -100 - (index - 1) * 41
                local name = panel:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
                name:SetPoint("TOPLEFT", 28, y); name:SetWidth(470); name:SetJustifyH("LEFT")
                local detail = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
                detail:SetPoint("TOPLEFT", 42, y - 18); detail:SetWidth(470); detail:SetJustifyH("LEFT")
                local actionButton = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
                actionButton:SetSize(110, 24); actionButton:SetPoint("TOPRIGHT", -30, y + 3)
                actionButton:SetScript("OnClick", function()
                    if actionButton.action then safe(actionButton.action) end
                end)
                rows[index] = {label=name, detail=detail, button=actionButton}
            end
            self.panel = panel
        end
        panel:Show(); addon.FocusWindow(panel); self:Refresh()
    end
    return self
end

addon.FollowUpUI = UI
