-- SPDX-License-Identifier: Apache-2.0
-- Original code. Group test screens and control transport: Start (host), the join prompt, the host and member
-- panels, and the steps that move this client into and out of a group test. The live ledger is only ever set
-- aside and restored through Practice (hooks.enter / hooks.exit from UI.lua); popups and sync switch to their
-- own test channels through hooks.popups() and hooks.sync().
local _, addon = ...
local UI = {}
local Check, Read = addon.Check, addon.Client.Read
local GroupTest, Practice = addon.GroupTest, addon.Practice
local PACKET_GAP, QUEUE_LIMIT, LOG_LINES, HOLD = 0.5, 64, 6, 60

local STEPS = {
    marking = "waiting for the host's marker",
    following = "following the host again; waiting for your copy to notice the difference",
    offered = "offered; the host sees Changes offered and presses Record changes",
    done = "finished",
    failed = "stopped; press Re-sync my copy, then try again"
}
-- What to do when a control message could not be sent.
local DROPPED = {
    ginv = "Press Invite group again",
    gend = "Players still in the test can press Leave test",
    gjoin = "Your join did not reach the host: ask them to press Invite group again",
    gno = "The host still shows you as not answered",
    gleave = "The host still lists you as joined",
    gmark = "Changes offered stopped: press Re-sync my copy, then try again",
    gmarked = "The player's Changes offered stops; they can press Re-sync my copy and try again"
}

