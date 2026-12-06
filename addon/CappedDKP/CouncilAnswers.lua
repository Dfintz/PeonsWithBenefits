-- SPDX-License-Identifier: Apache-2.0
-- Original CappedDKP code: officer-council answers from players without the addon. A message that is
-- exactly ms, os or pass (optionally with the item's link) in raid chat or a whisper is recorded as that
-- player's council answer; they may change it until the award. Anything else is ordinary chat and is
-- ignored. Unreadable chat is reported, never guessed, and the addon never replies in chat.
local _, addon = ...
local CouncilAnswers = {}
local Read, R = addon.Client.Read, addon.Rules
local channels = {CHAT_MSG_RAID = "raid", CHAT_MSG_RAID_LEADER = "raid", CHAT_MSG_WHISPER = "whisper"}
local WORDS = {ms = "ms", main = "ms", os = "os", off = "os", pass = "pass"}
local NAMES = {ms = "main spec", os = "off spec", pass = "pass"}

-- Returns the answer and the linked item id (nil without a link), or nil for anything else.
function CouncilAnswers.Parse(text)
    if type(text) ~= "string" or #text > 512 or text:find("%c") then return nil end
    local word, rest = text:match("^%s*(%a+)%s*(.-)%s*$")
    local answer = word and WORDS[word:lower()]
    if not answer then return nil end
    if rest == "" then return answer end
    if rest:sub(1, 2) == "|c" then rest = rest:match("^|c%x%x%x%x%x%x%x%x(.-)|r$") end
    local id, fields
    if rest then id, fields = rest:match("^|Hitem:(%d+)([:%d%-]*)|h%[[^%[%]|]+%]|h$") end
    local item = id and tonumber(id)
    if not item or #id > 10 or item < 1 or item > 2147483647
        or fields ~= "" and fields:sub(1, 1) ~= ":" then return nil end
    return answer, item
end

function CouncilAnswers.New(ledger, status, report)
    local self = {issues = {}}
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
    -- Answers are only recorded while this PC may write as a Loot Master.
    local function accepting()
        if not status.canWrite or not R.RoleSource(ledger.state, ledger.actor, "lootmasters") then return false end
        if ledger.writeGuard and not pcall(ledger.writeGuard, "councilanswer", {}) then return false end
        return true
    end
    function self:Reset()
        self.issues, notices = {}, {}
        database, open, context = nil, nil, nil
    end
    -- The council item now taking answers, or nil. Notices start over for each item.
    local function current()
        local loot = ledger.state and ledger.state.loot
        if not loot or not loot.council or loot.stage ~= "collect" then
            if database then self:Reset() end
            return nil
        end
        local opened
        for i = #ledger.database.events, 1, -1 do
            local entry = ledger.database.events[i]
            if entry.kind == "open" or entry.kind == "opendrop" then opened = entry; break end
        end
        if database ~= ledger.database or open ~= opened or context ~= ledger.contextRevision then
            self:Reset()
            database, open, context = ledger.database, opened, ledger.contextRevision
        end
        return loot
    end
    function self:SetOnChange(callback)
        changed = callback
    end
    -- The second result marks a degraded intake so the UI keeps Record answer prominent.
    function self:Status()
        current()
        if addon.Practice.Offline(ledger) then
            return "Chat answers are off in test mode; use Record answer for each player."
        end
        if self.unavailable or next(self.issues) then
            return "Some chat can't be read: use Record answer for those players. Nothing was guessed.", true
        end
        return "Answers: the popup, or ms, os or pass typed in raid chat or whispered to you."
    end
    local function observe(event, message, sender)
        if not channels[event] or addon.Practice.Offline(ledger) then return end
        local loot = current()
        if not loot or not accepting() then return end
        local values, why = Read(event, function() return message, sender end)
        if not values or type(values[1]) ~= "string" or type(values[2]) ~= "string" then
            self.issues[event] = true
            notice(event, "Council answers in chat unavailable: " .. (why or "unreadable message or sender")
                .. ". Use Record answer; no answer was guessed.")
            notify()
            return
        end
        local answer, item = CouncilAnswers.Parse(values[1])
        if not answer then return end
        if item and item ~= loot.item then
            notice("item", "Council answer ignored: the item link is not the item being decided.")
            return
        end
        local character = addon.ChatClaims.SenderCharacter(ledger.state, values[2])
        if not character then
            notice("sender", "Council answer ignored: the sender is not one registered character. "
                .. "Check and use Record answer.")
            return
        end
        if addon.Client.GuildMember(character) == false then
            notice("guild", "Council answer ignored: the sender is not in this guild.")
            return
        end
        local roster = addon.Client.GroupRosterSnapshot()
        if not roster.complete then
            self.issues.roster = true
            notice("roster", "Council answer ignored: the group list can't be read right now. Use Record answer.")
            notify()
            return
        end
        local inGroup = false
        for _, name in ipairs(roster.characters) do if name == character then inGroup = true end end
        if not inGroup then
            notice("group:" .. character, "Council answer from " .. character .. " ignored: not in your group.")
            return
        end
        local source = channels[event]
        local id = ledger.state.characters[character]
        local existing = id and loot.council.answers[id]
        if existing and existing.character == character and existing.answer == answer then return end
        local ok, reason = pcall(ledger.Execute, ledger, "councilanswer",
            {character = character, answer = answer, source = source})
        if ok then
            report("Council answer from " .. character .. ": " .. NAMES[answer] .. " (" .. source .. ").")
            notify()
        else
            notice("refused:" .. character .. ":" .. answer, "Council answer from " .. character
                .. " not recorded: " .. tostring(reason))
        end
    end
    for event in pairs(channels) do
        if not addon.SafeRegisterEvent(frame, event, "council answers in chat") then
            self.unavailable = true
            report("Council answers: " .. event .. " unavailable; use Record answer for that channel.")
        end
    end
    frame:SetScript("OnEvent", function(_, event, message, sender)
        local ok, why = pcall(observe, event, message, sender)
        if not ok then
            self.issues.observer = true
            notice("observer", "Council answer skipped: " .. tostring(why) .. ". Use Record answer.")
            notify()
        end
    end)
    ledger.councilAnswers = self
    return self
end

addon.CouncilAnswers = CouncilAnswers
