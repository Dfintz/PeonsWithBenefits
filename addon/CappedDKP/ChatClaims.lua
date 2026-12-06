-- SPDX-License-Identifier: Apache-2.0
-- Original local intake. A chat report is not an eligibility check or a ledger claim.
local _, addon = ...
local ChatClaims = {}
local Check, Read = addon.Check, addon.Client.Read
local channels = {CHAT_MSG_RAID = "raid", CHAT_MSG_WHISPER = "whisper"}
local resolving = {start=true, close=true, award=true, progression=true, bank=true, disenchant=true}

local function parse(text)
    if type(text) ~= "string" then return nil, "Chat payload is not readable text" end
    local word = text:match("^%s*(%a+)")
    local mode = word and word:lower()
    if mode ~= "need" and mode ~= "greed" then return end
    if #text > 512 or text:find("%c") then return nil, "Use only need or greed followed by one item link" end
    local link = text:match("^%s*%a+%s+(.+)%s*$")
    link = link and link:match("^(.-)%s*$")
    if not link then return nil, "An actual item link is required" end
    if link:sub(1,2) == "|c" then
        link = link:match("^|c%x%x%x%x%x%x%x%x(.-)|r$")
    end
    local id, fields
    if link then id, fields = link:match("^|Hitem:(%d+)([:%d%-]*)|h%[[^%[%]|]+%]|h$") end
    local item = id and tonumber(id)
    if not item or #id > 10 or item < 1 or item > 2147483647
        or fields ~= "" and fields:sub(1,1) ~= ":" then
        return nil, "Use exactly need or greed followed by one full item link; no extra text"
    end
    return {mode=mode, item=item}
end

local function senderCharacter(state, sender)
    if type(sender) ~= "string" or #sender > 160 or sender:find("[|%c]")
        or not sender:match("%S") then return nil end
    local Client = addon.Client
    if Client and Client.SenderName then sender = Client.SenderName(sender) or sender end
    local found
    for character, id in pairs(state.characters) do
        local account = state.accounts[id]
        if account and not account.departed and (character == sender
            or character:match("^(.*)%-[^%-]+$") == sender) then
            if found then return nil end
            found = character
        end
    end
    return found
end
ChatClaims.SenderCharacter = senderCharacter

