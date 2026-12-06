-- SPDX-License-Identifier: Apache-2.0
-- Original code. Bounded addon-message transport and status/command surface for verified ledger sync.
-- Server-reported sender names are not cryptographic signatures; GitHub remains the authority.
-- During a group test a second, unsaved Sync instance runs on TEST_PREFIX; the saved live one stays paused.
local _, addon = ...
local Network = {}
local Check, Read = addon.Check, addon.Client.Read
local PREFIX, TEST_PREFIX, LEGACY, MAX_QUEUE = "CDKPS2", "CDKPS2T", "CDKPS1", 256

local function safe(callback, report)
    local ok, result = pcall(callback)
    if not ok then report("Sync ERROR: " .. tostring(result)) end
    return ok, result
end

local function trim(value)
    return (value:match("^%s*(.-)%s*$"))
end

local function fields(text)
    local result = {}
    for value in (text .. "|"):gmatch("(.-)|") do result[#result + 1] = trim(value) end
    return result
end

local function remoteApprovalLine(status)
    local audit = status.auditSince and ("; receipts checked after event " .. status.auditSince)
        or "; approvals are checked once this PC matches the recorder"
    if status.enforce then return "required for every record that names a second officer" .. audit end
    if status.practice then return "not used in practice mode" end
    if status.mode == "standalone" then return "not used while sync is off" end
    return "requested by the hosting writer" .. audit
end

function Network.New(ledger, client, report)
    Check(ledger and client and client.actor, "Sync needs readable DKP records and your character name")
    local self = {queue = {}, enabled = false, serial = 0, elapsed = 0, lastTick = 0}
    local frame = CreateFrame("Frame")
    self.frame = frame
    local window, body, takeoverOpen

    local function secret(value, label)
        Check(type(issecretvalue) == "function", "Sync can't run safely here; copy the records file instead")
        local ok, hidden = pcall(issecretvalue, value)
        Check(ok and hidden ~= true, (label or "Sync value") .. " is secret or unreadable")
    end

    local function unlocked()
        Check(type(C_ChatInfo) == "table", "Addon messages are unavailable; copy the records file instead")
        for _, name in ipairs({"AreOutgoingAddonChatMessagesRestricted", "InChatMessagingLockdown"}) do
            local values, reason = Read(name, C_ChatInfo[name])
            Check(values, reason)
            Check(values[1] == false, "Messaging restricted or unknown (" .. name .. "); use manual ledger transfer")
        end
    end

    local function inGroup(character)
        if character == client.actor then return true end
        local raid = Read("UnitInRaid", UnitInRaid, character)
        if raid and type(raid[1]) == "number" and raid[1] >= 1 and raid[1] <= 40 then return true end
        local party = Read("UnitInParty", UnitInParty, character)
        if party and party[1] == true then return true end
        Check(raid and party, "The group can't be read; copy the records file instead")
        return false
    end

    local function queue(target, text, kind)
        Check(self.enabled, "Ledger sync transport is not enabled")
        Check(type(target) == "string" and #target <= 64 and not target:find("[%c|]"),
            "Sync recipient must be an exact character name")
        unlocked()
        Check(inGroup(target), target .. " is not in your current group")
        self.serial = self.serial + 1
        -- The clock part keeps tokens sent after a /reload from repeating earlier ones (see Wire.Token).
        local clocked, now = pcall(addon.Client.Clock)
        local token = addon.Wire.Token("", self.serial, clocked and now or 0)
        local ok, packets = pcall(addon.Wire.Split, text, token)
        Check(ok, tostring(packets))
        Check(#self.queue + #packets <= MAX_QUEUE, "Sync send queue is full; wait for it to drain, then retry")
        -- Small control messages go ahead of long transfers, in their own order, so a takeover's questions and
        -- answers are not stuck behind a journal batch. Fragments of different messages may interleave safely.
        local urgent = kind == "query" or kind == "status" or kind == "tip"
        local at = #self.queue + 1
        if urgent then
            at = 1
            while self.queue[at] and self.queue[at].urgent do at = at + 1 end
        end
        for offset, packet in ipairs(packets) do
            table.insert(self.queue, at + offset - 1, {target = target, message = packet, token = token, urgent = urgent,
                guildKey=ledger.guildKey,kind=kind})
        end
        return true
    end

    local function milliseconds()
        if type(debugprofilestop) == "function" then return debugprofilestop() end
        if type(os) == "table" and type(os.clock) == "function" then return os.clock() * 1000 end
    end

    local legacyNext=0
    local function updateQuery(target)
        local sync=self.sync
        if not self.enabled or self.test or ledger.practice or ledger.guildLock or not sync:HasSeed()
            or ledger.guildKey~=addon.Client.GuildKey() or not sync:Authority(target) or sync.member(target)~=true
            or not inGroup(target) then return end
        local now=addon.Client.Clock()
        if now<legacyNext then return end
        legacyNext=now+10
        unlocked()
        Read("SendAddonMessage",C_ChatInfo.SendAddonMessage,LEGACY,
            addon.Wire.Pack("query",{r=addon.Sync.RULES,gk=ledger.guildKey}),"WHISPER",target)
    end

    local function makeSync(store, practice, rehearsal, label)
        return addon.Sync.New({
            ledger = ledger, store = store, self = client.actor,
            send = queue, clock = addon.Client.Clock, now = milliseconds,
            online = function(character)
                if not inGroup(character) then return false end
                return true
            end,
            connected = function(character) return addon.Client.GroupConnected(character) end,
            members = function() return (addon.Client.GroupCharacters()) end,
            report = function(level, text)
                local prefix = level == "error" and "Sync error: " or level == "warn" and "Sync warning: " or "Sync: "
                report((label or "") .. prefix .. tostring(text))
            end,
            practice = practice, rehearsal = rehearsal,
            member = not rehearsal and addon.Client.GuildMember or nil,
            version = client.version, budget = 5, compatibilityProbe=updateQuery
        })
    end
    -- The saved instance; self.sync is whichever one the transport and commands currently serve.
    self.live = makeSync(CappedDKP_Sync, function() return ledger.practice ~= nil end)
    self.sync = self.live
    CappedDKP_Sync = self.live.store
    local function activePrefix() return self.test and TEST_PREFIX or PREFIX end

    local function render()
        if not body then return end
        local status, sync = self.sync:Status(), self.sync
        if takeoverOpen then
            if status.mode == "follow" then takeoverOpen:Show() else takeoverOpen:Hide() end
        end
        local lines = {
            "Mode: " .. status.mode .. (status.source and " | followed source: " .. status.source or ""),
            "Writer: " .. (status.writer or "not recorded; leader starts, then hands to one Loot Master"),
            "Journal: " .. status.count .. " events | " .. (status.ready and status.head or
                ("hashing " .. status.computed .. "/" .. status.count)),
            "Network: " .. (self.enabled and "on" or "off; no messages sent (/cdkp sync on turns it back on)"),
            "Remote approval: " .. remoteApprovalLine(status),
            "Open approval requests: " .. sync:PendingApprovals(),
            "Incoming approval requests: " .. #sync:Approvals().incoming,
            "Transfer queue: " .. #self.queue .. " packets"
        }
        if self.test then
            table.insert(lines, 1, "GROUP TEST copy on its own test channel; your saved sync is paused until the test ends.")
        end
        if status.blocked then lines[#lines + 1] = "PAUSED: " .. status.blocked end
        if sync.store.missingSeed and status.count==0 then
            lines[#lines+1]="Missing officer journal: restore the reviewed copy; this PC cannot start another guild ledger."
        end
        local older, newer = sync:Builds()
        if #older > 0 then
            lines[#lines + 1] = "Older PwB Loot build: " .. table.concat(older, ", ")
                .. " (update the addon; private journal exchange refused)"
        end
        if #newer > 0 then
            lines[#lines + 1] = "This PC runs an older PwB Loot build than " .. table.concat(newer, ", ")
                .. "; update the addon; private journal exchange refused"
        end
        if status.outstanding then lines[#lines + 1] = "Pulling from: " .. status.outstanding end
        if status.offer then lines[#lines + 1] = "Handover awaiting " .. status.offer.to .. " at event " .. status.offer.n end
        if status.incomingOffer then
            lines[#lines + 1] = "Handover offered by " .. status.incomingOffer.from .. " at event " .. status.incomingOffer.n
                .. (status.incomingOffer.accepted and " (accepted)" or " (not accepted)")
        end
        local peerNames = {}
        for name in pairs(status.peers) do peerNames[#peerNames + 1] = name end
        table.sort(peerNames)
        for _, name in ipairs(peerNames) do
            local peer = status.peers[name]
            lines[#lines + 1] = name .. ": " .. (peer.role or "unknown") .. ", "
                .. (peer.relation or "uncompared") .. (peer.b and (", paused: " .. peer.b) or "")
        end
        local approvals = sync:Approvals()
        for _, request in ipairs(approvals.incoming) do
            lines[#lines + 1] = "Approval " .. request.id .. " from " .. request.from .. ": "
                .. request.status .. " - " .. request.summary
        end
        for _, request in ipairs(approvals.requests) do
            if request.status == "waiting" or request.status == "approved" then
                lines[#lines + 1] = "Your " .. request.kind .. " request " .. request.id .. ": " .. request.status
            end
        end
        local offers = sync:Proposals()
        for _, offer in ipairs(offers.incoming) do
            lines[#lines + 1] = "Offer " .. offer.id .. " from " .. offer.from .. ": " .. offer.status
                .. " - " .. #offer.items .. " change" .. (#offer.items == 1 and "" or "s")
                .. (offer.overlap and " (same account changed here)" or "")
        end
        if offers.outgoing then
            lines[#lines + 1] = "Your offer " .. offers.outgoing.id .. " to " .. offers.outgoing.target .. ": "
                .. offers.outgoing.status
        end
        if status.failure then lines[#lines + 1] = "CHAIN ERROR: " .. status.failure end
        body:SetText(table.concat(lines, "\n"))
    end

    local prompt, promptBody, promptChild, promptScroll, promptNote, promptApprove
    local prompted = {}

    local function nextPending()
        local first, count = nil, 0
        for _, request in ipairs(self.sync:Approvals().incoming) do
            if request.status == "pending" then
                first = first or request
                count = count + 1
            end
        end
        return first, count
    end

    local function renderPrompt()
        if not (prompt and prompt:IsShown()) then return end
        local request, count = nextPending()
        if not request then
            prompt:Hide()
            return
        end
        if prompt.requestId ~= request.id then
            promptNote:SetText("")
            promptScroll:SetVerticalScroll(0)
        end
        prompt.requestId = request.id
        local minutes = math.max(1, math.ceil((request.e - self.sync.clock()) / 60))
        local waiting = self.sync:ApprovalWait(request)
        promptApprove:SetEnabled(not waiting)
        -- Once this replica is at the writer's position its open item is the one being awarded.
        local loot = not waiting and request.k == "award" and ledger.state.loot
        local value = request.from .. " asks you to approve:\n" .. request.summary
            .. (loot and loot.major and "\nMarked a major upgrade when opened: Need may go down to -200." or "")
            .. "\nExpires in about " .. minutes .. " min."
            .. (waiting and ("\n" .. waiting .. "... Approve unlocks when this is done.") or "")
            .. (count > 1 and ("\n" .. (count - 1) .. " more waiting.") or "")
        promptBody:SetText(value)
        promptChild:SetHeight(addon.Overview.TextHeight(value, 48, 19, 260))
    end

    local function answer(approve)
        local request
        for _, item in ipairs(self.sync:Approvals().incoming) do
            if item.id == prompt.requestId and item.status == "pending" then request = item end
        end
        if not request then return renderPrompt() end
        local ok, err = pcall(function()
            if approve then
                self:Enable()
                return self.sync:Approve(request.id)
            end
            pcall(self.Enable, self)
            return self.sync:Reject(request.id)
        end)
        if not ok then
            promptNote:SetText("Not sent: " .. tostring(err))
            return
        end
        promptNote:SetText("")
        report((approve and "Approved " or "Rejected ") .. request.summary .. " for " .. request.from .. ".")
        renderPrompt()
    end

    local function showPrompt()
        if not prompt then
            prompt = CreateFrame("Frame", "CappedDKPApprovalPrompt", UIParent, "BackdropTemplate")
            prompt:SetSize(460, 410)
            prompt:SetPoint("CENTER", 0, 120)
            prompt:SetFrameStrata("FULLSCREEN_DIALOG")
            prompt:SetClampedToScreen(true)
            prompt:EnableMouse(true)
            prompt:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32
            })
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPApprovalPrompt" end
            local title = prompt:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 24, -22)
            title:SetText("Approval needed")
            promptScroll = CreateFrame("ScrollFrame", nil, prompt, "UIPanelScrollFrameTemplate")
            promptScroll:SetPoint("TOPLEFT", 26, -54)
            promptScroll:SetSize(410, 260)
            promptChild = CreateFrame("Frame", nil, promptScroll)
            promptChild:SetSize(390, 260)
            promptScroll:SetScrollChild(promptChild)
            promptBody = promptChild:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            promptBody:SetPoint("TOPLEFT", 0, 0)
            promptBody:SetWidth(390)
            promptBody:SetJustifyH("LEFT")
            promptBody:SetJustifyV("TOP")
            promptBody:SetWordWrap(true)
            promptNote = prompt:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
            promptNote:SetPoint("BOTTOMLEFT", 26, 58)
            promptNote:SetWidth(410)
            promptNote:SetJustifyH("LEFT")
            promptNote:SetWordWrap(true)
            prompt.reviewBody, prompt.reviewScroll, prompt.reviewNote = promptBody, promptScroll, promptNote
            local function control(label, x, width, callback)
                local widget = CreateFrame("Button", nil, prompt, "UIPanelButtonTemplate")
                widget:SetSize(width, 28)
                widget:SetPoint("BOTTOMLEFT", x, 20)
                widget:SetText(label)
                widget:SetScript("OnClick", callback)
                return widget
            end
            promptApprove = control("Approve", 24, 150, function() answer(true) end)
            control("Reject", 184, 110, function() answer(false) end)
            control("Later", 304, 110, function() prompt:Hide() end)
        end
        prompt:Show()
        renderPrompt()
    end

    -- Each new pending request opens the prompt once; Later keeps it quiet and /cdkp sync approvals reopens it.
    local function announce()
        local seen, fresh = {}, false
        for _, request in ipairs(self.sync:Approvals().incoming) do
            if request.status == "pending" then
                seen[request.id] = true
                if not prompted[request.id] then fresh, prompted[request.id] = true, true end
            end
        end
        for id in pairs(prompted) do
            if not seen[id] then prompted[id] = nil end
        end
        if fresh then showPrompt() else renderPrompt() end
    end

    local proposalPrompt, proposalBody, proposalNote, proposalCaption, proposalScroll, proposalChild, proposalList
    local proposed = {}
    -- Fixed prompt geometry: the summary and risk warning stay above an internally scrolled change list,
    -- so no amount of pending changes can push text under the action buttons.
    local PROPOSAL_LIST_HEIGHT = 128

    local function nextProposal()
        local first, count = nil, 0
        for _, proposal in ipairs(self.sync:Proposals().incoming) do
            if proposal.status == "pending" then
                first = first or proposal
                count = count + 1
            end
        end
        return first, count
    end

    local function proposalLines(proposal)
        local lines = {}
        for index, item in ipairs(proposal.items) do
            if item.status == "pending" then lines[#lines + 1] = proposal.lines[index] end
        end
        return lines
    end

    local function renderProposal()
        if not (proposalPrompt and proposalPrompt:IsShown()) then return end
        local proposal, count = nextProposal()
        if not proposal then
            proposalPrompt:Hide()
            return
        end
        if proposalPrompt.proposalId ~= proposal.id then
            proposalNote:SetText("")
            proposalScroll:SetVerticalScroll(0)
        end
        proposalPrompt.proposalId = proposal.id
        local lines = proposalLines(proposal)
        local text = {proposal.from .. " recorded " .. #lines .. " change" .. (#lines == 1 and "" or "s")
            .. " while their copy was out of sync with yours."}
        if proposal.overlap then
            text[#text + 1] = "|cffff8000You changed the same account since then. Check it before recording.|r"
        end
        local minutes = math.max(1, math.ceil((proposal.expires - self.sync.clock()) / 60))
        text[#text + 1] = "Recording adds them as new entries in your records. Expires in about " .. minutes .. " min."
            .. (count > 1 and (" " .. (count - 1) .. " more waiting.") or "")
        proposalBody:SetText(table.concat(text, "\n"))
        local listed = {}
        for index, line in ipairs(lines) do listed[index] = "- " .. line end
        local value = table.concat(listed, "\n")
        proposalList:SetText(value)
        local height = addon.Overview.TextHeight(value, 48, 19, PROPOSAL_LIST_HEIGHT)
        proposalChild:SetHeight(height)
        proposalCaption:SetText("All " .. #lines .. " change" .. (#lines == 1 and "" or "s")
            .. (height > PROPOSAL_LIST_HEIGHT and " - scroll the list to review every one:" or ":"))
    end

    local function decide(apply)
        local proposal
        for _, item in ipairs(self.sync:Proposals().incoming) do
            if item.id == proposalPrompt.proposalId and item.status == "pending" then proposal = item end
        end
        if not proposal then return renderProposal() end
        pcall(self.Enable, self)
        local ok, err = pcall(function()
            if apply then return self.sync:ApplyProposal(proposal.id) end
            return self.sync:DismissProposal(proposal.id)
        end)
        if not ok then
            proposalNote:SetText((apply and "Not recorded: " or "Not dismissed: ") .. tostring(err))
            return
        end
        proposalNote:SetText("")
        report((apply and "Recorded the changes offered by " or "Dismissed the changes offered by ") .. proposal.from .. ".")
        renderProposal()
    end

    local function showProposal()
        if not proposalPrompt then
            proposalPrompt = CreateFrame("Frame", "CappedDKPProposalPrompt", UIParent, "BackdropTemplate")
            proposalPrompt:SetSize(480, 380)
            proposalPrompt:SetPoint("CENTER", 0, -60)
            proposalPrompt:SetFrameStrata("FULLSCREEN_DIALOG")
            proposalPrompt:SetClampedToScreen(true)
            proposalPrompt:EnableMouse(true)
            proposalPrompt:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32
            })
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPProposalPrompt" end
            local title = proposalPrompt:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 24, -22)
            title:SetText("Changes to review")
            proposalBody = proposalPrompt:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            proposalBody:SetPoint("TOPLEFT", 26, -50)
            proposalBody:SetSize(430, 84)
            proposalBody:SetJustifyH("LEFT")
            proposalBody:SetJustifyV("TOP")
            proposalBody:SetWordWrap(true)
            proposalNote = proposalPrompt:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
            proposalNote:SetPoint("TOPLEFT", 26, -292)
            proposalNote:SetSize(430, 36)
            proposalNote:SetJustifyH("LEFT")
            proposalNote:SetJustifyV("TOP")
            proposalNote:SetWordWrap(true)
            proposalCaption = proposalPrompt:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
            proposalCaption:SetPoint("TOPLEFT", 26, -140)
            proposalCaption:SetWidth(430)
            proposalCaption:SetJustifyH("LEFT")
            proposalScroll = CreateFrame("ScrollFrame", nil, proposalPrompt, "UIPanelScrollFrameTemplate")
            proposalScroll:SetPoint("TOPLEFT", 26, -158)
            proposalScroll:SetSize(410, PROPOSAL_LIST_HEIGHT)
            proposalChild = CreateFrame("Frame", nil, proposalScroll)
            proposalChild:SetSize(390, PROPOSAL_LIST_HEIGHT)
            proposalScroll:SetScrollChild(proposalChild)
            proposalList = proposalChild:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            proposalList:SetPoint("TOPLEFT", 0, 0)
            proposalList:SetWidth(390)
            proposalList:SetJustifyH("LEFT")
            proposalList:SetJustifyV("TOP")
            proposalList:SetWordWrap(true)
            proposalPrompt.changeList, proposalPrompt.changeScroll = proposalList, proposalScroll
            local function control(label, x, width, callback)
                local widget = CreateFrame("Button", nil, proposalPrompt, "UIPanelButtonTemplate")
                widget:SetSize(width, 28)
                widget:SetPoint("BOTTOMLEFT", x, 20)
                widget:SetText(label)
                widget:SetScript("OnClick", callback)
                return widget
            end
            control("Record changes", 24, 150, function() decide(true) end)
            control("Dismiss", 184, 110, function() decide(false) end)
            control("Later", 304, 110, function() proposalPrompt:Hide() end)
        end
        proposalPrompt:Show()
        renderProposal()
    end

    -- Each new offer opens the prompt once; Later keeps it quiet and /cdkp sync proposals reopens it.
    local function announceProposals()
        local seen, fresh = {}, false
        for _, proposal in ipairs(self.sync:Proposals().incoming) do
            if proposal.status == "pending" then
                seen[proposal.id] = true
                if not proposed[proposal.id] then fresh, proposed[proposal.id] = true, true end
            end
        end
        for id in pairs(proposed) do
            if not seen[id] then proposed[id] = nil end
        end
        if fresh then showProposal() else renderProposal() end
    end

    local function show()
        if not window then
            window = CreateFrame("Frame", "CappedDKPSyncStatus", UIParent, "BackdropTemplate")
            window:SetSize(610, 470)
            window:SetPoint("CENTER")
            window:SetFrameStrata("FULLSCREEN_DIALOG")
            window:SetClampedToScreen(true)
            window:EnableMouse(true)
            window:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32
            })
            addon.MajorWindow(window)
            addon.Preferences.Attach(window,"sync",610,470,report)
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPSyncStatus" end
            local close = CreateFrame("Button", nil, window, "UIPanelCloseButton")
            close:SetPoint("TOPRIGHT", -5, -5)
            -- Followers only: the way to carry on recording when the recorder dropped.
            takeoverOpen = CreateFrame("Button", nil, window, "UIPanelButtonTemplate")
            takeoverOpen:SetSize(180, 24)
            takeoverOpen:SetPoint("TOPRIGHT", -40, -20)
            takeoverOpen:SetText("Take over recording")
            takeoverOpen:SetScript("OnClick", function() self:ShowTakeover() end)
            takeoverOpen:Hide()
            local title = window:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 24, -24)
            title:SetText("Ledger sync and authority")
            body = window:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            body:SetPoint("TOPLEFT", 26, -62)
            body:SetWidth(555)
            body:SetJustifyH("LEFT")
            body:SetJustifyV("TOP")
            body:SetWordWrap(true)
            addon.Spaced(body)
            local note = window:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            note:SetPoint("BOTTOMLEFT", 26, 28)
            note:SetWidth(555)
            note:SetJustifyH("LEFT")
            note:SetWordWrap(true)
            note:SetText("Commands: /cdkp sync help. Awards and shared rules are never merged; a forked Loot Master can "
                .. "offer simple account changes with /cdkp sync propose. GitHub stays the official record; "
                .. "game-reported names are not cryptographic proof.")
        end
        render()
        addon.FocusWindow(window)
    end

    local takeover, takeoverBody, takeoverStatus, takeoverButton
    local function renderTakeover()
        if not (takeover and takeover:IsShown()) then return end
        local sync = self.sync
        local names = table.concat(sync:RecorderCharacters(), ", ")
        local blocker, step = sync:TakeoverBlocker()
        if step == "ask" then
            local asked, why = pcall(function() self:Enable(); sync:AskCopies() end)
            if asked then blocker, step = sync:TakeoverBlocker()
            else blocker, step = "Can't ask the other copies: " .. tostring(why), nil end
        end
        takeoverBody:SetText("Recorder: " .. (names ~= "" and names or "unknown") .. "\n\n"
            .. "Take over only if they left the group or disconnected and won't be back soon. This PC then records "
            .. "the rest of the night. Anything they saved but never sent to this copy is lost and has to be entered again.\n\n"
            .. "This PC first asks the other copies in your group. If two backups try at the same time, the first by "
            .. "name takes over; the other switches to them by itself.")
        takeoverStatus:SetText(blocker and ((step == "wait" and "" or "Not yet: ") .. blocker)
            or "Ready: no newer copy and no other recorder found.")
        takeoverButton:SetEnabled(blocker == nil)
    end

    local function showTakeover()
        if not takeover then
            takeover = CreateFrame("Frame", "CappedDKPTakeoverPrompt", UIParent, "BackdropTemplate")
            takeover:SetSize(540, 330)
            takeover:SetPoint("CENTER", 0, 80)
            takeover:SetFrameStrata("FULLSCREEN_DIALOG")
            takeover:SetClampedToScreen(true)
            takeover:EnableMouse(true)
            takeover:SetBackdrop({
                bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32
            })
            addon.SolidWindow(takeover, "FULLSCREEN_DIALOG")
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPTakeoverPrompt" end
            local title = takeover:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            title:SetPoint("TOPLEFT", 24, -22)
            title:SetText("Take over recording")
            takeoverBody = takeover:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            takeoverBody:SetPoint("TOPLEFT", 26, -54)
            takeoverBody:SetWidth(488)
            takeoverBody:SetJustifyH("LEFT")
            takeoverBody:SetJustifyV("TOP")
            takeoverBody:SetWordWrap(true)
            takeoverStatus = takeover:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
            takeoverStatus:SetPoint("BOTTOMLEFT", 26, 60)
            takeoverStatus:SetWidth(488)
            takeoverStatus:SetJustifyH("LEFT")
            takeoverStatus:SetWordWrap(true)
            local function control(label, x, width, callback)
                local widget = CreateFrame("Button", nil, takeover, "UIPanelButtonTemplate")
                widget:SetSize(width, 28)
                widget:SetPoint("BOTTOMLEFT", x, 20)
                widget:SetText(label)
                widget:SetScript("OnClick", callback)
                return widget
            end
            takeoverButton = control("Take over", 24, 160, function()
                local ok = safe(function()
                    self:Enable()
                    local names = table.concat(self.sync:RecorderCharacters(), ", ")
                    self.sync:Takeover("Recorder " .. (names ~= "" and names or "unknown") .. " left or disconnected")
                end, report)
                if ok then takeover:Hide() else renderTakeover() end
            end)
            control("Cancel", 194, 110, function() takeover:Hide() end)
        end
        takeover:Show()
        renderTakeover()
    end
    function self:ShowTakeover() showTakeover() end

    function self:Enable()
        Check(not ledger.practice or self.test ~= nil, "TEST MODE: sync communication is disabled")
        if self.enabled then return true end
        unlocked()
        secret(activePrefix(), "Addon prefix")
        Check(type(C_ChatInfo.SendAddonMessage) == "function", "SendAddonMessage is unavailable")
        local registered, reason = Read("RegisterAddonMessagePrefix",
            C_ChatInfo.RegisterAddonMessagePrefix, activePrefix())
        Check(registered, reason)
        Check(registered[1] == 0 or registered[1] == 1, "Could not register the sync prefix")
        if not self.test then Read("RegisterAddonMessagePrefix", C_ChatInfo.RegisterAddonMessagePrefix, LEGACY) end
        Check(addon.SafeRegisterEvent(frame, "CHAT_MSG_ADDON", "ledger sync"),
            "Addon messages can't be received; copy the records file instead")
        -- Optional: lets a host tell a recorder that rejoins about a takeover before the next event.
        addon.SafeRegisterEvent(frame, "GROUP_ROSTER_UPDATE", "ledger sync rejoin notice")
        self.enabled = true
        render()
        return true
    end

    function self:DisableTransport()
        self.enabled, self.queue = false, {}
        self.sync.assembler:Reset()
        frame:UnregisterEvent("CHAT_MSG_ADDON")
        pcall(frame.UnregisterEvent, frame, "GROUP_ROSTER_UPDATE")
        render()
    end

    function self:Refresh()
        render()
        if window then addon.FocusWindow(window) end
        if window and not window:IsShown() then window:Show() end
        return true
    end

    function self:Command(command)
        local rest = command:match("^sync%s*(.*)$")
        if rest == nil then return false end
        rest = trim(rest)
        if rest:sub(1, 1) == "|" then rest = rest:sub(2) end
        if rest == "members" then
            Check(addon.MemberView and addon.MemberView.Show,"Member view unavailable; update the addon.")
            addon.MemberView:Show()
            return true
        end
        if rest == "approvals" and nextPending() then showPrompt(); return true end
        if rest == "proposals" and nextProposal() then showProposal(); return true end
        if rest == "" or rest == "status" or rest == "approvals" or rest == "proposals" or rest == "handover" then
            show()
            return true
        end
        if rest == "help" then
            report("Sync commands: sync members (read-only guild view); sync status; sync on; sync host; sync follow|FULL NAME; sync pull; sync off; "
                .. "sync resume; sync query|FULL NAME; sync approvals; sync approve|ID; sync reject|ID|REASON; "
                .. "sync handover|FULL NAME|REASON; sync accept; sync decline|REASON; "
                .. "sync cancel; sync takeover|REASON (the guild leader, or a Loot Master when the recorder dropped); "
                .. "sync propose; sync proposals; sync apply|ID; "
                .. "sync dismiss|ID|REASON. Practice mode blocks all networking.")
            return true
        end
        local args = fields(rest)
        local action = table.remove(args, 1)
        -- A typed character name in this client's naming (on Forever "First Surname", any realm part dropped).
        local function named(index)
            if args[index] and args[index] ~= "" then args[index] = addon.Client.SenderName(args[index]) or args[index] end
            return args[index]
        end
        if action == "host" then self:Enable(); return self.sync:Host()
        elseif action == "on" then
            Check(#args == 0, "Use /cdkp sync on")
            Check(self.sync.store.mode ~= "standalone",
                "Sync was not in use on this PC. Start with /cdkp sync follow| and the recorder's full name (or sync host for the leader).")
            self:Enable()
            self.sync.wantPull = true
            self.sync:Settle()
            return true
        elseif action == "follow" then
            Check(#args == 1, "Use /cdkp sync follow|EXACT FULL NAME")
            self:Enable()
            return self.sync:Follow(named(1))
        elseif action == "pull" then
            Check(#args == 0, "Use /cdkp sync pull")
            self:Enable()
            local ok, reason = self.sync:Pull(true)
            Check(ok, reason)
            return true
        elseif action == "off" then
            Check(#args == 0, "Use /cdkp sync off")
            self.sync:Standalone()
            self:DisableTransport()
            return true
        elseif action == "resume" then
            Check(#args == 0, "Use /cdkp sync resume")
            return self.sync:Resume()
        elseif action == "query" then
            Check(#args == 1, "Use /cdkp sync query|EXACT FULL NAME")
            self:Enable()
            local ok, reason = self.sync:Query(named(1))
            Check(ok, reason)
            return true
        elseif action == "approve" then
            Check(#args == 1, "Use /cdkp sync approve|REQUEST_ID")
            self:Enable()
            return self.sync:Approve(args[1])
        elseif action == "reject" then
            Check(#args >= 1 and #args <= 2, "Use /cdkp sync reject|REQUEST_ID|REASON")
            self:Enable()
            return self.sync:Reject(args[1], args[2])
        elseif action == "enforce" then
            Check(false, "Remote approval is always on: the recording PC waits for the named "
                .. "second officer, and every synced PC checks the approvals it receives.")
        elseif action == "handover" then
            Check(#args == 2, "Use /cdkp sync handover|EXACT FULL NAME|REASON")
            self:Enable()
            return self.sync:OfferHandover(named(1), args[2])
        elseif action == "accept" then
            Check(#args == 0, "Use /cdkp sync accept")
            self:Enable()
            return self.sync:AcceptHandover()
        elseif action == "decline" then
            Check(#args <= 1, "Use /cdkp sync decline|REASON")
            self:Enable()
            return self.sync:DeclineHandover(args[1])
        elseif action == "cancel" then
            Check(#args == 0, "Use /cdkp sync cancel")
            self:Enable()
            return self.sync:CancelHandover()
        elseif action == "takeover" then
            Check(#args == 1, "Use /cdkp sync takeover|REASON")
            self:Enable()
            return self.sync:Takeover(args[1])
        elseif action == "propose" then
            Check(#args == 0, "Use /cdkp sync propose")
            self:Enable()
            return self.sync:Propose()
        elseif action == "apply" then
            Check(#args == 1, "Use /cdkp sync apply|OFFER_ID")
            pcall(self.Enable, self)
            return self.sync:ApplyProposal(args[1])
        elseif action == "dismiss" then
            Check(#args >= 1 and #args <= 2, "Use /cdkp sync dismiss|OFFER_ID|REASON")
            pcall(self.Enable, self)
            return self.sync:DismissProposal(args[1], args[2])
        end
        Check(false, "Unknown sync command. Use /cdkp sync help.")
    end

    frame:SetScript("OnEvent", function(_, event, prefix, message, channel, sender)
        if not self.enabled or (ledger.practice and not self.test) then return end
        if event == "GROUP_ROSTER_UPDATE" then
            safe(function() self.sync:GroupChanged() end, report)
            return
        end
        if event ~= "CHAT_MSG_ADDON" then return end
        safe(function()
            secret(prefix, "Incoming prefix")
            if prefix ~= activePrefix() and (prefix~=LEGACY or self.test) then return end
            secret(message, "Incoming sync message")
            secret(channel, "Incoming channel")
            secret(sender, "Incoming sender")
            Check(channel == "WHISPER", "Only whispered sync messages are accepted")
            Check(type(sender) == "string" and #sender <= 64 and not sender:find("[%c|]"),
                "Malformed sync sender; use manual transfer")
            Check(inGroup(sender), sender .. " is not in your current group")
            Check(type(message) == "string", "Malformed sync packet; use manual transfer")
            local from=addon.Client.SenderName(sender) or sender
            if not self.test and (not ledger.guildKey or ledger.guildKey~=addon.Client.GuildKey()) then return end
            if prefix==LEGACY then
                -- Old officers understand a versioned query and display their built-in update warning.
                -- No status, approval, batch or fragment from this prefix enters the new protocol.
                if ledger.guildLock or not self.sync:HasSeed() or not self.sync:Authority(from)
                    or self.sync.member(from)~=true or #message>addon.Wire.PACKET_LIMIT then return end
                local old=addon.Wire.Unpack(message)
                if not old or (old.t~="pull" and old.t~="query" and old.t~="tip" and old.t~="status")
                    or old.g or old.gk and old.gk~=ledger.guildKey or old.r==addon.Sync.RULES then return end
                self.sync:NoteBuild(from,old.r)
                updateQuery(from)
                return
            end
            self.sync:Receive(from, message)
            CappedDKP_Sync = self.live.store
        end, report)
    end)

    local retryIn = 30
    frame:SetScript("OnUpdate", function(_, delta)
        if ledger.practice and not self.test then return end
        if not self.enabled then
            -- A PC that hosts or follows keeps trying to turn sync back on, for example once messaging is allowed.
            if self.sync.store.mode == "standalone" then return end
            retryIn = retryIn - (delta or 0)
            if retryIn > 0 then return end
            retryIn = 30
            if pcall(self.Enable, self) then
                report("Sync is on again.")
                safe(function() self.sync.wantPull = true; self.sync:Settle() end, report)
            end
            return
        end
        safe(function() self.sync:Tick() end, report)
        self.elapsed = self.elapsed + delta
        if self.elapsed >= 1.1 then
            self.elapsed = 0
            local packet = table.remove(self.queue, 1)
            if packet then
                safe(function()
                    unlocked()
                    Check(not ledger.guildLock and self.sync:HasSeed() and (self.test or
                        packet.guildKey==ledger.guildKey and addon.Client.GuildKey()==ledger.guildKey
                        and self.sync.member(packet.target)==true and self.sync:Known(packet.target)
                        and ((packet.kind~="batch" and packet.kind~="dprop" and packet.kind~="areq")
                            or self.sync:Authority(packet.target) and not self.sync.builds[packet.target])),
                        "Guild or recipient changed; packet discarded.")
                    Check(inGroup(packet.target), packet.target .. " left the group; sync packet was not sent")
                    local values, reason = Read("SendAddonMessage", C_ChatInfo.SendAddonMessage,
                        activePrefix(), packet.message, "WHISPER", packet.target)
                    Check(values, reason)
                    Check(values[1] == 0, "Addon-message send failed (code " .. tostring(values[1])
                        .. "); no receipt is assumed. Pull again or use the GitHub/manual transfer")
                end, report)
            end
        end
        if window and window:IsShown() and self.elapsed == 0 then render() end
        if prompt and prompt:IsShown() and self.elapsed == 0 then renderPrompt() end
        if takeover and takeover:IsShown() and self.elapsed == 0 then renderTakeover() end
        if proposalPrompt and proposalPrompt:IsShown() and self.elapsed == 0 then renderProposal() end
        CappedDKP_Sync = self.live.store
    end)

    local function bind(sync)
        sync.notify = function()
            CappedDKP_Sync = self.live.store
            if sync ~= self.sync then return end
            if window and window:IsShown() then render() end
            announce()
            announceProposals()
        end
    end
    bind(self.live)

    -- Group test: a fresh, unsaved Sync on the test ledger and TEST_PREFIX. It answers only while this exact
    -- test runs and reads only this test's messages, and the fictional test checker's records skip remote
    -- approval in it alone.
    function self:EnterTest(options)
        Check(addon.Practice.Networked(ledger), "Start or join a group test first")
        Check(type(options) == "table" and (options.host or type(options.source) == "string"),
            "A group test copy either hosts or follows its host")
        self:ExitTest()
        self:DisableTransport()
        local id = ledger.groupTest.id
        local test = {id = id}
        test.sync = makeSync(nil, function()
            return test.stopped or not (addon.Practice.Networked(ledger) and ledger.groupTest.id == id)
        end, {checker = addon.Practice.GROUP_CHECKER, scope = id}, "Group test ")
        bind(test.sync)
        self.test, self.sync = test, test.sync
        self:Enable()
        if options.host then test.sync:Host() else test.sync:Follow(options.source) end
        render()
        return test.sync
    end

    -- Stops the test copy for good and hands the transport, ledger hooks and commands back to the saved Sync.
    -- Every step runs even if an earlier one fails, so the live hooks are always restored.
    function self:ExitTest()
        local test = self.test
        if not test then return false end
        test.stopped = true
        self.test, self.sync = nil, self.live
        pcall(test.sync.Stop, test.sync)
        ledger.writeGuard, ledger.approvalGate = self.live.guard, self.live.gate
        pcall(self.DisableTransport, self)
        if prompt then pcall(prompt.Hide, prompt) end
        if proposalPrompt then pcall(proposalPrompt.Hide, proposalPrompt) end
        if takeover then pcall(takeover.Hide, takeover) end
        prompted, proposed = {}, {}
        retryIn = 1
        render()
        return true
    end

    function self:Test() return self.test and self.test.sync or nil end

    if addon.MemberView and addon.MemberView.Attach then
        addon.MemberView:Attach(ledger,client,self,report)
    end

    -- A PC that hosted or followed before this login carries on, so its copy stays live and it hears about a
    -- takeover. /cdkp sync off stops that for good.
    if self.sync.store.mode ~= "standalone" and not ledger.practice then
        local ok, why = pcall(self.Enable, self)
        if not ok then
            report("Sync stays off for now: " .. tostring(why)
                .. ". It turns on again by itself when it can, or with /cdkp sync on.")
        end
    end
    return self
end

addon.SyncUI = Network
