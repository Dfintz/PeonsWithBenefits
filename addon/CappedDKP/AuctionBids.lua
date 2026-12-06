-- SPDX-License-Identifier: Apache-2.0
-- Original CappedDKP code: the Loot Master's private bid book for a blind auction. Whispered, popup and
-- typed bids wait here, in memory only, until the Loot Master records them once bidding time is over.
-- Nothing here writes to the records by itself, and the addon never answers a whisper in chat.
local _, addon = ...
local AuctionBids = {}
local Check, Read, R = addon.Check, addon.Client.Read, addon.Rules
local SPECS = {ms = "ms", main = "ms", os = "os", off = "os"}

-- "50", "bid 50", "50 os", "os 50", "bid 50 ms" or "pass". Anything else is ordinary chat and is ignored.
function AuctionBids.Parse(text)
    if type(text) ~= "string" or #text > 64 or text:find("[%c|]") then return nil end
    local words = {}
    for word in text:lower():gmatch("%S+") do
        words[#words + 1] = word
        if #words > 3 then return nil end
    end
    if #words == 1 and words[1] == "pass" then return {pass = true} end
    if words[1] == "bid" then table.remove(words, 1) end
    if #words == 0 or #words > 2 then return nil end
    local amount, spec
    for _, word in ipairs(words) do
        if not amount and word:match("^%d+$") and #word <= 6 then amount = tonumber(word)
        elseif not spec and SPECS[word] then spec = SPECS[word]
        else return nil end
    end
    if not amount then return nil end
    return {amount = amount, spec = spec or "ms"}
end

-- The same checks the records apply, so the Loot Master sees why a bid would not count before recording.
local function valid(s, loot, bid)
    local a, id = R.Member(s, bid.character)
    Check(bid.amount >= loot.auction.minimum, "bid below the minimum of " .. loot.auction.minimum .. " DKP")
    Check(bid.amount <= R.Balance(a), "bid " .. bid.amount .. " DKP but has " .. R.Balance(a) .. " DKP")
    Check(bid.spec == "os" or R.CanNeed(s, a), "is a trial and can bid off spec only")
    if addon.Policy and addon.Policy.Active(s) then addon.Policy.RequirePaid(s, id, loot.run) end
    return id
end

function AuctionBids.New(ledger, status, report)
    local self = {book = {}, issues = {}, sequence = 0}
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
    local function now() return ledger.clock() end
    local function authorize()
        Check(status.canWrite, "Client writes are unavailable")
        R.RequireRole(ledger.state, ledger.actor, "lootmasters")
        if ledger.writeGuard then ledger.writeGuard("bids", {}) end
        R.ActiveWeek(ledger.state, now())
    end
    -- Whispered and popup bids are only taken while this PC may record them.
    local function accepting()
        if not status.canWrite or not R.RoleSource(ledger.state, ledger.actor, "lootmasters") then return false end
        if ledger.writeGuard and not pcall(ledger.writeGuard, "bids", {}) then return false end
        return true
    end
    function self:Reset()
        self.book, self.issues, notices = {}, {}, {}
        database, open, context = nil, nil, nil
    end
    -- The bids for the item now in bidding, or an empty book and nil when no bidding is open.
    function self:Book()
        local loot = ledger.state and ledger.state.loot
        if not loot or not loot.auction or loot.stage ~= "bidding" then
            if next(self.book) or database then self:Reset() end
            return self.book, nil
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
        if loot.auction.profile == "pwb" then self.book = loot.bidBook or {} end
        return self.book, loot
    end
    function self:Count()
        local count = 0
        for _ in pairs(self:Book()) do count = count + 1 end
        return count
    end
    -- Highest first, main spec before off spec. The list is for the Loot Master only; it is never published.
    function self:List()
        local list = {}
        for id, bid in pairs(self:Book()) do
            list[#list + 1] = {id = id, character = bid.character, amount = bid.amount, spec = bid.spec,
                source = bid.source, order = bid.order}
        end
        table.sort(list, function(a, b)
            local loot=ledger.state.loot
            if a.spec ~= b.spec and not (loot and loot.auction and loot.auction.mainSpecFirst==false) then
                return a.spec == "ms"
            end
            if a.amount ~= b.amount then return a.amount > b.amount end
            return a.character < b.character
        end)
        return list
    end
    -- One bid per account; the latest wins. Returns a status: ok, trial (taken as off spec), pass, low,
    -- high, closed or unknown, plus the stored bid or the bidder's DKP for "high".
    function self:Take(character, amount, spec, source)
        Check(addon.Auction.SOURCES[source], "Bid source must be whisper, popup or manual")
        local book, loot = self:Book()
        if not loot then return "closed" end
        local pwb = loot.auction.profile == "pwb"
        if (source ~= "manual" or pwb) and (not accepting() or now() >= loot.deadline) then return "closed" end
        local s = ledger.state
        local id = s.characters[character]
        local a = id and s.accounts[id]
        if not a or a.departed then return "unknown" end
        if pwb then
            if spec ~= "pass" then
                if type(amount) ~= "number" or amount % 1 ~= 0 or amount < loot.auction.minimum then return "low" end
                if amount > R.Balance(a) then return "high", R.Balance(a) end
                local ok, why = pcall(addon.Rulesets.BidEligible, s, loot, character, spec)
                if not ok then
                    report("Bid not accepted from " .. character .. ": " .. tostring(why))
                    return "ineligible"
                end
            end
            ledger:Execute("bidreceipt", {character = character, amount = amount, spec = spec, source = source})
            local current = self:Book()
            notify()
            return spec == "pass" and "pass" or "ok", current[id]
        end
        if spec == "pass" then
            book[id] = nil
            notify()
            return "pass"
        end
        if type(amount) ~= "number" or amount % 1 ~= 0 or amount < loot.auction.minimum then return "low" end
        local balance = R.Balance(a)
        if amount > balance then return "high", balance end
        local result = "ok"
        if spec ~= "os" and not R.CanNeed(s, a) then spec, result = "os", "trial" end
        self.sequence = self.sequence + 1
        book[id] = {character = character, amount = amount, spec = spec == "os" and "os" or "ms",
            source = source, order = self.sequence}
        notify()
        return result, book[id]
    end
    -- The Loot Master types a bid. It works after the timer too, for bids told by voice or a late whisper.
    function self:Add(character, amount, spec)
        authorize()
        Check(spec == "ms" or spec == "os", "Choose main spec (ms) or off spec (os)")
        local registered = R.RegisteredName(ledger.state, character)
        Check(registered, "Unregistered character: " .. tostring(character))
        local result, detail = self:Take(registered, amount, spec, "manual")
        Check(result ~= "closed", "Bidding is not open for this item")
        Check(result ~= "unknown", registered .. " is not a current member")
        Check(result ~= "low", "The minimum bid is " .. (ledger.state.loot.auction.minimum) .. " DKP")
        Check(result ~= "high", registered .. " has only " .. tostring(detail) .. " DKP")
        Check(result ~= "ineligible", "This character/spec is not eligible in the current bidding phase")
        return result, detail
    end
    function self:Remove(id)
        authorize()
        local book, loot = self:Book()
        Check(book[id], "That bid is gone; select it again")
        if loot.auction.profile == "pwb" then
            ledger:Execute("bidreceipt", {character = book[id].character, spec = "pass", source = "manual"})
            self:Book()
            notify()
            return
        end
        book[id] = nil
        notify()
    end
    -- Records the checked bids. Bids that would not count are left out and listed, never guessed.
    function self:Record(checker, evidence)
        authorize()
        local _, loot = self:Book()
        Check(loot, "Open bidding first")
        Check(now() >= loot.deadline, "Wait until bidding time is over")
        if loot.auction.profile == "pwb" then
            local count = self:Count()
            local id = ledger:Execute("confirmbids", {checker = checker, evidence = evidence})
            self:Reset()
            notify()
            return id, count, {}
        end
        local bids, dropped = {}, {}
        for _, bid in ipairs(self:List()) do
            local ok, why = pcall(valid, ledger.state, loot, bid)
            if ok then
                bids[#bids + 1] = {character = bid.character, amount = bid.amount, spec = bid.spec, source = bid.source}
            else
                dropped[#dropped + 1] = bid.character .. " " .. tostring(why)
            end
        end
        local id = ledger:Execute("bids", {bids = bids, checker = checker, evidence = evidence})
        if #dropped > 0 then report("Left out of the bids: " .. table.concat(dropped, "; ") .. ".") end
        self:Reset()
        notify()
        return id, #bids, dropped
    end
    function self:SetOnChange(callback)
        changed = callback
    end
    -- The second result marks a degraded intake so the UI keeps "Add bid" prominent.
    function self:Status()
        if addon.Practice.Offline(ledger) then
            return "Whispered and popup bids are off in test mode; add each bid with Add bid."
        end
        if self.unavailable or next(self.issues) then
            return "Some whispers can't be read: add those bids with Add bid. Nothing was guessed.", true
        end
        return "Bids: whisper 50, 50 os or pass; or use the popup."
    end
    local function observe(event, message, sender)
        local loot = ledger.state and ledger.state.loot
        if event ~= "CHAT_MSG_WHISPER" or not loot or not loot.auction or loot.stage ~= "bidding"
            or addon.Practice.Offline(ledger) or not accepting() then return end
        self:Book()
        local values, why = Read(event, function() return message, sender end)
        if not values or type(values[1]) ~= "string" or type(values[2]) ~= "string" then
            self.issues.whisper = true
            notice("whisper", "Whispered bids unavailable: " .. (why or "unreadable message or sender")
                .. ". Use Add bid; no bid was guessed.")
            notify()
            return
        end
        local bid = AuctionBids.Parse(values[1])
        if not bid then return end
        local character = addon.ChatClaims.SenderCharacter(ledger.state, values[2])
        if not character then
            notice("sender", "Whispered bid ignored: the sender is not one registered character. Check and use Add bid.")
            return
        end
        if addon.Client.GuildMember(character) == false then
            notice("guild", "Whispered bid ignored: the sender is not in this guild.")
            return
        end
        local roster = addon.Client.GroupRosterSnapshot()
        if not roster.complete then
            self.issues.roster = true
            notice("roster", "Whispered bid ignored: the group list can't be read right now. Use Add bid.")
            notify()
            return
        end
        local inGroup = false
        for _, name in ipairs(roster.characters) do if name == character then inGroup = true end end
        if not inGroup then
            notice("group:" .. character, "Whispered bid from " .. character .. " ignored: not in your group.")
            return
        end
        local result, detail = self:Take(character, bid.amount, bid.pass and "pass" or bid.spec, "whisper")
        -- Amounts stay in the bid list, not in chat output, so a shared screen does not give them away.
        if result == "ok" or result == "trial" then
            report("Bid received from " .. character .. (result == "trial" and " (trial: counted as off spec)." or "."))
        elseif result == "pass" then
            report(character .. " passed; any earlier bid is withdrawn.")
        elseif result == "low" then
            notice("low:" .. character, "Bid from " .. character .. " is below the minimum; not counted.")
        elseif result == "high" then
            notice("high:" .. character, "Bid from " .. character .. " is more than their " .. tostring(detail)
                .. " DKP; not counted.")
        elseif result == "closed" then
            notice("closed:" .. character, "Bid from " .. character .. " came after bidding time; "
                ..(loot.auction.profile=="pwb" and "Silent bids are locked, including manual entries."
                    or "add it by hand if you accept it."))
        end
    end
    if not addon.SafeRegisterEvent(frame, "CHAT_MSG_WHISPER", "whispered auction bids") then
        self.unavailable = true
        report("Whispered bids: CHAT_MSG_WHISPER unavailable; use Add bid.")
    end
    frame:SetScript("OnEvent", function(_, event, message, sender)
        local ok, why = pcall(observe, event, message, sender)
        if not ok then
            self.issues.observer = true
            notice("observer", "Whispered bid skipped: " .. tostring(why) .. ". Use Add bid.")
            notify()
        end
    end)
    ledger.auctionBids = self
    return self
end

addon.AuctionBids = AuctionBids
