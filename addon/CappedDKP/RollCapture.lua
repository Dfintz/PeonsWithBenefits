-- SPDX-License-Identifier: Apache-2.0
-- Opt-in, ephemeral roll suggestions. Manual Loot Master entry remains authoritative.
-- A group test also keeps a short roll check log: each roll line read and what was done with it.
local _, addon = ...
local RollCapture = {}
local LOG_LIMIT = 20

-- Convert the client's format string, never execute it or assume English.
local function parser(format)
    addon.Check(type(format)=="string" and #format<=512,"Roll message format is unavailable")
    local pattern,order,seen={}, {}, {}
    local index,nextArgument=1,1
    while index<=#format do
        local char=format:sub(index,index)
        if char~="%" then
            pattern[#pattern+1]=char:gsub("(%W)","%%%1")
            index=index+1
        elseif format:sub(index+1,index+1)=="%" then
            pattern[#pattern+1]="%%"; index=index+2
        else
            local rest=format:sub(index+1)
            local position,kind=rest:match("^(%d+)%$([sd])")
            local length
            if position then length=#position+2; position=tonumber(position)
            else
                kind=rest:match("^([sd])"); position=nextArgument; nextArgument=nextArgument+1; length=1
            end
            addon.Check(kind and position>=1 and position<=4 and not seen[position]
                and kind==(position==1 and "s" or "d"),"Unsupported roll message format")
            seen[position]=true; order[#order+1]=position
            pattern[#pattern+1]=kind=="s" and "(.+)" or "(%d+)"
            index=index+length+1
        end
    end
    addon.Check(#order==4,"Roll message format needs a player, result and range")
    local match="^"..table.concat(pattern).."$"
    return function(text)
        local values={text:match(match)}
        if #values~=4 then return end
        local result={}
        for i,position in ipairs(order) do result[position]=values[i] end
        return result[1],tonumber(result[2]),tonumber(result[3]),tonumber(result[4])
    end
end

function RollCapture.New(ledger, report)
    local self = {enabled = false, suggestions = {}, log = {}}
    local frame = CreateFrame("Frame")
    local changed,parse
    local lastDatabase,lastRevision,openID=nil,0,0
    local notices={}
    local function offline() return addon.Practice.Offline(ledger) end
    local function logged(entry)
        local ok, now = pcall(addon.Client.Clock)
        entry.at = ok and now or nil
        self.log[#self.log + 1] = entry
        while #self.log > LOG_LIMIT do table.remove(self.log, 1) end
    end

    local function roundKey(loot)
        if lastDatabase~=ledger.database or #ledger.database.events<lastRevision then
            lastDatabase,lastRevision,openID=ledger.database,0,0
            self.suggestions={}
        end
        for id=lastRevision+1,#ledger.database.events do
            local event=ledger.database.events[id]
            if event.kind=="open" or event.kind=="opendrop" then openID=event.id end
        end
        lastRevision=#ledger.database.events
        return table.concat({
            tostring(openID), tostring(loot.round or 0),
            tostring(loot.deadline or 0)
        }, ":")
    end
    local function resolveClaim(loot, name)
        local exact, short,ambiguous
        for id, claim in pairs(loot.claims or {}) do
            local character = claim.character
            if character == name then exact = id; break end
            local base = type(character) == "string" and character:match("^(.*)%-[^%-]+$")
            if base == name then
                if short then ambiguous=true else short = id end
            end
        end
        return exact or not ambiguous and short or nil
    end
    local function notice(key,message)
        if not notices[key] then notices[key]=true; report(message) end
    end
    local function observe(message)
        if not self.enabled or not ledger or offline() then return end
        local values, reason = addon.Client.Read("CHAT_MSG_SYSTEM", function() return message end)
        if not values then
            logged({result = "hidden by the game: " .. tostring(reason)})
            self:Disable()
            report("Roll hints paused: "..tostring(reason)..". Enter rolls manually; re-enable hints only when chat is readable.")
            return
        end
        local text = values[1]
        if type(text) ~= "string" or #text>512 then return end
        local name,value,low,high=parse(text)
        if not name then return end
        name = name:match("^%s*(.-)%s*$")
        name = addon.Client.SenderName(name) or name
        local read = {name = name, value = value, low = low, high = high}
        local function outcome(result)
            read.result = result
            logged(read)
            if changed then changed() end
        end
        local loot = ledger.state.loot
        if not loot or loot.stage ~= "rolling" then return outcome("read; no roll call is open") end
        local key = roundKey(loot)
        if self.round~=key then self.round=key; self.suggestions={}; notices={} end
        if low~=1 or high~=100 or not value or value<1 or value>100 then
            notice("range","Roll hint ignored: only /roll 1-100 is supported.")
            return outcome("ignored: only /roll 1-100 counts")
        end
        local now=addon.Client.Clock()
        if now>=loot.deadline or now<loot.deadline-30 then
            notice("deadline","Roll hint ignored: outside the current call. Enter only a valid observed roll.")
            return outcome("ignored: outside the roll call")
        end
        local id = resolveClaim(loot, name)
        if not id or not loot.claims[id].active or not loot.pending[id] then
            return outcome("ignored: not called in this roll")
        end
        if loot.roundRolls[id] then
            notice("recorded:"..id,"Roll hint ignored: that player's score is already recorded.")
            return outcome("ignored: score already recorded")
        end
        local previous = self.suggestions[id]
        if previous and previous.round == key then
            notice("repeat:"..id,"Re-roll hint ignored: the first observed score is retained.")
            return outcome("ignored: rolled again; first roll kept")
        end
        self.suggestions[id] = {character = loot.claims[id].character, value = value, round = key}
        outcome("read: suggested score for " .. loot.claims[id].character)
    end

    frame:SetScript("OnEvent", function(_, event, message)
        if event == "CHAT_MSG_SYSTEM" then
            local ok, reason = pcall(observe, message)
            if not ok then
                self:Disable()
                report("Roll hints paused: " .. tostring(reason) .. "; enter the roll manually.")
            end
        end
    end)

    function self:IsEnabled()
        return self.enabled
    end
    function self:SetOnChange(callback)
        changed = callback
    end
    -- persist=false leaves the saved setting alone; a group test never changes it.
    function self:SetEnabled(enabled, persist)
        addon.Check(type(enabled) == "boolean", "Roll suggestion setting must be on or off")
        if persist == nil then persist = not addon.Practice.Networked(ledger) end
        if enabled == self.enabled then return true end
        if enabled then
            addon.Check(ledger,"Local ledger unavailable; enter rolls manually")
            addon.Check(not offline(), "TEST MODE: roll suggestions are disabled")
            local format,why=addon.Client.Read("RANDOM_ROLL_RESULT",function() return RANDOM_ROLL_RESULT end)
            addon.Check(format,why)
            parse=parser(format[1])
            local ok, reason = pcall(frame.RegisterEvent, frame, "CHAT_MSG_SYSTEM")
            if not ok then
                report("CHAT_MSG_SYSTEM unavailable; manual roll entry remains available.")
                return false, tostring(reason)
            end
            self.enabled = true
            if persist then addon.Preferences.SetRollSuggestions(true) end
            report("Roll suggestions enabled. Localized chat parsing is UNVERIFIED; confirm every score manually.")
        else
            self.enabled = false
            local ok, reason = pcall(frame.UnregisterEvent, frame, "CHAT_MSG_SYSTEM")
            self.suggestions = {}
            if persist then addon.Preferences.SetRollSuggestions(false) end
            if not ok then
                report("Roll suggestions disabled locally; event unregister failed: " .. tostring(reason))
            else
                report("Roll suggestions disabled; manual roll entry remains available.")
            end
            if changed then changed() end
        end
        return true
    end
    function self:For(loot, character)
        if not self.enabled or not ledger or offline() or not loot or loot.stage ~= "rolling" then return nil end
        local now=addon.Client.Clock()
        if now>=loot.deadline or now<loot.deadline-30 then return nil end
        local id = resolveClaim(loot, character)
        local suggestion = id and self.suggestions[id]
        if not suggestion or suggestion.round ~= roundKey(loot) or not loot.pending[id]
            or not loot.claims[id].active or loot.roundRolls[id] then return nil end
        return suggestion
    end
    function self:Reset()
        self.suggestions = {}
        self.round=nil; notices={}
        lastDatabase,lastRevision,openID=nil,0,0
        if changed then changed() end
    end
    function self:Disable()
        return self:SetEnabled(false)
    end
    -- The roll lines read so far, oldest first (copies; at most LOG_LIMIT).
    function self:Log()
        return addon.Copy(self.log)
    end
    -- After a ledger context change: offline practice turns hints off as before; a group test turns them on
    -- for the test only; leaving the test restores the saved setting without writing it.
    function self:Context()
        self.log = {}
        if offline() then return self:Disable() end
        self:Reset()
        if addon.Practice.Networked(ledger) then
            self.testing = true
            if not self.enabled then
                local ok, result, why = pcall(self.SetEnabled, self, true, false)
                if not ok or not result then
                    report("Roll hints unavailable in this test: " .. tostring(ok and why or result)
                        .. ". Enter rolls manually.")
                end
            end
        elseif self.testing then
            self.testing = nil
            local wanted = addon.Preferences.RollSuggestionsEnabled() == true
            if self.enabled ~= wanted then pcall(self.SetEnabled, self, wanted, false) end
        end
    end

    if ledger and addon.Preferences.RollSuggestionsEnabled() then
        local ok,result=pcall(self.SetEnabled,self,true)
        if not ok or not result then
            addon.Preferences.SetRollSuggestions(false)
            report("Saved roll hints could not start: "..tostring(result).."; enter rolls manually.")
        end
    end
    return self
end

addon.RollCapture = RollCapture
