-- SPDX-License-Identifier: Apache-2.0
-- Original code. Raid check window and its group messages. The raid leader or an assistant asks the party or raid;
-- each CappedDKP that hears the question whispers back its version and, unless its player switched sharing off in
-- Settings, how many of the asked-about consumables are in its bags. Buffs are public in the game, so answers
-- carry the player's consumable buffs and the window also reads buffs from the group itself. Advice only: the DKP
-- journal is never read or written here.
local addonName, addon = ...
local UI = {}
local Check, Read = addon.Check, addon.Client.Read
local RaidCheck = addon.RaidCheck
local PACKET_GAP, QUEUE_LIMIT, HOLD, WAIT, PAGE_SIZE, ANSWER_GAP, ASK_GAP = 0.3, 96, 60, 8, 20, 2, 3
-- A question counts only when it reaches the whole group; answers come back by whisper.
local GROUP_CHANNELS = {PARTY = true, RAID = true, INSTANCE_CHAT = true}
local WIDTH, HEIGHT = 1040, 790
local COLORS = {full = {0.35, 1, 0.35}, low = {1, 0.82, 0}, short = {1, 0.4, 0.4}, unknown = {0.62, 0.62, 0.62}}
local RAIDS = {"Deeps", "Hyjal", "Onyxia"}
local ROLE_ORDER = {Tank = 1, Healer = 2, Caster = 3, Melee = 4, Hunter = 5}
local STATS = {[1] = "str", [2] = "agi", [4] = "int"}
local COLUMNS = {{"Player", 210}, {"Role", 120}, {"PwB Loot", 150}, {"Flask", 125}, {"Food", 125},
    {"Elixirs", 125}, {"Potions", 125}}