function UI.New(ledger, status, report, hooks)
    local self = {queue = {}, inbox = GroupTest.NewInbox()}
    local frame = CreateFrame("Frame")
    local assembler = addon.Wire.Assembler(addon.Client.Clock, {perSender = 2, capacity = 8})
    local panel, panelTitle, panelBody, prompt, promptText
    local hostButtons, memberButtons = {}, {}
    local serial, noticed = 0, {}

    local function say(message) report("Group test: " .. message) end
    local function safe(callback)
        local ok, message = pcall(callback)
        if not ok then say(tostring(message)) end
        return ok, message
    end
    local function me() return status.actor end
    -- Nil when addon messages may go out now, or the name of the game's restriction blocking them for now. A
    -- missing or unreadable API raises, as for live popups and sync.
    local function blockedBy()
        Check(type(C_ChatInfo) == "table", "Addon messages are unavailable here")
        for _, name in ipairs({"AreOutgoingAddonChatMessagesRestricted", "InChatMessagingLockdown"}) do
            local values, reason = Read(name, C_ChatInfo[name])
            Check(values, reason)
            Check(type(values[1]) == "boolean", name .. " gave no clear answer")
            if values[1] then return name end
        end
        return nil
    end
    -- Throttle or lockdown result codes, by the client's own names for them.
    local function transient(code)
        local results = type(Enum) == "table" and Enum.SendAddonMessageResult
        if type(results) ~= "table" then return false end
        for name, value in pairs(results) do
            if value == code and type(name) == "string" then
                local lower = name:lower()
                if lower:find("throttl", 1, true) or lower:find("lockdown", 1, true) then return true end
            end
        end
        return false
    end
    local function groupMember(character)
        if character == me() then return true end
        local raid, raidReason = Read("UnitInRaid", UnitInRaid, character)
        if raid and type(raid[1]) == "number" and raid[1] >= 1 and raid[1] <= 40 then return true end
        local party, partyReason = Read("UnitInParty", UnitInParty, character)
        if party and party[1] == true then return true end
        Check(raid and party, raidReason or partyReason)
        return false
    end
    local function groupChannel()
        local raid = Read("IsInRaid", IsInRaid)
        if raid and raid[1] == true then return "RAID" end
        local group = Read("IsInGroup", IsInGroup)
        if group and group[1] == true then return "PARTY" end
        return nil
    end
    -- target false sends to the whole party or raid; anything else is a whisper. Fragment tokens carry the clock
    -- (Wire.Token), so a message sent after a /reload is not dropped as a repeat of one sent before it.
    local function enqueue(target, kind, text)
        serial = serial % 99999 + 1
        local clocked, now = pcall(addon.Client.Clock)
        local packets = addon.Wire.Split(text, addon.Wire.Token("G", serial, clocked and now or 0))
        Check(#self.queue + #packets <= QUEUE_LIMIT, "The group test send queue is full; try again in a moment")
        for _, packet in ipairs(packets) do
            self.queue[#self.queue + 1] = {target = target, kind = kind, serial = serial, message = packet}
        end
    end
    local function whisper(target, kind, fields) enqueue(target, kind, GroupTest.Pack(kind, fields)) end
    local function broadcast(kind, text)
        Check(groupChannel(), "You are not in a party or raid")
        enqueue(false, kind, text)
    end
    local function networked(session)
        return session ~= nil and Practice.Networked(ledger) and ledger.groupTest.id == session.id
    end
    local function requireHost()
        local session = self.session
        Check(session and session.role == "host" and networked(session), "Only the group test host can do this")
        return session
    end
    local function requireMember()
        local session = self.session
        Check(session and session.role == "member" and networked(session), "Join a group test first")
        return session
    end
    local function testSync()
        local sync = hooks.sync and hooks.sync()
        return sync and sync.Test and sync:Test() or nil
    end
    local function latestBoss()
        local run = ledger.state.runs[Practice.GROUP_RUN]
        Check(run, "The group test run is missing")
        local last = 0
        for boss in pairs(run.bosses) do if boss > last then last = boss end end
        return last
    end
    local function itemName(id)
        return addon.Client.ItemName(id) or ("Item #" .. tostring(id))
    end
    local function testBalance(character)
        local account = ledger.state.characters[character]
        local row = account and ledger.state.accounts[account]
        return row and addon.Rules.Balance(row) or nil
    end

    -- Popups and sync for this client's role; a failure leaves the rest of the test usable.
    function self:Connect()
        local session = self.session
        local sync, popups = hooks.sync and hooks.sync(), hooks.popups and hooks.popups()
        local host = session.role == "host"
        local ok, why = pcall(function()
            Check(sync, "Sync is unavailable here")
            sync:EnterTest(host and {host = true} or {source = session.host})
        end)
        if not ok then say("test sync could not start (" .. tostring(why) .. "). Popups and rolls still work.") end
        ok, why = pcall(function()
            Check(popups, "Popups are unavailable here")
            popups:Command(host and "host" or "follow|" .. session.host)
        end)
        if not ok then say("test popups could not start (" .. tostring(why) .. ").") end
    end

    local function showPanel()
        if not panel then
            panel = CreateFrame("Frame", "CappedDKPGroupTest", UIParent, "BackdropTemplate")
            panel:SetSize(460, 520)
            panel:SetPoint("RIGHT", -30, 0)
            panel:SetClampedToScreen(true)
            panel:SetMovable(true)
            panel:EnableMouse(true)
            panel:RegisterForDrag("LeftButton")
            panel:SetScript("OnDragStart", panel.StartMoving)
            panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
            panel:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
            -- Raid night's layer, not the main panel's, so its buttons never draw over this window and a click
            -- brings whichever of the two the host is using to the front.
            addon.SolidWindow(panel, "FULLSCREEN")
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPGroupTest" end
            local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
            close:SetPoint("TOPRIGHT", -5, -5)
            panelTitle = panel:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            panelTitle:SetPoint("TOPLEFT", 24, -22)
            panelTitle:SetWidth(400)
            panelTitle:SetJustifyH("LEFT")
            panelBody = panel:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            panelBody:SetPoint("TOPLEFT", 24, -56)
            panelBody:SetWidth(412)
            panelBody:SetHeight(300)
            panelBody:SetJustifyH("LEFT")
            panelBody:SetJustifyV("TOP")
            panelBody:SetWordWrap(true)
            local function button(list, index, label, callback)
                local control = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
                control:SetSize(200, 26)
                control:SetPoint("BOTTOMLEFT", 24 + ((index - 1) % 2) * 212, 22 + math.floor((index - 1) / 2) * 32)
                control:SetText(label)
                control:SetScript("OnClick", function()
                    safe(callback)
                    self:Refresh()
                end)
                list[#list + 1] = control
                return control
            end
            button(hostButtons, 1, "End test", function() self:Stop() end)
            button(hostButtons, 2, "Raid night", function() if hooks.run then hooks.run("distribution") end end)
            button(hostButtons, 3, "Invite all to popups", function() self:InviteAll() end)
            button(hostButtons, 4, "Invite group again", function() self:InviteAgain() end)
            button(hostButtons, 5, "Open test item", function() self:OpenTestItem() end)
            button(hostButtons, 6, "Open looted item", function() self:OpenLooted() end)
            button(memberButtons, 1, "Leave test", function() self:Stop() end)
            button(memberButtons, 2, "DKP list", function() if hooks.run then hooks.run("standings") end end)
            button(memberButtons, 3, "Re-sync my copy", function() self:Resync() end)
            button(memberButtons, 4, "Try Changes offered", function() self:TryChanges() end)
            local elapsed = 0
            panel:SetScript("OnUpdate", function(_, delta)
                elapsed = elapsed + (delta or 0)
                if elapsed < 1 then return end
                elapsed = 0
                safe(function() self:Refresh() end)
            end)
        end
        panel:Show()
        if type(panel.Raise) == "function" then panel:Raise() end
        self:Refresh()
    end

    local function showPrompt()
        if not prompt then
            prompt = CreateFrame("Frame", "CappedDKPGroupTestInvite", UIParent, "BackdropTemplate")
            prompt:SetSize(470, 220)
            prompt:SetPoint("CENTER", 0, 160)
            prompt:SetClampedToScreen(true)
            prompt:EnableMouse(true)
            prompt:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
            addon.SolidWindow(prompt, "FULLSCREEN_DIALOG")
            local title = prompt:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 24, -22)
            title:SetText("PwB Loot group test")
            promptText = prompt:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            promptText:SetPoint("TOPLEFT", 24, -54)
            promptText:SetWidth(420)
            promptText:SetJustifyH("LEFT")
            promptText:SetJustifyV("TOP")
            promptText:SetWordWrap(true)
            local function button(label, x, callback)
                local control = CreateFrame("Button", nil, prompt, "UIPanelButtonTemplate")
                control:SetSize(150, 28)
                control:SetPoint("BOTTOMLEFT", x, 22)
                control:SetText(label)
                control:SetScript("OnClick", function() safe(callback) end)
                return control
            end
            prompt.join = button("Join", 24, function() self:Join() end)
            prompt.decline = button("No thanks", 186, function() self:Decline() end)
        end
        local pending = self.pending
        if not pending then prompt:Hide(); return end
        local params = pending.invite.params
        promptText:SetText(params.host .. " started a PwB Loot group test (" .. Practice.GROUP_MODES[params.mode]
            .. ") for " .. #params.roster .. " character" .. (#params.roster == 1 and "" or "s") .. ".\n"
            .. "Join to get test loot popups and a test DKP list that updates by itself.\n"
            .. "Your real DKP and sync are set aside until you leave; nothing real changes.")
        prompt:Show()
    end

    function self:Refresh()
        if not (panel and panel:IsShown()) then return end
        local session = self.session
        if not (session and networked(session)) then panel:Hide(); return end
        local host = session.role == "host"
        for _, control in ipairs(hostButtons) do if host then control:Show() else control:Hide() end end
        for _, control in ipairs(memberButtons) do if host then control:Hide() else control:Show() end end
        local lines = {}
        local sync = testSync()
        local syncText = "off"
        if sync then
            local state = sync:Status()
            syncText = state.mode .. ", " .. state.count .. " records"
                .. (state.blocked and (" | PAUSED: " .. state.blocked) or "")
                .. (state.outstanding and (" | catching up from " .. state.outstanding) or "")
        end
        local loot = ledger.state.loot
        local itemLine = "No test item is open."
        if loot then
            itemLine = "Open: " .. itemName(loot.item) .. " - " .. (loot.stage == "collect"
                and (loot.auction and "blind auction, press Open bidding" or "collecting choices")
                or loot.stage == "bidding" and "bidding open" or loot.stage == "rolling" and "roll call"
                or loot.stage == "ready" and "winner decided" or loot.stage)
        end
        if host then
            panelTitle:SetText("GROUP TEST (" .. Practice.GROUP_MODES[session.info.mode] .. ") - you host")
            local joined, declined, waiting = session:Answers()
            lines[#lines + 1] = "Test DKP only. Your real records and sync are set aside until you end the test."
            lines[#lines + 1] = "Joined: " .. (#joined > 0 and table.concat(joined, ", ") or "nobody yet")
            if #declined > 0 then lines[#lines + 1] = "No thanks: " .. table.concat(declined, ", ") end
            if #waiting > 0 then lines[#lines + 1] = "No answer yet: " .. table.concat(waiting, ", ") end
            lines[#lines + 1] = "Test sync: " .. syncText
            lines[#lines + 1] = itemLine
            local log = hooks.rollCapture and hooks.rollCapture:Log() or {}
            lines[#lines + 1] = "Roll check" .. (#log == 0 and ": no roll lines read yet." or " (newest first):")
            for index = #log, math.max(1, #log - LOG_LINES + 1), -1 do
                local entry = log[index]
                lines[#lines + 1] = "  " .. (entry.name and (entry.name .. " rolled " .. tostring(entry.value)
                    .. " (" .. tostring(entry.low) .. "-" .. tostring(entry.high) .. "): ") or "") .. entry.result
            end
        else
            panelTitle:SetText("GROUP TEST - host " .. session.host)
            local balance = testBalance(me())
            lines[#lines + 1] = "Test DKP only. Your real DKP and sync come back when you leave."
            lines[#lines + 1] = "Your test copy: " .. syncText
            if not session.same then
                lines[#lines + 1] = "Your addon builds a different test copy, so it downloads the host's."
            end
            lines[#lines + 1] = "Your test DKP: " .. (balance and tostring(balance) or "not received yet")
            lines[#lines + 1] = itemLine
            local changes = self.changes
            lines[#lines + 1] = "Changes offered: " .. (changes and STEPS[changes.step]
                or "press Try Changes offered to take 10 test DKP from yourself out of sync and offer it to the host")
        end
        panelBody:SetText(table.concat(lines, "\n"))
    end

    -- Host --------------------------------------------------------------------------------------------------

    function self:Start(mode)
        Check(Practice.GROUP_MODES[mode], "Choose Tie test or Clear winner")
        Check(status.canWrite and ledger, "This PC can't record right now (see Diagnostics)")
        Check(not self.session, "End or leave the current group test first")
        Check(not ledger.practice, "Leave test mode first (Exit test), then start a group test")
        Practice.CheckEntry(ledger)
        local host = me()
        local snapshot = addon.Client.GroupRosterSnapshot()
        local roster, seen = {}, {}
        for _, name in ipairs(snapshot.characters or {}) do
            if not seen[name] then seen[name], roster[#roster + 1] = true, name end
        end
        if not seen[host] then roster[#roster + 1] = host end
        local now = addon.Client.Clock()
        local info = {id = now .. "-" .. math.random(1, 1000000000), host = host, mode = mode, start = now,
            roster = roster}
        local candidate = Practice.BuildGroup(info, host, addon.Client.Clock)
        local head = Practice.GroupHead(candidate)
        hooks.enter(candidate)
        self.session, self.changes = GroupTest.Host(candidate.groupTest, head), nil
        self:Connect()
        if #roster > 1 then
            local ok, why = pcall(broadcast, "ginv", GroupTest.Invite(candidate.groupTest, head, 1, now))
            if not ok then say("invite not sent (" .. tostring(why) .. "). Press Invite group again.") end
        end
        say(Practice.GROUP_MODES[mode] .. " started for " .. #roster .. " character" .. (#roster == 1 and "" or "s")
            .. ". Everyone with the addon is asked to join." .. (#roster == 1
                and " You are alone, so only your own popup can be tried." or ""))
        if snapshot.issue then say(snapshot.issue .. "; unreadable members are not in this test.") end
        showPanel()
        return true
    end

    function self:InviteAgain()
        local session = requireHost()
        Check(session.sequence < 1000, "Too many invites for this test; start a new one")
        session.sequence = session.sequence + 1
        broadcast("ginv", GroupTest.Invite(session.info, session.head, session.sequence, addon.Client.Clock()))
        say("invite sent again to everyone in the test who has not answered; players who joined confirm again.")
    end

    -- Popup offers for the host and everyone who joined: Need for gear, Greed for anything else.
    -- A blind auction has no offers: Open bidding sends the bid popup to the whole test group.
    function self:InviteAll()
        local session = requireHost()
        local loot = ledger.state.loot
        Check(loot, "Open a test item first")
        if loot.auction then
            say("blind auction: no invitations needed. Press Open bidding in Raid night; everyone in the test"
                .. " gets the bid popup and can whisper you a bid.")
            return 0
        end
        Check(loot.stage == "collect", "Open a test item first")
        local popups = hooks.popups and hooks.popups()
        Check(popups, "Popups are unavailable here")
        local mode = loot.kind == "nongear" and "greed" or "need"
        local names = {me()}
        for _, row in ipairs(session:Joined()) do names[#names + 1] = row.name end
        local invited, problems = 0, {}
        for _, name in ipairs(names) do
            local id = ledger.state.characters[name]
            if id and not (loot.offers and loot.offers[id]) and not loot.claims[id] then
                local ok, why = pcall(popups.Command, popups, "invite|" .. name .. "|" .. mode .. "|"
                    .. Practice.GROUP_CHECKER .. "|GROUP TEST: invited to try the popup")
                if ok then invited = invited + 1 else problems[#problems + 1] = name .. " (" .. tostring(why) .. ")" end
            end
        end
        say(invited .. " popup" .. (invited == 1 and "" or "s") .. " sent (" .. mode .. ")."
            .. (#problems > 0 and (" Not sent: " .. table.concat(problems, "; ")) or ""))
        return invited
    end

    function self:OpenTestItem()
        requireHost()
        Check(not ledger.state.loot, "Finish or cancel the open test item first")
        local entry = ledger:Execute("drop", {run = Practice.GROUP_RUN, boss = latestBoss(), item = Practice.GROUP_ITEM,
            quantity = 1, evidence = "GROUP TEST: fixed test item"})
        ledger:Execute("opendrop", {id = entry .. "-1", order = "GROUP TEST: fixed test item", kind = "gear",
            method = "master"})
        self:InviteAll()
        if hooks.run then hooks.run("distribution") end
    end

    -- The first item in the open loot window, priced from its item type like a raid-night drop.
    function self:OpenLooted()
        requireHost()
        Check(not ledger.state.loot, "Finish or cancel the open test item first")
        local items = addon.Overview.Capture()
        local entry = ledger:Execute("drops", {run = Practice.GROUP_RUN, boss = latestBoss(), source = "loot-window",
            items = items, evidence = "GROUP TEST: items read from the open loot window"})
        local first = items[1].item
        local gear = addon.Client.ItemIsGear(first) == true
        ledger:Execute("opendrop", {id = entry .. "-1", order = "GROUP TEST: first item in the loot window",
            kind = gear and "gear" or "nongear", method = "master", price = addon.Client.ItemPriceClass(first) or "normal"})
        self:InviteAll()
        local copies = 0
        for _, row in ipairs(items) do copies = copies + row.quantity end
        if copies > 1 then
            say((copies - 1) .. " more looted cop" .. (copies == 2 and "y waits" or "ies wait")
                .. " in Raid night; open them there when this one is done.")
        end
        if hooks.run then hooks.run("distribution") end
    end

    -- A dungeon boss kill credits the next test boss, so everyone present sees their test DKP go up.
    function self:CreditBoss(name)
        requireHost()
        Check(not ledger.state.loot, "a test item is open; no test boss credited")
        local run = ledger.state.runs[Practice.GROUP_RUN]
        local raid = ledger.state.raids[run.raid]
        local nextBoss = latestBoss() + 1
        Check(raid and nextBoss <= raid.count, "every test boss slot is used; start a new test to credit more kills")
        local listed, present = {}, {}
        for _, character in ipairs(ledger.groupTest.roster) do listed[character] = true end
        for _, character in ipairs(addon.Client.GroupRosterSnapshot().characters or {}) do
            if listed[character] then present[#present + 1] = character end
        end
        if #present == 0 then present = addon.Copy(ledger.groupTest.roster) end
        table.sort(present)
        local before = {}
        for _, character in ipairs(present) do before[character] = testBalance(character) or 0 end
        ledger:Execute("boss", {run = Practice.GROUP_RUN, boss = nextBoss, present = present,
            evidence = "GROUP TEST: dungeon kill of " .. name, killed = addon.Client.Clock(),
            checker = Practice.GROUP_CHECKER})
        -- The cap blocks credit above it, so in a Tie test (everyone at 100) a kill changes nobody's DKP.
        local gained, capped = 0, 0
        for _, character in ipairs(present) do
            if (testBalance(character) or 0) > before[character] then gained = gained + 1 else capped = capped + 1 end
        end
        say(name .. " killed: test boss " .. nextBoss .. " credited to " .. #present .. " test player"
            .. (#present == 1 and "" or "s") .. "; " .. gained .. " gained test DKP"
            .. (capped > 0 and (", " .. capped .. " already at the cap gained nothing") or "") .. ".")
    end

    function self:Encounter(...)
        local session = self.session
        if not (session and session.role == "host" and networked(session)) then return end
        local values = {...}
        if type(issecretvalue) ~= "function" then say("boss kill unreadable (no secret-value guard)."); return end
        for index = 1, 5 do
            local ok, secret = pcall(issecretvalue, values[index])
            if not ok or secret then say("boss kill result was hidden by the game; no test boss credited."); return end
        end
        local name, success = values[2], values[5]
        if success ~= 1 and success ~= true then return end
        if type(name) ~= "string" or not name:match("%S") or #name > 80 or name:find("[%c|]") then return end
        safe(function() self:CreditBoss(name) end)
    end

    -- A joined member asks for a small host record, so their out-of-sync change really diverges.
    function self:Mark(sender)
        local session = self.session
        if not session.joined[sender] then return end
        local ok, why = pcall(function()
            Check(not ledger.state.loot, "a test item is open; try again when it is finished")
            ledger:Execute("adjust", {character = Practice.GROUP_CHECKER, amount = -1,
                reason = "GROUP TEST marker so " .. sender .. "'s offered change shows up as Changes offered"})
        end)
        pcall(whisper, sender, "gmarked", {id = session.id, ok = ok, why = not ok and tostring(why):sub(1, 150) or nil})
        if ok then say(sender .. " is trying Changes offered. Their offer arrives next; press Record changes when it does.") end
    end

    -- Member ------------------------------------------------------------------------------------------------

    function self:Invited(sender, invite)
        if not (status.canWrite and ledger) then return end
        local current = self.session
        -- A host runs one test at a time, so a newer test from this client's own host means the old one is over
        -- (the host reloaded, or its end notice was lost).
        if current and current.role == "member" and sender == current.host and invite.id ~= current.id
            and invite.params.start > current.info.start then
            self:Finish(sender .. " started a new group test, so you left their earlier one. Test DKP discarded;"
                .. " your real DKP and sync are back.")
        end
        local decision = GroupTest.Consider(self.inbox, invite, sender, me(), addon.Client.Clock(), self.session)
        if decision == "joined" then
            -- The host invited again, so this client's join may have been lost: confirm it.
            local session = self.session
            if session.role == "member" and sender == session.host then
                pcall(whisper, sender, "gjoin", {id = invite.id, same = session.same})
            end
            return
        end
        if decision == "prompt" and ledger.practice then decision = "busy" end
        if decision == "prompt" then
            self.pending = {invite = invite, from = sender}
            showPrompt()
        elseif (decision == "notlisted" or decision == "busy") and not noticed[invite.id] then
            noticed[invite.id] = true
            local session = self.session
            if decision == "notlisted" then
                say(sender .. " started a group test, but you were not in the group when it started. Ask them to start a new one.")
            elseif session then
                local own = session.role == "host"
                say(sender .. " started a group test. You are in " .. (own and "your own" or (session.host .. "'s"))
                    .. " group test, so it was not shown: " .. (own and "end" or "leave") .. " it, then ask them to invite again.")
            else
                say(sender .. " started a group test. You are in test mode, so it was not shown: leave test mode, then ask them to invite again.")
            end
        end
    end

    function self:Join()
        local pending = self.pending
        Check(pending, "No group test invite is waiting")
        Check(status.canWrite and ledger, "This PC can't record right now (see Diagnostics), so it can't join")
        Check(not ledger.practice, "Leave test mode first, then join")
        Practice.CheckEntry(ledger)
        local invite = pending.invite
        local host = invite.params.host
        Check(groupMember(host), host .. " is no longer in your group")
        local candidate = Practice.BuildGroup(invite.params, me(), addon.Client.Clock)
        local same = Practice.GroupHead(candidate) == invite.head
        if not same then candidate = Practice.EmptyGroup(invite.params, me(), addon.Client.Clock) end
        self.pending = nil
        GroupTest.Answered(self.inbox, invite)
        if prompt then prompt:Hide() end
        hooks.enter(candidate)
        self.session, self.changes = GroupTest.Member(invite, same), nil
        self:Connect()
        pcall(whisper, host, "gjoin", {id = invite.id, same = same})
        say(same and ("you joined " .. host .. "'s test. Your real DKP and sync are set aside until you leave.")
            or ("you joined " .. host .. "'s test. Your addon builds a different test copy, so it downloads theirs"
                .. " (slower). Update to the host's addon version to avoid this."))
        showPanel()
        return true
    end

    function self:Decline()
        local pending = self.pending
        self.pending = nil
        if prompt then prompt:Hide() end
        if not pending then return false end
        GroupTest.Answered(self.inbox, pending.invite)
        pcall(whisper, pending.from, "gno", {id = pending.invite.id})
        return true
    end

    -- Rebuilds this member's copy from the test's start and follows the host again.
    function self:Resync()
        local session = requireMember()
        local candidate = session.same and Practice.BuildGroup(session.info, me(), addon.Client.Clock)
            or Practice.EmptyGroup(session.info, me(), addon.Client.Clock)
        hooks.enter(candidate)
        self:Connect()
        if self.changes and self.changes.step ~= "done" then self.changes = nil end
        say("your test copy was rebuilt and is catching up with " .. session.host .. ".")
        return true
    end

    -- Step 1 of Changes offered: record -10 to your own test DKP while your copy is out of sync, then ask the host
    -- for a marker. Tick finishes the steps: follow again, offer once the fork shows, re-sync after the answer.
    function self:TryChanges()
        local session = requireMember()
        local changes = self.changes
        Check(not changes or changes.step == "done" or changes.step == "failed", "Changes offered is already running")
        local sync = testSync()
        Check(sync and sync.store.mode == "follow" and not sync.blocked,
            "Your test copy must follow the host and be up to date; press Re-sync my copy first")
        Check(not ledger.state.loot, "Wait until no test item is open")
        Check(groupMember(session.host), session.host .. " is no longer in your group")
        sync:Standalone()
        local ok, why = pcall(ledger.Execute, ledger, "adjust", {character = me(), amount = -10,
            reason = "GROUP TEST: recorded while out of sync, to try Changes offered"})
        if not ok then
            pcall(sync.Follow, sync, session.host)
            error(why, 0)
        end
        self.changes = {step = "marking", at = addon.Client.Clock()}
        whisper(session.host, "gmark", {id = session.id})
        say("Changes offered, step 1 of 3: you took 10 test DKP from yourself on your own copy only."
            .. " The host records a small marker so the two copies differ.")
        return true
    end

    function self:Marked(message)
        local changes, sync = self.changes, testSync()
        if not (changes and changes.step == "marking" and sync) then return end
        if not message.ok then
            changes.step = "failed"
            say("the host could not record the marker (" .. tostring(message.why or "no reason")
                .. "). Press Re-sync my copy to drop your change.")
            return
        end
        local ok, why = pcall(sync.Follow, sync, self.session.host)
        if not ok then
            changes.step = "failed"
            say("could not follow the host again: " .. tostring(why))
            return
        end
        changes.step, changes.at = "following", addon.Client.Clock()
        say("step 2 of 3: following the host again. Your copy notices the difference and offers your change.")
    end

    function self:Tick()
        local changes, session = self.changes, self.session
        if not (changes and session and session.role == "member" and networked(session)) then return end
        local sync = testSync()
        if not sync then return end
        local now = addon.Client.Clock()
        if changes.step == "marking" then
            -- The wait for the host's answer starts once the request has left this client.
            for _, packet in ipairs(self.queue) do
                if packet.kind == "gmark" then changes.at = now; break end
            end
        end
        if changes.step == "marking" and now - changes.at > GroupTest.MARK_WAIT then
            changes.step = "failed"
            say("no answer from the host about the marker. Press Re-sync my copy, then try again.")
        elseif changes.step == "following" then
            if sync.blocked and sync.blocked.fork then
                local ok, why = pcall(sync.Propose, sync)
                if ok then
                    changes.step, changes.at = "offered", now
                    say("step 3 of 3: your change was offered. " .. session.host
                        .. " sees Changes offered and presses Record changes.")
                else
                    changes.step = "failed"
                    say("your change could not be offered: " .. tostring(why) .. ". Press Re-sync my copy.")
                end
            elseif now - changes.at > GroupTest.FORK_WAIT then
                changes.step = "failed"
                say("your copy did not notice a difference from the host's. Press Re-sync my copy and try again.")
            end
        elseif changes.step == "offered" then
            local out = sync.proposalOut
            local result = out and out.status
            if result == "applied" or result == "rejected" or result == "refused" then
                changes.step = "done"
                say(result == "applied" and "the host recorded your change as their own record. Re-syncing your copy."
                    or ("the host did not record your change (" .. result .. "). Re-syncing your copy."))
                safe(function() self:Resync() end)
                if self.changes then self.changes.step = "done" end
            end
        end
    end

    -- Both ----------------------------------------------------------------------------------------------------

    -- Hands this client back to its live ledger, popups and sync. Safe to call more than once.
    function self:Finish(message)
        self.session, self.changes = nil, nil
        local sync = hooks.sync and hooks.sync()
        if sync and sync.ExitTest then pcall(sync.ExitTest, sync) end
        if Practice.Networked(ledger) then
            local ok, why = pcall(hooks.exit)
            if not ok then say("leaving the test failed (" .. tostring(why) .. "). Reload to restore live data.") end
        end
        if panel then panel:Hide() end
        say(message)
        return true
    end

    function self:Stop()
        local session = self.session
        Check(session, "No group test is running")
        if session.role == "host" then
            if groupChannel() then pcall(broadcast, "gend", GroupTest.Pack("gend", {id = session.id})) end
            return self:Finish("test ended. Test DKP discarded; your real DKP and sync are back.")
        end
        pcall(whisper, session.host, "gleave", {id = session.id})
        return self:Finish("you left the test. Test DKP discarded; your real DKP and sync are back.")
    end

    -- Characters that joined this host's test, for picking a real second officer.
    function self:Joined()
        local session = self.session
        local list = {}
        if session and session.role == "host" then
            for _, row in ipairs(session:Joined()) do list[#list + 1] = row.name end
        end
        return list
    end

    function self:Active() return self.session ~= nil end

    function self:Receive(sender, message)
        if message.kind == "ginv" then return self:Invited(sender, message) end
        local pending = self.pending
        if message.kind == "gend" and pending and pending.from == sender and pending.invite.id == message.id then
            -- Ended before this client answered: Join would enter a test that is over. The host's next test may
            -- prompt at once.
            self.pending, self.inbox.last[sender] = nil, nil
            if prompt then prompt:Hide() end
            say(sender .. " ended their group test before you answered.")
            return
        end
        local session = self.session
        if not session or session.id ~= message.id then return end
        if session.role == "member" then
            if sender ~= session.host then return end
            if message.kind == "gend" then
                self:Finish(sender .. " ended the test. Test DKP discarded; your real DKP and sync are back.")
            elseif message.kind == "gmarked" then
                self:Marked(message)
            end
            return
        end
        if message.kind == "gmark" then return self:Mark(sender) end
        local line = session:Reply(sender, message)
        if line then say(line); self:Refresh() end
    end

    function self:Command(command)
        local action = command:match("^grouptest|?(.*)$")
        if not action then return false end
        if action == "" then
            if self.session then showPanel()
            elseif self.pending then showPrompt()
            else say("start one from Practice (Test mode), or wait for a host's invite.") end
        elseif action == "tie" or action == "clear" then self:Start(action)
        elseif action == "join" then self:Join()
        elseif action == "decline" then self:Decline()
        elseif action == "leave" or action == "end" then self:Stop()
        elseif action == "resync" then self:Resync()
        elseif action == "changes" then self:TryChanges()
        elseif action == "testitem" then self:OpenTestItem()
        elseif action == "loot" then self:OpenLooted()
        elseif action == "invite" then self:InviteAll()
        elseif action == "again" then self:InviteAgain()
        else Check(false, "Unknown group test command; use grouptest|tie, clear, join, leave, end or resync") end
        return true
    end

    local secretNoticed = false
    frame:SetScript("OnEvent", function(_, event, prefix, message, channel, sender)
        -- Other addons' messages arrive here too: ignore them before anything else, without a word.
        if event ~= "CHAT_MSG_ADDON" or type(issecretvalue) ~= "function" then return end
        local readable, hidden = pcall(issecretvalue, prefix)
        if not readable or hidden or prefix ~= GroupTest.PREFIX then return end
        safe(function()
            for index = 2, 4 do
                local ok, secret = pcall(issecretvalue, (select(index, prefix, message, channel, sender)))
                if not ok or secret then
                    if not secretNoticed then
                        secretNoticed = true
                        say("a group test message was hidden by the game and ignored.")
                    end
                    return
                end
            end
            Check(channel == "WHISPER" or channel == "PARTY" or channel == "RAID" or channel == "INSTANCE_CHAT",
                "message on an unexpected channel ignored")
            Check(type(sender) == "string" and #sender <= 120 and not sender:find("[%c|]"), "malformed sender ignored")
            Check(type(message) == "string", "malformed message ignored")
            local who = addon.Client.SenderName(sender) or sender
            if who == me() or not groupMember(sender) then return end
            local text = assembler:Feed(who, message)
            if not text then return end
            local read = GroupTest.Read(text)
            if read then self:Receive(who, read) end
        end)
    end)

    local elapsed = 0
    local listening, unavailable = false, false
    -- Listens for invites except in offline practice, which neither receives nor sends anything.
    local function listen(wanted)
        if wanted == listening or (wanted and unavailable) then return end
        if not wanted then
            pcall(frame.UnregisterEvent, frame, "CHAT_MSG_ADDON")
            listening = false
            return
        end
        listening = pcall(function()
            Check(ledger and status.canWrite, "This client cannot record")
            Check(type(C_ChatInfo) == "table" and type(C_ChatInfo.RegisterAddonMessagePrefix) == "function",
                "Addon messages are unavailable")
            local registered, reason = Read("RegisterAddonMessagePrefix", C_ChatInfo.RegisterAddonMessagePrefix,
                GroupTest.PREFIX)
            Check(registered and (registered[1] == 0 or registered[1] == 1), reason or "prefix not registered")
            Check(addon.SafeRegisterEvent(frame, "CHAT_MSG_ADDON", "group test invites"), "event unavailable")
        end)
        unavailable = not listening
    end
    function self:Context() listen(not Practice.Offline(ledger)) end
    function self:Listening() return listening end

    -- Sends the next queued packet. While the game blocks addon messages for now (a restriction, chat lockdown or
    -- throttle), the packet waits at the front for up to HOLD seconds; after that, or on any other failure, its
    -- whole message is dropped with a note saying what to do.
    local holding = false
    local function sendNext()
        local packet = self.queue[1]
        if not packet then return end
        local clockOK, now = pcall(addon.Client.Clock)
        if clockOK and not packet.first then packet.first = now end
        local function wait(why)
            if not (clockOK and packet.first and now - packet.first < HOLD) then return false end
            if not holding then
                holding = true
                say("the game is blocking addon messages for now (" .. why .. "); group test messages wait up to a minute.")
            end
            return true
        end
        local ok, result = pcall(function()
            local blocked = blockedBy()
            if blocked then
                if wait(blocked) then return "wait" end
                error("the game blocked addon messages for a minute (" .. blocked .. ")", 0)
            end
            local channel = "WHISPER"
            if packet.target then
                Check(groupMember(packet.target), packet.target .. " left the group")
            else
                channel = groupChannel()
                Check(channel, "you left the group")
            end
            local values, reason = Read("SendAddonMessage", C_ChatInfo.SendAddonMessage, GroupTest.PREFIX,
                packet.message, channel, packet.target or nil)
            Check(values, reason)
            if values[1] ~= 0 and transient(values[1]) and wait("code " .. tostring(values[1])) then return "wait" end
            Check(values[1] == 0, "the game did not send it (code " .. tostring(values[1]) .. ")")
        end)
        if ok and result == "wait" then return end
        holding = false
        if ok then table.remove(self.queue, 1); return end
        local index = 1
        while index <= #self.queue do
            if self.queue[index].serial == packet.serial then table.remove(self.queue, index) else index = index + 1 end
        end
        if packet.kind == "gmark" and self.changes and self.changes.step == "marking" then self.changes.step = "failed" end
        say("message not sent: " .. tostring(result) .. ". " .. (DROPPED[packet.kind] or "Try again") .. ".")
    end

    frame:SetScript("OnUpdate", function(_, delta)
        local offline = Practice.Offline(ledger)
        listen(not offline)
        if offline then return end
        elapsed = elapsed + (delta or 0)
        if elapsed < PACKET_GAP then return end
        elapsed = 0
        if self.changes then safe(function() self:Tick() end) end
        safe(sendNext)
    end)

    -- Every client listens for invites; nothing is sent until someone starts or joins a test.
    self:Context()
    return self
end

addon.GroupTestUI = UI