function ChatClaims.New(ledger, status, report)
    local self = {pending={}, issues={}}
    local frame = CreateFrame("Frame")
    local database, open, context, changed
    local notices = {}
    local function notify()
        if changed then changed() end
    end
    local function notice(key, text)
        if notices[key] then return end
        notices[key] = true
        report(text)
    end
    local function authorize()
        Check(ledger and not ledger.practice, "Chat intake is disabled in practice")
        Check(status.canWrite, "Client writes are unavailable")
        addon.Rules.RequireRole(ledger.state, ledger.actor, "lootmasters")
        if ledger.writeGuard then ledger.writeGuard("claim", {}) end
        addon.Rules.ActiveWeek(ledger.state, addon.Client.Clock())
    end
    function self:Reset()
        self.pending, self.issues, notices = {}, {}, {}
        database, open, context = nil, nil, nil
    end
    function self:Pending()
        local loot = ledger and ledger.state.loot
        -- Auction items take bids (AuctionBids) and council items take answers (CouncilAnswers) instead,
        -- so need/greed chat is not collected for them.
        if not loot or loot.stage ~= "collect" or loot.auction or loot.council or ledger.practice then
            self:Reset()
            return self.pending
        end
        local current
        for i = #ledger.database.events, 1, -1 do
            local entry = ledger.database.events[i]
            if entry.kind == "open" or entry.kind == "opendrop" then current = entry; break end
        end
        if database ~= ledger.database or open ~= current or context ~= ledger.contextRevision then
            self:Reset()
            database, open, context = ledger.database, current, ledger.contextRevision
        end
        for id in pairs(self.pending) do
            -- Only a normal validated claim/pass can supersede an unverified report.
            if loot.claims[id] then self.pending[id] = nil end
        end
        return self.pending
    end
    function self:Count()
        local count = 0
        for _ in pairs(self:Pending()) do count = count + 1 end
        return count
    end
    function self:BeforeWrite(kind)
        if resolving[kind] then
            Check(self:Count() == 0, "Verify or dismiss unverified chat claims in Distribution before resolving loot")
        end
    end
    function self:Dismiss(id, expected)
        authorize()
        local pending = self:Pending()[id]
        Check(pending and pending == expected, "Chat claim changed; select it again")
        self.pending[id] = nil
        report("Dismissed unverified chat claim from "..pending.character.."; no ledger claim or Pass recorded.")
        notify()
    end
    function self:SetOnChange(callback)
        changed = callback
    end
    -- The second result marks a degraded intake so the UI can keep the manual fallback prominent.
    function self:Status()
        self:Pending()
        if ledger and ledger.practice then return "Chat claims are off in test mode; use Manual choice." end
        if self.unavailable or next(self.issues) then
            return "Some chat can't be read: use Manual choice for chat answers. Nothing was guessed.", true
        end
        return "Players may type need or greed with the item link in chat; you verify each one."
    end
    local function observe(event, message, sender)
        local loot = ledger and ledger.state.loot
        if not channels[event] or not loot or loot.stage ~= "collect" or loot.auction or loot.council or ledger.practice
            or not status.canWrite or not addon.Rules.RoleSource(ledger.state, ledger.actor, "lootmasters") then return end
        self:Pending()
        -- Ignore followers/paused writers without reading private chat.
        if ledger.writeGuard then
            local allowed = pcall(ledger.writeGuard, "claim", {})
            if not allowed then return end
        end
        local values, why = Read(event, function() return message, sender end)
        if not values or type(values[1]) ~= "string" or type(values[2]) ~= "string" then
            self.issues[event] = true
            notice(event, "Chat claims unavailable: "..(why or "Unreadable payload or sender")
                ..". Use Manual choice; no claim was inferred.")
            notify()
            return
        end
        local claim, problem = parse(values[1])
        if not claim then
            if problem then notice("syntax", "Chat claim ignored: "..problem..". Use Manual choice if needed.") end
            return
        end
        if claim.item ~= loot.item then
            notice("item", "Chat claim ignored: item link does not match the active item. Use its announced link.")
            return
        end
        local character = senderCharacter(ledger.state, values[2])
        if not character then
            notice("sender", "Chat claim ignored: sender is unknown or ambiguous; verify the exact registered name manually.")
            return
        end
        if addon.Client.GuildMember(character) == false then
            notice("guild", "Chat claim ignored: sender is not in this guild.")
            return
        end
        local roster = addon.Client.GroupRosterSnapshot()
        if not roster.complete then
            self.issues.roster = true
            notice("roster", "Chat claim ignored: current group roster is incomplete/unreadable. Use Manual choice.")
            notify()
            return
        end
        local member = false
        for _, name in ipairs(roster.characters) do if name == character then member = true end end
        if not member then
            notice("group", "Chat claim ignored: sender is not in the current group. Use Manual choice after verification.")
            return
        end
        authorize()
        local id = ledger.state.characters[character]
        if loot.claims[id] then
            notice("recorded:"..id, "Chat claim ignored: this account already has a recorded choice; use the manual correction workflow.")
            return
        end
        if self.pending[id] then
            notice("duplicate:"..id, "Chat claim ignored: this account already has a chat claim; the first choice is retained.")
            return
        end
        claim.character, claim.channel = character, channels[event]
        self.pending[id] = claim
        report("Unverified "..claim.mode.." from "..character.." ("..claim.channel
            ..") for item #"..claim.item..". Verify chat in Distribution before starting the call.")
        notify()
    end
    for event in pairs(channels) do
        if not addon.SafeRegisterEvent(frame, event, "unverified chat claim intake") then
            self.unavailable = true
            report("Chat intake: "..event.." unavailable; use Manual choice for that channel.")
        end
    end
    frame:SetScript("OnEvent", function(_, event, message, sender)
        local ok, why = pcall(observe, event, message, sender)
        if not ok then
            self.issues.observer = true
            notice("observer", "Chat intake paused for this message: "..tostring(why).."; use Manual choice.")
            notify()
        end
    end)
    ledger.chatClaims = self
    return self
end

addon.ChatClaims = ChatClaims