function UI.New(status, report, hooks)
    hooks = hooks or {}
    local self = {queue = {}}
    local frame = CreateFrame("Frame")
    local assembler = addon.Wire.Assembler(addon.Client.Clock, {perSender = 2, capacity = 48})
    local panel, summary, detail, detailScroll, pageLabel, previous, nextPage, askButton, roleButton
    local editor, editorBox, editorStatus
    local raidButtons, rows, headers = {}, {}, {}
    local page, selected, packetSerial, checkSerial = 1, nil, 0, 0
    local listening, unavailable, holding, dirty, chosenRaid = false, false, false, false, nil
    local answered, answeredOrder, lastAnswer, deferred = {}, {}, {}, {}
    local cachedText, cachedList

    -- Offline test mode sends and hears nothing, like popups and sync; a group test talks normally.
    local function offline() return hooks.offline ~= nil and hooks.offline() == true end
    local function say(message) report("Raid check: " .. message) end
    local function safe(callback)
        local ok, message = pcall(callback)
        if not ok then say(tostring(message)) end
        return ok, message
    end
    local function prefs() return addon.Preferences.RaidCheck() end
    -- The list saved on this PC, or the guild list when none is saved.
    local function list()
        local text = prefs().list or RaidCheck.DEFAULT
        if text ~= cachedText then
            cachedText, cachedList = text, RaidCheck.Parse(text) or RaidCheck.Parse(RaidCheck.DEFAULT)
        end
        return cachedList
    end
    local function now()
        local ok, value = pcall(addon.Client.Clock)
        return ok and value or nil
    end
    function self:Raid()
        if chosenRaid then return chosenRaid end
        local here = addon.Client.CurrentRaid()
        if here then return here end
        local saved = prefs().raid
        return saved and addon.Rules.RaidInfo(saved) and saved or "Hyjal"
    end
    local function version()
        local api = type(C_AddOns) == "table" and C_AddOns or {}
        local values = Read("C_AddOns.GetAddOnMetadata", api.GetAddOnMetadata, addonName, "Version")
        local value = values and values[1]
        if type(value) == "string" and #value <= 24 and value:match("^[%w%.%-]+$") then return value end
        return "unknown"
    end

    -- The group's unit tokens and the channel that reaches all of them (nil when alone).
    local function groupUnits()
        local count = Read("GetNumGroupMembers", GetNumGroupMembers)
        local total = count and count[1]
        if type(total) ~= "number" or total ~= math.floor(total) or total < 0 then total = 0 end
        total = math.min(total, 40)
        local raid = Read("IsInRaid", IsInRaid)
        if total > 0 and raid and raid[1] == true then
            local units = {}
            for index = 1, total do units[index] = "raid" .. index end
            return units, "RAID"
        end
        local units = {"player"}
        for index = 1, math.min(math.max(total - 1, 0), 4) do units[#units + 1] = "party" .. index end
        return units, total > 1 and "PARTY" or nil
    end
    local function yes(label, fn, unit)
        local values = Read(label, fn, unit)
        return values ~= nil and (values[1] == true or values[1] == 1)
    end
    local function unitOf(name)
        if not name then return nil end
        for _, unit in ipairs((groupUnits())) do
            if addon.Client.UnitCharacter(unit) == name then return unit end
        end
    end
    -- Only the group's leader or an assistant may ask the group; a party has just its leader.
    local function leads(unit)
        return unit ~= nil and (yes("UnitIsGroupLeader", UnitIsGroupLeader, unit)
            or yes("UnitIsGroupAssistant", UnitIsGroupAssistant, unit))
    end
    local function mayAskGroup()
        if offline() then return false, nil end
        local _, channel = groupUnits()
        return channel ~= nil and leads("player"), channel
    end
    -- Helpful auras as {spellId, name}; a secret field is left out. nil when the game gives no readable answer.
    local function auras(unit)
        local api = type(C_UnitAuras) == "table" and C_UnitAuras or {}
        if type(api.GetAuraDataByIndex) ~= "function" then return nil end
        local found = {}
        for index = 1, 40 do
            local values = Read("C_UnitAuras.GetAuraDataByIndex", api.GetAuraDataByIndex, unit, index, "HELPFUL")
            if not values then return nil end
            local aura = values[1]
            if aura == nil then return found end
            if type(aura) ~= "table" then return nil end
            local entry = {}
            for _, key in ipairs({"spellId", "name"}) do
                local ok, secret = pcall(issecretvalue, aura[key])
                if ok and not secret then entry[key] = aura[key] end
            end
            found[#found + 1] = entry
        end
        return found
    end
    local function itemSpell(id)
        local api = type(C_Item) == "table" and C_Item or {}
        local values = Read("C_Item.GetItemSpell", api.GetItemSpell, id)
        local spell = values and values[2]
        if type(spell) == "number" and spell >= 1 and spell == math.floor(spell) then return spell end
    end
    local function bagCount(id)
        local api = type(C_Item) == "table" and C_Item or {}
        local values = Read("C_Item.GetItemCount", api.GetItemCount, id, false, false, false, false)
        local count = values and values[1]
        if type(count) == "number" and count >= 0 and count == math.floor(count) then return count end
    end
    -- The player's own spec role and main stat, when the game reports a spec.
    local function spec()
        local api = type(C_SpecializationInfo) == "table" and C_SpecializationInfo or {}
        local index = Read("C_SpecializationInfo.GetSpecialization", api.GetSpecialization)
        local current = index and index[1]
        if type(current) ~= "number" or current < 1 or current ~= math.floor(current) then return nil end
        local info = addon.Client.ReadColumns("C_SpecializationInfo.GetSpecializationInfo",
            api.GetSpecializationInfo, {5, 6}, current, false, false)
        if not info then return nil end
        local role = info[5]
        return (role == "TANK" or role == "HEALER" or role == "DAMAGER") and role or nil, STATS[info[6]]
    end
    -- Someone else learns bag counts only for consumables: the guild list's items or what the game calls a
    -- consumable. Any other item on their list is answered as not counted, so an edited list can't read other bags.
    local function countable(id) return RaidCheck.Item(id) ~= nil or addon.Client.ItemIsConsumable(id) == true end
    -- This player's answer: version, bag counts unless sharing is off (a check of yourself always counts them, every
    -- item included), consumable buffs and spec.
    local function own(items, forSelf)
        local mine = {version = version(), shared = forSelf == true or addon.Preferences.ShareConsumables()}
        if mine.shared then
            mine.counts = {}
            for _, id in ipairs(items) do
                if forSelf == true or countable(id) then
                    local count = bagCount(id)
                    if count == nil then
                        mine.counts, mine.uncounted, mine.unreadable = nil, nil, true
                        break
                    end
                    mine.counts[id] = count
                else
                    mine.uncounted = mine.uncounted or {}
                    mine.uncounted[id] = true
                end
            end
        end
        local found = auras("player")
        if found then mine.buffs, mine.wellFed = RaidCheck.BuffState(found, items, itemSpell) end
        mine.role, mine.stat = spec()
        return mine
    end

    -- Nil when addon messages may go out now, or the name of the game's restriction holding them.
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
    -- target false sends to the whole party or raid on channel; anything else is a whisper. Fragment tokens start
    -- with the clock (Wire.Token): the other side remembers a finished token for two minutes, so a token that
    -- restarted after a /reload would be dropped as a repeat.
    local function enqueue(target, text, channel)
        packetSerial = packetSerial % 0xFFF + 1
        local token = addon.Wire.Token("R", packetSerial, now())
        local packets = addon.Wire.Split(text, token)
        Check(#self.queue + #packets <= QUEUE_LIMIT, "The raid check send queue is full; try again in a moment")
        for _, packet in ipairs(packets) do
            self.queue[#self.queue + 1] = {target = target, channel = channel, serial = packetSerial, message = packet}
        end
    end
    -- Sends the next packet. While the game holds addon messages (a restriction, chat lockdown or throttle) it
    -- waits at the front for up to HOLD seconds; after that, or on any other failure, its message is dropped.
    local function sendNext()
        local packet = self.queue[1]
        if not packet then return end
        local current = now()
        if current and not packet.first then packet.first = current end
        local function wait(why)
            if not (current and packet.first and current - packet.first < HOLD) then return false end
            if not holding then
                holding = true
                say("the game is holding addon messages for now (" .. why .. "); the raid check waits up to a minute.")
            end
            return true
        end
        local ok, result = pcall(function()
            local blocked = blockedBy()
            if blocked then
                if wait(blocked) then return "wait" end
                error("the game held addon messages for a minute (" .. blocked .. ")", 0)
            end
            local channel = packet.target and "WHISPER" or packet.channel
            Check(channel, "you left the group")
            local values, reason = Read("SendAddonMessage", C_ChatInfo.SendAddonMessage, RaidCheck.PREFIX,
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
        say((packet.target and ("your answer to " .. packet.target .. " was not sent: ")
            or "the question was not sent: ") .. tostring(result)
            .. (packet.target and "." or ". Press Check group again."))
    end

    local function remember(key)
        answered[key] = true
        answeredOrder[#answeredOrder + 1] = key
        if #answeredOrder > 32 then answered[table.remove(answeredOrder, 1)] = nil end
    end
    -- Answers a question from the group's leader or an assistant, once per question and at most every ANSWER_GAP.
    -- A newer question inside the gap waits for it (only the newest per asker), so the current check gets its answer.
    local function answer(who, unit, request)
        local key = who .. "\n" .. request.id
        if answered[key] or not leads(unit) then return end
        local current = now()
        local last = lastAnswer[who]
        if current and last and current >= last and current - last < ANSWER_GAP then
            deferred[who] = request
            return
        end
        deferred[who] = nil
        remember(key)
        lastAnswer[who] = current
        enqueue(who, RaidCheck.Reply(request.id, own(request.items)))
    end
    -- Questions that waited for the gap, once it has passed, if the asker is still in the group.
    local function answerDeferred()
        local current = now()
        if not current then return end
        local due = {}
        for who in pairs(deferred) do
            local last = lastAnswer[who]
            if not last or current < last or current - last >= ANSWER_GAP then due[#due + 1] = who end
        end
        for _, who in ipairs(due) do
            local request = deferred[who]
            deferred[who] = nil
            local unit = unitOf(who)
            if unit then answer(who, unit, request) end
        end
    end
    function self:Receive(who, reply)
        local check = self.check
        if not (check and check.asked and reply.id == check.id) then return end
        local member = check.members[who]
        if not member or member.self then return end
        for item in pairs(reply.counts or {}) do if not check.itemSet[item] then return end end
        for item in pairs(reply.uncounted or {}) do if not check.itemSet[item] then return end end
        for item in pairs(reply.buffs or {}) do if not check.itemSet[item] then return end end
        member.reply = reply
        dirty = true
    end

    frame:SetScript("OnEvent", function(_, event, prefix, message, channel, sender)
        -- Other addons' messages arrive here too: ignore them before anything else, without a word.
        if event ~= "CHAT_MSG_ADDON" or type(issecretvalue) ~= "function" then return end
        local readable, hidden = pcall(issecretvalue, prefix)
        if not readable or hidden or prefix ~= RaidCheck.PREFIX then return end
        for index = 2, 4 do
            local ok, secret = pcall(issecretvalue, (select(index, prefix, message, channel, sender)))
            if not ok or secret then return end
        end
        safe(function()
            if type(sender) ~= "string" or #sender > 120 or sender:find("[%c|]") or type(message) ~= "string" then return end
            local who = addon.Client.SenderName(sender) or sender
            if who == status.actor then return end
            local unit = unitOf(who)
            if not unit then return end
            local text = assembler:Feed(who, message)
            if not text then return end
            local read = RaidCheck.Read(text)
            if not read then return end
            if read.kind == "request" and GROUP_CHANNELS[channel] then answer(who, unit, read)
            elseif read.kind == "reply" and channel == "WHISPER" then self:Receive(who, read) end
        end)
    end)
    -- Listens for questions and answers except in offline test mode; a prefix the game refuses is not retried.
    local function listen(wanted)
        if wanted == listening or (wanted and unavailable) then return listening end
        if not wanted then
            pcall(frame.UnregisterEvent, frame, "CHAT_MSG_ADDON")
            listening = false
            return false
        end
        listening = pcall(function()
            Check(type(C_ChatInfo) == "table" and type(C_ChatInfo.RegisterAddonMessagePrefix) == "function",
                "addon messages are unavailable here")
            local registered, reason = Read("RegisterAddonMessagePrefix", C_ChatInfo.RegisterAddonMessagePrefix,
                RaidCheck.PREFIX)
            Check(registered and (registered[1] == 0 or registered[1] == 1), reason or "its message prefix was refused")
            Check(addon.SafeRegisterEvent(frame, "CHAT_MSG_ADDON", "raid check"), "its message event is unavailable")
        end)
        unavailable = not listening
        return listening
    end
    -- Called when test mode starts or ends: offline test mode drops anything still waiting to be sent or answered.
    function self:Context()
        local quiet = offline()
        listen(not quiet)
        if quiet then
            self.queue = {}; holding = false
            for who in pairs(deferred) do deferred[who] = nil end
        end
    end
    self:Context()

    -- A new check: the group as it is now, the list's items, this player's own answer at once, and the question
    -- to the group when this player leads it. Anyone else checks only themselves.
    function self:Ask()
        local items = RaidCheck.ItemIDs(list())
        local itemSet = {}
        for _, id in ipairs(items) do itemSet[id] = true end
        local current = addon.Client.Clock()
        local asking, channel = mayAskGroup()
        if asking then Check(listen(true), "Raid check messages are unavailable here") end
        checkSerial = checkSerial % 99999 + 1
        local check = {id = current .. "-" .. checkSerial, items = items, itemSet = itemSet, at = current,
            asked = asking, members = {}, order = {}}
        local units = asking and (groupUnits()) or {"player"}
        for _, unit in ipairs(units) do
            local name = addon.Client.UnitCharacter(unit)
            if name and not check.members[name] then
                local class = Read("UnitClass", UnitClass, unit)
                local assigned = Read("UnitGroupRolesAssigned", UnitGroupRolesAssigned, unit)
                local connected = Read("UnitIsConnected", UnitIsConnected, unit)
                local member = {name = name, class = class and type(class[2]) == "string" and class[2] or nil,
                    assigned = assigned and assigned[1], connected = connected and connected[1]}
                local found = auras(unit)
                if found then member.buffs, member.wellFed = RaidCheck.BuffState(found, items, itemSpell) end
                addon.Client.RememberClass(name, member.class)
                check.members[name] = member
                check.order[#check.order + 1] = name
            end
        end
        local me = status.actor or addon.Client.UnitCharacter("player")
        Check(me and check.members[me], "Your character name is not readable yet; try again in a moment")
        check.members[me].self = true
        check.members[me].reply = own(items, true)
        if asking then
            -- Only the newest question goes out: one still waiting (the game may be holding addon messages) is dropped.
            local kept = {}
            for _, packet in ipairs(self.queue) do
                if packet.target then kept[#kept + 1] = packet end
            end
            self.queue = kept
            enqueue(false, RaidCheck.Request(check.id, items), channel)
        end
        self.check, page, dirty = check, 1, true
        if selected and not check.members[selected] then selected = nil end
        self:Refresh()
    end

    local function itemName(id)
        local info = RaidCheck.Item(id)
        return info and info.name or addon.Client.ItemName(id) or ("item:" .. id)
    end
    local function judge(member)
        local reply = member.reply
        local role, source = RaidCheck.Role({override = prefs().roles[member.name], assigned = member.assigned,
            specRole = reply and reply.role, stat = reply and reply.stat, class = member.class})
        local buffs
        for _, known in ipairs({member.buffs or false, reply and reply.buffs or false}) do
            if known then
                buffs = buffs or {}
                for item in pairs(known) do buffs[item] = true end
            end
        end
        local fed = member.wellFed
        if reply and reply.wellFed ~= nil then fed = fed == true or reply.wellFed end
        local counts = reply and reply.shared and not reply.unreadable and reply.counts or nil
        -- Items their addon did not count are unknown, never zero.
        local asked = self.check.itemSet
        if counts and reply.uncounted then
            asked = {}
            for item in pairs(self.check.itemSet) do
                if not reply.uncounted[item] then asked[item] = true end
            end
        end
        local raid = self:Raid()
        return RaidCheck.Judge(list(), raid, RaidCheck.Bosses(raid), {role = role, class = member.class,
            counts = counts, asked = asked, buffs = buffs, wellFed = fed}), role, source
    end
    -- What the PwB Loot column says about one player, and its colour.
    local function addonState(member, current)
        local reply = member.reply
        if reply then
            local older = RaidCheck.CompareVersions(reply.version, version()) < 0
            local text = reply.version .. (older and " (older)" or "")
            if not reply.shared then text = text .. ", hidden" elseif reply.unreadable then text = text .. ", bags ?" end
            return text, older and "low" or "full"
        end
        if not self.check.asked then return "Not asked", "unknown" end
        if member.connected == false then return "Offline", "unknown" end
        if current and current - self.check.at < WAIT then return "Asking...", "unknown" end
        return "No answer", "short"
    end
    local function paint(font, statusName)
        local color = COLORS[statusName]
        if color then font:SetTextColor(color[1], color[2], color[3]) else font:SetTextColor(1, 1, 1) end
    end
    local function ordered()
        local check, entries = self.check, {}
        for _, name in ipairs(check.order) do
            local member = check.members[name]
            local result, role, source = judge(member)
            entries[#entries + 1] = {member = member, result = result, role = role, source = source}
        end
        table.sort(entries, function(a, b)
            local x, y = ROLE_ORDER[a.role] or 9, ROLE_ORDER[b.role] or 9
            if x ~= y then return x < y end
            return a.member.name < b.member.name
        end)
        return entries
    end
    local function clean(value) return (tostring(value):gsub("|", "||"):gsub("[%c]", " ")) end
    local function details(entry, current)
        local member, result = entry.member, entry.result
        local class = member.class and (RaidCheck.ClassName(member.class) or member.class) or "class unknown"
        local lines = {clean(member.name) .. " - " .. (entry.role or "role unknown") .. " (" .. entry.source .. "), "
            .. class .. " - PwB Loot: " .. (addonState(member, current))}
        for _, row in ipairs(result.rows) do lines[#lines + 1] = RaidCheck.Describe(row, itemName) end
        if #result.rows == 0 then lines[#lines + 1] = "Nothing on the list for this role in this raid." end
        if not member.reply then
            lines[#lines + 1] = "Bags unknown: no answer from PwB Loot. Buffs, where shown, come from the game."
        elseif not member.reply.shared then
            lines[#lines + 1] = "This player keeps their bags private (Settings > Share my consumables)."
        elseif member.reply.unreadable then
            lines[#lines + 1] = "Their addon could not read their bags."
        elseif member.reply.uncounted then
            local names = {}
            for item in pairs(member.reply.uncounted) do names[#names + 1] = clean(itemName(item)) end
            table.sort(names)
            lines[#lines + 1] = "Not counted (their addon counts only consumables): " .. table.concat(names, ", ") .. "."
        end
        lines[#lines + 1] = "Change role cycles Tank, Healer, Caster, Melee and Hunter, then back to the game's role."
        return table.concat(lines, "\n")
    end
    local function summaryText(entries, current)
        local raid = self:Raid()
        local names = addon.Rules.RaidNames()
        local head = (names[raid] or raid) .. ", " .. RaidCheck.Bosses(raid)
            .. " bosses: amounts cover a 3-4 hour raid. Advice only; DKP never changes."
        local check = self.check
        if not check then
            local asking = mayAskGroup()
            return head .. "\n" .. (asking and "Press Check group to ask everyone with PwB Loot what they carry."
                or "Press Check me to see what you carry. Only the raid leader or an assistant can ask the group.")
        end
        local counts = {have = 0, older = 0, waiting = 0, silent = 0, offline = 0, full = 0, low = 0, short = 0, unknown = 0}
        for _, entry in ipairs(entries) do
            local member = entry.member
            if member.reply then
                counts.have = counts.have + 1
                if RaidCheck.CompareVersions(member.reply.version, version()) < 0 then counts.older = counts.older + 1 end
            elseif check.asked then
                local state = addonState(member, current)
                if state == "Offline" then counts.offline = counts.offline + 1
                elseif state == "Asking..." then counts.waiting = counts.waiting + 1
                else counts.silent = counts.silent + 1 end
            end
            local verdict = entry.result.status or "full"
            counts[verdict] = counts[verdict] + 1
        end
        local who
        if check.asked then
            local parts = {counts.have .. " of " .. #entries .. " have PwB Loot"
                .. (counts.older > 0 and (" (" .. counts.older .. " older)") or "")}
            if counts.waiting > 0 then parts[#parts + 1] = counts.waiting .. " still asking" end
            if counts.silent > 0 then parts[#parts + 1] = counts.silent .. " no answer (no PwB Loot, or one without raid check)" end
            if counts.offline > 0 then parts[#parts + 1] = counts.offline .. " offline" end
            who = table.concat(parts, ", ") .. "."
        else
            local _, channel = groupUnits()
            who = "Checked only you" .. (mayAskGroup() and "."
                or offline() and ": test mode keeps addon messages off."
                or not channel and ": you are not in a group."
                or ": only the raid leader or an assistant can ask the group.")
        end
        return head .. "\n" .. who .. " Consumables: " .. counts.full .. " ready, " .. counts.low .. " low, "
            .. counts.short .. " short, " .. counts.unknown .. " unknown."
    end

    function self:Refresh()
        if not panel then return end
        dirty = false
        local current = now()
        local raid = self:Raid()
        for key, b in pairs(raidButtons) do addon.MarkTab(b, key == raid) end
        local asking = mayAskGroup()
        askButton:SetText(asking and "Check group" or "Check me")
        addon.Gate(askButton, self.check and current and current >= self.check.at and current - self.check.at < ASK_GAP
            and "Just asked; wait a moment before asking again" or nil)
        local entries = self.check and ordered() or {}
        summary:SetText(summaryText(entries, current))
        local pages = math.max(1, math.ceil(#entries / PAGE_SIZE))
        page = math.min(page, pages)
        local first = (page - 1) * PAGE_SIZE + 1
        local chosen
        for index, row in ipairs(rows) do
            local entry = entries[first + index - 1]
            row.entry = entry
            addon.SelectRow(row, entry ~= nil and selected == entry.member.name)
            if entry then
                local member = entry.member
                row.cells[1]:SetText(clean(member.name))
                addon.PaintName(row.cells[1], member.name)
                row.cells[2]:SetText((entry.role or "?") .. (entry.source == "guess" and " ?" or ""))
                paint(row.cells[2], entry.source == "guess" and "low" or nil)
                local text, state = addonState(member, current)
                row.cells[3]:SetText(text); paint(row.cells[3], state)
                for column, category in ipairs(RaidCheck.CATEGORIES) do
                    local cell, cellState = RaidCheck.Cell(entry.result, category)
                    row.cells[3 + column]:SetText(cell); paint(row.cells[3 + column], cellState)
                end
                if selected == member.name then chosen = entry end
                row:Show()
            else row:Hide() end
        end
        if not chosen and selected and self.check then
            for _, entry in ipairs(entries) do if entry.member.name == selected then chosen = entry end end
        end
        detail:SetText(chosen and details(chosen, current)
            or (self.check and "Select a player for the details." or "Nothing checked yet."))
        detail:SetCursorPosition(0)
        addon.Gate(roleButton, not chosen and "Select a player first" or nil)
        pageLabel:SetText(("Showing %d-%d of %d | Page %d/%d"):format(#entries == 0 and 0 or first,
            math.min(#entries, first + PAGE_SIZE - 1), #entries, page, pages))
        previous:SetEnabled(page > 1); nextPage:SetEnabled(page < pages)
    end

    local function showEditor()
        if not editor then
            editor = CreateFrame("Frame", "CappedDKPRaidCheckList", UIParent, "BackdropTemplate")
            editor:Hide(); editor:SetSize(900, 640); editor:SetPoint("CENTER"); editor:SetClampedToScreen(true)
            editor:EnableMouse(true); editor:SetMovable(true); editor:RegisterForDrag("LeftButton")
            editor:SetScript("OnDragStart", editor.StartMoving)
            editor:SetScript("OnDragStop", editor.StopMovingOrSizing)
            editor:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
            addon.SolidWindow(editor, "FULLSCREEN_DIALOG")
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPRaidCheckList" end
            local close = CreateFrame("Button", nil, editor, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
            local heading = editor:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
            heading:SetPoint("TOPLEFT", 25, -22); heading:SetText("Raid check list")
            local help = editor:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
            help:SetPoint("TOPLEFT", 25, -50); help:SetWidth(850); help:SetJustifyH("LEFT")
            help:SetText("What each role should carry. Lines starting with # explain the format. Save checks every "
                .. "line first and keeps nothing while one is wrong. The list is saved on this PC only.")
            local scroll = CreateFrame("ScrollFrame", nil, editor, "UIPanelScrollFrameTemplate")
            scroll:SetPoint("TOPLEFT", 25, -95); scroll:SetSize(825, 440)
            editorBox = CreateFrame("EditBox", nil, scroll)
            editorBox:SetWidth(800); editorBox:SetHeight(440)
            editorBox:SetMultiLine(true); editorBox:SetAutoFocus(false); editorBox:SetMaxLetters(RaidCheck.LIMITS.text)
            editorBox:SetFontObject(addon.FontObject("Highlight"))
            editorBox:SetScript("OnEscapePressed", function() editorBox:ClearFocus() end)
            editorBox:SetScript("OnTextChanged", function()
                editorBox:SetHeight(addon.Overview.TextHeight(editorBox:GetText(), 100, 20, 440))
            end)
            scroll:SetScrollChild(editorBox)
            editorStatus = editor:CreateFontString(nil, "OVERLAY", addon.Font("Normal"))
            editorStatus:SetPoint("BOTTOMLEFT", 25, 62); editorStatus:SetWidth(850); editorStatus:SetJustifyH("LEFT")
            local function control(label, x, width, callback)
                local b = CreateFrame("Button", nil, editor, "UIPanelButtonTemplate")
                b:SetSize(width, 26); b:SetPoint("BOTTOMLEFT", x, 22); b:SetText(label)
                b:SetScript("OnClick", function() safe(callback) end)
                return b
            end
            control("Save", 25, 120, function()
                local text = editorBox:GetText()
                local parsed, why = RaidCheck.Parse(text)
                if not parsed then editorStatus:SetText("Not saved. " .. why); return end
                prefs().list = text ~= RaidCheck.DEFAULT and text or nil
                editor:Hide()
                say("list saved.")
                self:Refresh()
            end)
            control("Guild list", 155, 140, function()
                editorBox:SetText(RaidCheck.DEFAULT)
                editorStatus:SetText("The guild list is back in the box; press Save to keep it.")
            end)
            control("Cancel", 305, 110, function() editor:Hide() end)
            self.editor, self.editorBox = editor, editorBox
        end
        editorBox:SetText(prefs().list or RaidCheck.DEFAULT)
        editorStatus:SetText("")
        editor:Show()
        if type(editor.Raise) == "function" then editor:Raise() end
    end

    function self:Show()
        if not panel then
            panel = CreateFrame("Frame", "CappedDKPRaidCheck", UIParent, "BackdropTemplate"); panel:Hide()
            panel:SetSize(WIDTH, HEIGHT); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
            panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
            panel:SetScript("OnDragStart", panel.StartMoving)
            panel:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
            addon.MajorWindow(panel)
            addon.Preferences.Attach(panel, "raidcheck", WIDTH, HEIGHT, report, function() self:Refresh() end)
            if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPRaidCheck" end
            local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
            local function text(parent, x, y, width, value, font)
                local label = parent:CreateFontString(nil, "OVERLAY", font or addon.Font("Highlight"))
                label:SetPoint("TOPLEFT", x, y); label:SetWidth(width); label:SetJustifyH("LEFT")
                if value then label:SetText(value) end
                return label
            end
            local function button(title, x, y, width, callback)
                local b = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
                b:SetSize(width, 25); b:SetPoint("TOPLEFT", x, y); b:SetText(title)
                b:SetScript("OnClick", function() safe(callback) end)
                return b
            end
            text(panel, 25, -24, 650, "Raid check: who has PwB Loot and what they carry", addon.Font("Normal"))
            local names = addon.Rules.RaidNames()
            for index, key in ipairs(RAIDS) do
                raidButtons[key] = button(names[key], 25 + (index - 1) * 155, -55, 150, function()
                    chosenRaid = key
                    prefs().raid = key
                    self:Refresh()
                end)
            end
            askButton = button("Check group", 520, -55, 150, function() self:Ask() end)
            button("Edit list", 680, -55, 120, showEditor)
            roleButton = button("Change role", 810, -55, 140, function()
                Check(selected and self.check and self.check.members[selected], "Select a player first")
                local roles = prefs().roles
                local nextRole
                if not roles[selected] then nextRole = RaidCheck.ROLES[1]
                else
                    for index, role in ipairs(RaidCheck.ROLES) do
                        if role == roles[selected] then nextRole = RaidCheck.ROLES[index + 1] end
                    end
                end
                roles[selected] = nextRole
                self:Refresh()
            end)
            summary = text(panel, 25, -92, 990)
            summary:SetHeight(40)
            local x = 25
            for index, column in ipairs(COLUMNS) do
                local inset = index == 1 and addon.TICK_INSET or 0
                headers[#headers + 1] = text(panel, x + inset, -140, column[2] - 8 - inset, column[1], addon.Font("Normal"))
                x = x + column[2]
            end
            for index = 1, PAGE_SIZE do
                local row = CreateFrame("Button", nil, panel); row:SetSize(990, 22)
                row:SetPoint("TOPLEFT", 25, -162 - (index - 1) * 22); row.cells = {}
                addon.StyleRow(row, index)
                local left = 0
                for cell, column in ipairs(COLUMNS) do
                    local inset = cell == 1 and addon.TICK_INSET or 0
                    row.cells[cell] = text(row, left + inset, -3, column[2] - 8 - inset, "")
                    row.cells[cell]:SetMaxLines(1); row.cells[cell]:SetWordWrap(false)
                    left = left + column[2]
                end
                row:SetScript("OnClick", function() safe(function()
                    if row.entry then
                        selected = row.entry.member.name
                        self:Refresh(); detailScroll:SetVerticalScroll(0)
                    end
                end) end)
                rows[index] = row
            end
            pageLabel = text(panel, 25, -612, 690)
            previous = button("Previous", 775, -607, 115, function() page = math.max(1, page - 1); self:Refresh() end)
            nextPage = button("Next", 900, -607, 115, function() page = page + 1; self:Refresh() end)
            detailScroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
            detailScroll:SetPoint("TOPLEFT", 25, -642); detailScroll:SetSize(970, 120)
            detail = CreateFrame("EditBox", nil, detailScroll); detail:SetWidth(945); detail:SetHeight(120)
            detail:SetMultiLine(true); detail:SetAutoFocus(false); detail:SetMaxLetters(0)
            detail:SetFontObject(addon.FontObject("Highlight"))
            detail:SetScript("OnEscapePressed", function() detail:ClearFocus() end)
            detail:SetScript("OnTextChanged", function()
                detail:SetHeight(addon.Overview.TextHeight(detail:GetText(), 115, 20, 120))
            end)
            detailScroll:SetScrollChild(detail)
            local elapsed = 0
            panel:SetScript("OnUpdate", function(_, delta)
                elapsed = elapsed + (delta or 0)
                if elapsed < 0.5 then return end
                elapsed = 0
                local current = now()
                if dirty or (self.check and current and current - self.check.at <= math.max(WAIT, ASK_GAP) + 1) then
                    safe(function() self:Refresh() end)
                end
            end)
            self.panel, self.summary, self.rows, self.detail = panel, summary, rows, detail
            self.askButton, self.roleButton = askButton, roleButton
        end
        addon.Preferences.Apply(panel, WIDTH, HEIGHT, addon.Preferences.Window("raidcheck"))
        self:Refresh(); addon.FocusWindow(panel)
    end
    function self:ShowEditor() showEditor() end
    function self:ResetContext()
        if panel then panel:Hide() end
        if editor then editor:Hide() end
        self:Context()
    end

    local elapsed = 0
    frame:SetScript("OnUpdate", function(_, delta)
        if offline() then
            if listening or #self.queue > 0 or next(deferred) then self:Context() end
            return
        end
        listen(true)
        elapsed = elapsed + (delta or 0)
        if elapsed < PACKET_GAP then return end
        elapsed = 0
        if next(deferred) then safe(answerDeferred) end
        safe(sendNext)
    end)
    return self
end

addon.RaidCheckUI = UI
