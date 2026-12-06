-- SPDX-License-Identifier: Apache-2.0
-- Original bounded item/choice protocol. Shows players their DKP but never writes balances or numeric rolls
-- to the ledger.
local _, addon = ...
local Participation = {}
Participation.__index = Participation
local Check = addon.Check
local stages = {collect=true, rolling=true, ready=true, disenchant=true, awarded=true, disenchanted=true,
    bidding=true}
-- Blind-auction bid replies. ok, trial and pass are counted; the others are not.
local BID_RESULTS = {ok=true, trial=true, pass=true, low=true, high=true, closed=true, unknown=true,
    ineligible=true, stale=true, removed=true}
local BID_RETRY_HISTORY = 16
-- Bid sequences start from the server clock (seconds x 1000) so a /reload never reuses an old number.
-- Below 1e14 so tostring prints every value exactly.
local MAX_BID_SEQUENCE = 99999999999999
-- Group DKP lists ("D") are never split into transport chunks: each part fits one addon message.
local BALANCE_PACKET_LIMIT, BALANCE_PART_LIMIT, BALANCE_LIMIT = 240, 64, 999999
-- These bid replies carry the bidder's current DKP; the others may not.
local BALANCE_RESULTS = {ok=true, trial=true, pass=true, low=true, high=true, ineligible=true, removed=true}
-- Officer-council answer replies. Only ok means the Loot Master's ledger has the answer.
local COUNCIL_RESULTS = {ok=true, closed=true, stale=true, refused=true}
local COUNCIL_ANSWERS = {ms="Main spec", os="Off spec", pass="Pass"}
-- A council popup notice is good for four minutes and the host repeats it every two; a follower refuses
-- anything dated more than five minutes ahead.
local COUNCIL_LIFE, COUNCIL_REFRESH, COUNCIL_HORIZON = 240, 120, 300

local function openIndex(ledger)
    for i = #ledger.database.events, 1, -1 do
        local kind = ledger.database.events[i].kind
        if kind == "open" or kind == "opendrop" then return i end
    end
end

local function number(text, minimum, maximum)
    local value = tonumber(text)
    addon.Integer(value, "Protocol integer", minimum)
    Check(not maximum or value <= maximum, "Protocol integer out of range")
    return value
end

local function pack(fields)
    for i, value in ipairs(fields) do
        fields[i] = tostring(value)
        Check(not fields[i]:find("[|%c]"), "Protocol field contains a delimiter/control character")
    end
    local message = table.concat(fields, "|")
    Check(#message <= 4096, "Popup message exceeds the safe reassembly limit")
    return message
end

local function unpackMessage(message)
    Check(type(message) == "string" and #message <= 4096 and not message:find("%c"),
        "Malformed popup message")
    local fields = {}
    for value in (message .. "|"):gmatch("(.-)|") do fields[#fields + 1] = value end
    Check(fields[1] == "4", "Unsupported popup protocol; everyone must install the same addon version")
    return fields
end

-- roster (optional) lists the group's characters; the Loot Master's client uses it to tell each bidder
-- their DKP. Until DKP is known, the popup allows Pass but not an amount bid.
function Participation.New(actor, clock, send, member, view, roll, notice, roster, guildMember)
    local self = setmetatable({
        actor=actor, clock=clock, send=send, member=member, guildMember=guildMember, roll=roll, roster=roster,
        rates={}, revision=0, attempted={}, receipts={}, sequence=0, bidSequence=0, bidSeen={}, bidLatest={},
        answerSequence=0, answerSeen={},
        balanceSerial=0, notice=notice or function(message) error(message,0) end
    }, Participation)
    -- Remember what the popup shows (an item offer or a blind auction) so a refresh redraws the same thing.
    self.view = function(p) self.shown = p; view(p) end
    return self
end

function Participation:Off()
    self.ledger, self.following, self.session, self.remoteSession, self.current = nil, nil, nil, nil, nil
    self.revision, self.attempted, self.rates = 0, {}, {}
    self.recipients = nil
    self.lastLoot, self.lastOpen, self.completed = nil, nil, nil
    self.delivery, self.receipts, self.sequence = nil, {}, 0
    self.auction, self.bid, self.lastAuction, self.bidSeen, self.bidLatest = nil, nil, nil, {}, {}
    self.council, self.answer, self.lastCouncil, self.answerSeen, self.councilSent = nil, nil, nil, {}, nil
    self.holding = nil
    self.wallet, self.balancesSent, self.balanceSerial = nil, nil, 0
    self.view(nil)
end

-- What the Loot Master last said this player has, for the auction on screen. nil when unknown.
function Participation:Wallet()
    local w, b = self.wallet, self.auction
    if w and b and w.session == b.session and w.open == b.open then return w end
end

-- The next Publish sends the DKP list again even if nothing changed (for players who joined or reloaded).
function Participation:ResendBalances()
    self.balancesSent = nil
end

-- Redraws whatever the popup last showed (an offer or an auction).
function Participation:Refresh()
    if self.shown then self.view(self.shown) end
end

-- Updates to an earlier item offer must not replace a blind auction or council item that is on screen.
function Participation:ShowOffer(p)
    if self.shown and (self.shown.auction or self.shown.council) then self:Refresh() else self.view(p) end
end

-- True when the popup already knows a later item from this Loot Master than open.
function Participation:Newer(session, open)
    for _, known in ipairs({self.current or false, self.auction or false, self.council or false}) do
        if known and known.session == session and known.open > open then return true end
    end
    return false
end

function Participation:Follow(character)
    addon.Text(character, "Exact Loot Master full name")
    self:Off()
    self.following = character
end

function Participation:Host(ledger)
    Check(not ledger.guildLock, ledger.guildLock or "Guild records are read-only")
    addon.Rules.RequireRole(ledger.state, ledger.actor, "lootmasters")
    Check(ledger.actor == self.actor, "Host identity mismatch")
    self:Off()
    self.ledger, self.following = ledger, self.actor
    self.session = self.clock() .. "-" .. math.random(1, 1000000000)
    self.remoteSession = self.session
end

function Participation:Send(target, fields)
    local message = pack(fields)
    if target == self.actor then self:Receive(self.actor, message)
    else self.send(target, message) end
end

function Participation:Publish()
    local ledger = self.ledger
    Check(ledger and self.session, "Enable host on the authoritative Loot Master's client first")
    Check(not ledger.guildLock, ledger.guildLock or "Guild records are read-only")
    addon.Rules.RequireRole(ledger.state, ledger.actor, "lootmasters")
    local loot = ledger.state.loot
    local last = ledger.database.events[#ledger.database.events]
    local open
    if loot then
        for i = #ledger.database.events, 1, -1 do
            if ledger.database.events[i].kind == "open" or ledger.database.events[i].kind=="opendrop" then open = i; break end
        end
        self.lastLoot, self.lastOpen, self.completed = addon.Copy(loot), open, nil
    elseif self.lastLoot then
        if last and (last.kind=="award" or last.kind=="disenchant" or last.kind=="progression") then
            local completed = self.lastLoot
            local character = last.data.character
            if last.kind=="progression" then
                character = ledger.database.events[ledger.state.plans[last.data.plan].entry].data.character
            end
            completed.winnerCharacter = character
            completed.winner = ledger.state.awards[last.id].account
            completed.stage = last.kind=="disenchant" and "disenchanted" or "awarded"
            self.completed = {loot=completed,open=self.lastOpen,award=last.id}
        end
        self.lastLoot, self.lastOpen = nil, nil
    end
    if self.completed and last and (last.kind=="reverse" or last.kind=="repair")
        and last.data.award==self.completed.award then self.completed=nil end
    if not loot and self.completed then loot,open=self.completed.loot,self.completed.open end
    local offered = loot and loot.offers or {}
    local recipients = {}
    for id, offer in pairs(offered) do recipients[offer.character] = id end
    for character in pairs(self.recipients or {}) do
        if not recipients[character] then
            if self.member(character) then
                self:Send(character, {"4","X",self.session,#ledger.database.events})
            end
        end
    end
    self.recipients = recipients
    for character, id in pairs(recipients) do
        if not self.member(character) then
            self.notice("Popup not delivered; character left the readable group: " .. character)
        else
            local a, offer, claim = ledger.state.accounts[id], offered[id], loot.claims[id]
            local called = loot.stage == "rolling" and loot.pending[id] and claim
                and claim.active and not loot.roundRolls[id]
            local winner = loot.winnerCharacter or
                (loot.winner and loot.claims[loot.winner] and loot.claims[loot.winner].character) or "-"
            local recent, recentID = nil, 0
            for awardID, award in pairs(ledger.state.awards) do
                if award.account==id and not award.reversed and awardID>recentID then
                    recent, recentID = award, awardID
                end
            end
            self:Send(character, {
                "4","O",self.session,open,#ledger.database.events,loot.item,loot.need,loot.greed,
                addon.Rules.Balance(a),addon.Rules.Priority(a,loot.need),offer.mode,loot.stage,
                loot.round or 0,loot.deadline or 0,called and "yes" or "no",
                claim and (claim.active and claim.mode or "pass") or "none",self.clock()+90,
                loot.winner and (loot.winner==id and "winner" or "notwinner") or "unresolved",winner,
                loot.ruleset == "confirmed-v2" and (loot.greedPriority == "full-first-v1" and "confirmed3" or "confirmed2")
                    or loot.membershipPolicy and (loot.rot and "rot" or "floor")
                    or loot.needResolution=="balance-v1" and "balance" or "roll",
                next(a.needs) and "yes" or "no", recent and recent.item or 0, recent and recent.cost or 0,
                self.receipts[character] and self.receipts[character].open==open
                    and self.receipts[character].sequence or 0
            })
        end
    end
    self:PublishAuction()
    self:PublishCouncil()
end

-- An officer-council item is offered to the whole group; each player answers main spec, off spec or pass.
-- Answers aren't secret, but this notice carries only the item. "closed" is sent once when the item ends.
function Participation:PublishCouncil()
    local ledger = self.ledger
    local loot = ledger.state.loot
    local c = self.lastCouncil
    if loot and loot.council and loot.stage == "collect" then
        c = {open=openIndex(ledger), item=loot.item, state="open",
            guildPolicy=loot.council.guildPolicy,mainSpecFirst=loot.council.mainSpecFirst}
        self.lastCouncil = c
    elseif c then
        self.lastCouncil = nil
        c.state = "closed"
    else
        return
    end
    local now = self.clock()
    self.councilSent = now
    local fields={"4","C",self.session,c.open,#ledger.database.events,c.item,now+COUNCIL_LIFE,c.state}
    if c.guildPolicy then fields[9],fields[10]=c.guildPolicy,c.mainSpecFirst and "yes" or "no" end
    self:Broadcast(fields)
end

-- Group-wide state message (target false = the whole party or raid). The host never shows itself the popup.
function Participation:Broadcast(fields)
    self.send(false, pack(fields))
end

-- A blind auction is offered to the whole group: no per-player invitation, and bid amounts never travel
-- in this message. "closed" is sent once when bidding ends so open popups stop taking bids.
function Participation:PublishAuction()
    local ledger = self.ledger
    local loot = ledger.state.loot
    local now = self.clock()
    local a = self.lastAuction
    if loot and loot.auction and loot.stage == "bidding" then
        a = {open=openIndex(ledger), item=loot.item, minimum=loot.auction.minimum, deadline=loot.deadline,
            window=loot.auction.window, rule=loot.auction.rule, state="open", profile=loot.auction.profile,
            guildPolicy=loot.auction.guildPolicy,mainSpecFirst=loot.auction.mainSpecFirst,
            phase=loot.auction.profile=="pwb" and (loot.auction.version==2 and "open"
                or addon.Rulesets.FlexOpen(loot) and "flex" or "ms") or nil}
        self.lastAuction = a
    elseif a then
        self.lastAuction = nil
        a.state = "closed"
    else
        return
    end
    local fields={"4","B",self.session,a.open,#ledger.database.events,a.item,a.minimum,a.deadline,a.window,
        a.rule,math.max(now,a.deadline)+60,a.state}
    if a.profile=="pwb" then fields[13],fields[14]="pwb",a.phase end
    if a.guildPolicy then fields[15],fields[16]=a.guildPolicy,a.mainSpecFirst and "yes" or "no" end
    self:Broadcast(fields)
    if a.state == "open" then
        self:PublishBalances(a)
        self:PublishBidRemovals(a)
    else self.balancesSent = nil end
end

function Participation:PublishBidRemovals(a)
    local ledger = self.ledger
    if not ledger.auctionBids then return end
    local book = ledger.auctionBids:Book()
    for key, seen in pairs(self.bidSeen) do
        local sequence = self.bidLatest[key]
        local receipt = sequence and seen[sequence]
        if receipt and receipt.open == a.open
            and (receipt.result == "ok" or receipt.result == "trial" or receipt.result == "removed") then
            local id = ledger.state.characters[receipt.character]
            local account = id and ledger.state.accounts[id]
            if account and not book[id] then
                -- Keep retries invalidated too; an old acknowledgement must not resurrect a removed bid.
                receipt.result, receipt.detail = "removed", nil
                self:Send(receipt.sender, {"4","K",self.session,a.open,sequence,"removed",receipt.amount,
                    receipt.spec,addon.Rules.Balance(account)})
            end
        end
    end
end

-- While bidding is open, tells the group each present character's DKP so a popup can refuse a bid the
-- bidder can't afford before sending it. Standings are public already; bids never travel here, and the
-- Loot Master still checks every bid. Sent again only when a balance or the group changes.
function Participation:PublishBalances(a)
    if not self.roster then return end
    local s = self.ledger.state
    local read, names = pcall(self.roster)
    if not read or type(names) ~= "table" then return end
    local entries, seen = {}, {}
    for _, name in ipairs(names) do
        if type(name) == "string" then
            local character = addon.Rules.RegisteredName(s, name) or name
            local id = s.characters[character]
            local account = id and s.accounts[id]
            if account and not account.departed and not seen[character] and #character <= 60
                and not character:find("[=;|%c]") then
                seen[character] = true
                local balance = math.floor(addon.Rules.Balance(account))
                balance = math.max(-BALANCE_LIMIT, math.min(BALANCE_LIMIT, balance))
                entries[#entries + 1] = character .. "=" .. balance
            end
        end
    end
    if #entries == 0 then return end
    local signature = a.open .. ":" .. table.concat(entries, ";")
    if signature == self.balancesSent then return end
    self.balancesSent = signature
    self.balanceSerial = self.balanceSerial + 1
    -- Room for "|index|total|" with two digits each.
    local room = BALANCE_PACKET_LIMIT - #table.concat({"4","D",self.session,a.open,self.balanceSerial,""},"|") - 6
    local parts, current, size = {}, {}, 0
    for _, entry in ipairs(entries) do
        local extra = #entry + (#current > 0 and 1 or 0)
        if #current > 0 and size + extra > room then
            parts[#parts + 1] = table.concat(current, ";")
            current, size, extra = {}, 0, #entry
        end
        current[#current + 1], size = entry, size + extra
    end
    parts[#parts + 1] = table.concat(current, ";")
    Check(#parts <= BALANCE_PART_LIMIT, "Too many characters for the popup DKP list")
    for index, text in ipairs(parts) do
        self:Broadcast({"4","D",self.session,a.open,self.balanceSerial,index,#parts,text})
    end
end

function Participation:Invite(character, mode, checker, evidence)
    Check(self.ledger, "Enable host first")
    Check(self.member(character), "Invite only an exact, readable current group character")
    Check(mode == "need" or mode == "greed", "Approve need (legitimate main-spec) or greed (off-spec)")
    self.ledger:Execute("offer", {
        character=character,mode=mode,mainSpecNeed=mode=="need",duplicateTier=false,
        checker=checker,evidence=evidence
    })
    self:Publish()
end

function Participation:Receive(sender, message)
    if not self.ledger and sender ~= self.following then return end
    if not self.member(sender) then return end
    if self.guildMember and self.guildMember(sender) == false then return end
    if self.ledger and self.ledger.guildLock then return end
    local now = self.clock()
    if sender ~= self.actor then
        local rate = self.rates[sender]
        if not rate or now >= rate.start + 10 then rate={start=now,count=0}; self.rates[sender]=rate end
        rate.count = rate.count + 1
        Check(rate.count <= 80, "Popup message rate limit reached")
    end
    local f = unpackMessage(message)
    if f[2] == "R" then
        Check(#f == 6 and self.ledger and f[3] == self.session, "Wrong popup response session")
        local loot = self.ledger.state.loot
        Check(loot, "Popup item is no longer open")
        local _, id = addon.Rules.Member(self.ledger.state, sender)
        local offer = loot.offers and loot.offers[id]
        Check(offer and offer.character == sender, "Response has no approved invitation for this character")
        local open
        for i = #self.ledger.database.events, 1, -1 do
            if self.ledger.database.events[i].kind == "open" or self.ledger.database.events[i].kind=="opendrop" then open=i; break end
        end
        Check(number(f[4],1) == open, "Response belongs to an old item")
        Check(f[5] == offer.mode or f[5] == "pass", "Choice was not approved by the Loot Master")
        local sequence = number(f[6],1,1000000)
        local previous = self.receipts[sender]
        local function acknowledge(receipt)
            self:Send(sender, {"4","A",self.session,open,receipt.sequence,receipt.choice,receipt.revision})
        end
        if previous and previous.open==open and sequence<=previous.sequence then
            Check(sequence<previous.sequence or f[5]==previous.choice, "Conflicting duplicate choice sequence")
            acknowledge(previous)
            return
        end
        local claim = loot.claims[id]
        if claim and ((claim.active and claim.mode == f[5]) or (not claim.active and f[5] == "pass")) then
            local receipt={open=open,sequence=sequence,choice=f[5],revision=#self.ledger.database.events}
            self.receipts[sender]=receipt
            acknowledge(receipt)
            return
        end
        if f[5] == "pass" then
            self.ledger:Execute("pass", {character=sender,evidence="Player popup: explicit Pass from " .. sender})
        else
            local data = addon.Copy(offer)
            data.evidence = data.evidence .. "; player popup chose " .. f[5] .. " (" .. sender .. ")"
            self.ledger:Execute("claim", data)
        end
        local receipt={open=open,sequence=sequence,choice=f[5],revision=#self.ledger.database.events}
        self.receipts[sender]=receipt
        acknowledge(receipt)
        self:Publish()
        return
    end
    if f[2] == "Q" then
        -- A popup bid. It goes into the Loot Master's private bid book, exactly like a whispered bid.
        Check(#f == 7 and self.ledger and f[3] == self.session, "Wrong bid session")
        local open, amount, spec = number(f[4],1), number(f[5],0,999999), f[6]
        local sequence = number(f[7],1,MAX_BID_SEQUENCE)
        Check(spec == "ms" or spec == "os" or spec == "pass", "Invalid bid spec")
        Check(spec == "pass" or amount >= 1, "Invalid bid amount")
        local s, bids = self.ledger.state, self.ledger.auctionBids
        local character = addon.Rules.RegisteredName(s, sender) or sender
        local result, detail = "closed", nil
        local orderKey = sender .. ":" .. open
        local seen = self.bidSeen[orderKey]
        if not seen then
            seen = {}
            self.bidSeen[orderKey] = seen
        end
        local previous = seen[sequence]
        local duplicate = previous ~= nil
        if duplicate then
            if previous.character == character and previous.amount == amount and previous.spec == spec then
                result, detail = previous.result, previous.detail
            else
                result = "stale"
            end
        elseif sequence <= (self.bidLatest[orderKey] or 0) then
            result = "stale"
        else
            if bids and s.loot and s.loot.auction and s.loot.stage == "bidding" and open == openIndex(self.ledger) then
                result, detail = bids:Take(character, spec ~= "pass" and amount or nil, spec, "popup")
            end
            -- Only a bid the book actually handled becomes the latest; if Take raised, a retry runs it again.
            self.bidLatest[orderKey] = sequence
            seen[sequence] = {character=character, sender=sender, open=open, amount=amount,
                spec=spec, result=result, detail=detail}
            local kept = {}
            for oldSequence in pairs(seen) do kept[#kept + 1] = oldSequence end
            table.sort(kept)
            for i = 1, #kept - BID_RETRY_HISTORY do seen[kept[i]] = nil end
        end
        local id = s.characters[character]
        local balance = result == "high" and detail or (id and s.accounts[id] and addon.Rules.Balance(s.accounts[id])) or 0
        self:Send(sender, {"4","K",self.session,open,sequence,result,amount,spec,balance})
        if (result == "ok" or result == "trial" or result == "pass") and not duplicate then
            self.notice(result == "pass" and (character .. " passed in the popup; any earlier bid is withdrawn.")
                or ("Bid received from " .. character .. " (popup)."))
        end
        return
    end
    if f[2] == "M" then
        -- A popup answer for an officer-council item. Answers aren't secret: the Loot Master records it
        -- straight away, just like a typed answer in raid chat.
        Check(#f == 6 and self.ledger and f[3] == self.session, "Wrong council answer session")
        local open, answer = number(f[4],1), f[5]
        local sequence = number(f[6],1,MAX_BID_SEQUENCE)
        Check(COUNCIL_ANSWERS[answer], "Invalid council answer")
        local ledger = self.ledger
        local s = ledger.state
        local character = addon.Rules.RegisteredName(s, sender) or sender
        local key = sender .. ":" .. open
        local seen = self.answerSeen[key]
        local result, recorded
        if seen and sequence < seen.sequence then
            result = "stale"
        elseif seen and sequence == seen.sequence then
            result = seen.answer == answer and seen.result or "stale"
        else
            local loot = s.loot
            result = "closed"
            if loot and loot.council and loot.stage == "collect" and open == openIndex(ledger) then
                local id = s.characters[character]
                local existing = id and loot.council.answers[id]
                if existing and existing.character == character and existing.answer == answer then
                    result = "ok"
                else
                    local ok, reason = pcall(ledger.Execute, ledger, "councilanswer",
                        {character=character, answer=answer, source="popup"})
                    if ok then
                        result, recorded = "ok", true
                    else
                        result = "refused"
                        self.notice("Council answer from " .. character .. " not recorded: " .. tostring(reason))
                    end
                end
            end
            self.answerSeen[key] = {sequence=sequence, answer=answer, result=result}
        end
        self:Send(sender, {"4","N",self.session,open,sequence,answer,result})
        if recorded then
            self.notice("Council answer from " .. character .. ": " .. COUNCIL_ANSWERS[answer] .. " (popup).")
        end
        return
    end
    if sender ~= self.following then return end
    Check(f[3] and #f[3] <= 40 and f[3]:match("^%d+%-%d+$"), "Invalid host session")
    if self.remoteSession and f[3] ~= self.remoteSession then
        error("Loot Master session changed; follow the Loot Master again to accept it",0)
    end
    if f[2] == "B" then
        local custom=#f==16 and f[15]==addon.Rulesets.CUSTOM_POLICY and (f[16]=="yes" or f[16]=="no")
        Check(#f == 12 or (#f == 14 or custom) and f[13]=="pwb"
            and (f[14]=="ms" or f[14]=="flex" or f[14]=="open"), "Malformed auction popup")
        local b = {
            auction=true, session=f[3], open=number(f[4],1), revision=number(f[5],1), item=number(f[6],1),
            minimum=number(f[7],1,1000), deadline=number(f[8],1), window=number(f[9],10,120), rule=f[10],
            expires=number(f[11],1), state=f[12], profile=f[13], phase=f[14]
        }
        if custom then b.guildPolicy,b.mainSpecFirst=f[15],f[16]=="yes" end
        Check(b.rule == "full" or b.rule == "second", "Invalid auction price rule")
        Check(b.profile~="pwb" or b.rule=="full" and (custom and b.phase=="open"
            or not custom and b.minimum==10 and b.window==30), "Invalid silent-bid settings")
        Check(b.state == "open" or b.state == "closed", "Invalid auction state")
        Check(b.expires >= now and b.expires <= now + 300, "Expired or future-dated auction popup")
        local old = self.auction
        if old and old.session == b.session and old.open == b.open then
            if b.revision < old.revision or (old.state == "closed" and b.state == "open") then return end
        else
            self.bid = nil
        end
        self.remoteSession, self.auction = b.session, b
        -- An open auction pops up; a closing notice only updates an auction already on screen,
        -- and never covers the offer for a newer item.
        local shown = self.shown
        local newer = self.current and self.current.session == b.session and self.current.open > b.open
        if not newer and (b.state == "open" or (shown and shown.auction and shown.open == b.open)) then
            self.view(b)
        end
        return
    end
    if f[2] == "D" then
        Check(#f == 8 and #f[8] <= BALANCE_PACKET_LIMIT, "Malformed DKP list")
        local open, serial = number(f[4],1), number(f[5],1)
        local index, total = number(f[6],1,BALANCE_PART_LIMIT), number(f[7],1,BALANCE_PART_LIMIT)
        Check(index <= total, "Malformed DKP list")
        local mine
        for entry in (f[8] .. ";"):gmatch("(.-);") do
            local name, value = entry:match("^([^=]+)=(%-?%d+)$")
            Check(name and #name <= 60, "Malformed DKP list entry")
            value = number(value, -BALANCE_LIMIT, BALANCE_LIMIT)
            if addon.Rules.SameCharacter(name, self.actor) then mine = value end
        end
        local w = self.wallet
        if not w or w.session ~= f[3] or w.open ~= open then
            w = {session=f[3], open=open, serial=serial, parts={}, count=0, total=total}
            self.wallet = w
        elseif serial < w.serial then
            return
        elseif serial > w.serial then
            -- A newer list invalidates the old limit until this player's entry arrives.
            w.serial, w.parts, w.count, w.total, w.listed, w.missing = serial, {}, 0, total, nil, nil
            w.balance = nil
        end
        Check(total == w.total, "Malformed DKP list")
        if w.parts[index] then return end
        w.parts[index], w.count = true, w.count + 1
        if mine then w.balance, w.listed = mine, true end
        w.missing = w.count == w.total and not w.listed or nil
        if w.missing then w.balance = nil end
        self:Refresh()
        return
    end
    if f[2] == "K" then
        Check(#f == 9, "Malformed bid acknowledgement")
        local open, sequence, result = number(f[4],1), number(f[5],1,MAX_BID_SEQUENCE), f[6]
        local amount, balance = number(f[7],0,999999), number(f[9])
        Check(BID_RESULTS[result], "Invalid bid result")
        local d = self.bid
        if not d or d.session ~= f[3] or d.open ~= open or d.sequence ~= sequence then return end
        Check(amount == d.amount and f[8] == d.spec, "Acknowledgement differs from your bid")
        if d.result == "removed" and result ~= "removed" then return end
        d.status = (result == "ok" or result == "trial" or result == "pass") and "confirmed" or "refused"
        d.result, d.balance = result, balance
        if BALANCE_RESULTS[result] then
            local w = self.wallet
            if not w or w.session ~= f[3] or w.open ~= open then
                w = {session=f[3], open=open, serial=0, parts={}, count=0}
                self.wallet = w
            end
            w.balance, w.missing = balance, nil
        end
        self:Refresh()
        return
    end
    if f[2] == "C" then
        local custom=#f==10 and f[9]==addon.Rulesets.CUSTOM_POLICY and (f[10]=="yes" or f[10]=="no")
        Check(#f == 8 or custom, "Malformed council popup")
        local c = {council=true, session=f[3], open=number(f[4],1), revision=number(f[5],1),
            item=number(f[6],1), expires=number(f[7],1), state=f[8]}
        if custom then c.guildPolicy,c.mainSpecFirst=f[9],f[10]=="yes" end
        Check(c.state == "open" or c.state == "closed", "Invalid council state")
        Check(c.expires >= now and c.expires <= now + COUNCIL_HORIZON, "Expired or future-dated council popup")
        local old = self.council
        if old and old.session == c.session and old.open == c.open then
            if c.revision < old.revision or (old.state == "closed" and c.state == "open") then return end
        elseif old and old.session == c.session and old.open > c.open then
            return
        else
            self.answer = nil
        end
        self.remoteSession, self.council = c.session, c
        -- An open council pops up; a closing notice only updates the council already on screen,
        -- and never covers a newer item.
        local shown = self.shown
        if not self:Newer(c.session, c.open)
            and (c.state == "open" or (shown and shown.council and shown.open == c.open)) then
            self.view(c)
        end
        return
    end
    if f[2] == "N" then
        Check(#f == 7, "Malformed council answer acknowledgement")
        local open, sequence, result = number(f[4],1), number(f[5],1,MAX_BID_SEQUENCE), f[7]
        Check(COUNCIL_ANSWERS[f[6]] and COUNCIL_RESULTS[result], "Invalid council acknowledgement")
        local d = self.answer
        if not d or d.session ~= f[3] or d.open ~= open or d.sequence ~= sequence then return end
        Check(f[6] == d.answer, "Acknowledgement differs from your answer")
        -- A late reply still counts, so an answer marked unconfirmed becomes confirmed when it arrives.
        d.status, d.result = result == "ok" and "confirmed" or "refused", result
        self:Refresh()
        return
    end
    if f[2] == "A" then
        Check(#f==7, "Malformed choice acknowledgement")
        local open, sequence, revision=number(f[4],1),number(f[5],1,1000000),number(f[7],1)
        Check(f[6]=="need" or f[6]=="greed" or f[6]=="pass", "Invalid acknowledged choice")
        local d=self.delivery
        if not d or not self.current or self.current.open~=open or d.session~=f[3]
            or d.open~=open or d.sequence~=sequence then return end
        Check(f[6]==d.choice and revision>=d.revision, "Acknowledgement differs from submitted choice")
        d.status,d.recordedRevision="confirmed",revision
        self:ShowOffer(self.current)
        return
    end
    if f[2] == "X" then
        Check(#f == 4, "Malformed item closure")
        local revision = number(f[4],0)
        if revision < self.revision then return end
        self.remoteSession, self.revision, self.current, self.delivery = f[3], revision, nil, nil
        if not (self.shown and (self.shown.auction or self.shown.council)) then self.view(nil) end
        return
    end
    Check(f[2] == "O" and #f == 24, "Malformed item offer")
    local p = {
        session=f[3],open=number(f[4],1),revision=number(f[5],1),item=number(f[6],1),
        need=number(f[7],0,100),greed=number(f[8],0,100),balance=number(f[9]),
        group=number(f[10],1,5),allowed=f[11],stage=f[12],round=number(f[13],0),
        deadline=number(f[14],0),called=f[15]=="yes",choice=f[16],expires=number(f[17],0),result=f[18],
        winner=f[19]~="-" and f[19] or nil,needResolution=f[20],
        weeklyNeed=f[21]=="yes",recentItem=number(f[22],0),recentCost=number(f[23],0),
        lastSequence=number(f[24],0,1000000)
    }
    Check((p.allowed=="need" or p.allowed=="greed") and stages[p.stage], "Invalid offer eligibility/stage")
    Check(f[15]=="yes" or f[15]=="no", "Invalid call flag")
    Check(p.needResolution=="balance" or p.needResolution=="roll"
        or p.needResolution=="floor" or p.needResolution=="rot" or p.needResolution=="confirmed2"
        or p.needResolution=="confirmed3","Invalid Need resolution policy")
    Check(p.choice=="none" or p.choice=="need" or p.choice=="greed" or p.choice=="pass", "Invalid choice")
    Check(f[21]=="yes" or f[21]=="no", "Invalid weekly Need status")
    Check(p.recentItem>0 or p.recentCost==0, "Invalid recent award summary")
    Check(p.result=="winner" or p.result=="notwinner" or p.result=="unresolved", "Invalid result")
    Check(#f[19]<=120 and f[19]:match("%S") and not f[19]:find("[|%c]"), "Invalid winner character")
    Check((p.winner~=nil)==(p.result~="unresolved"), "Winner character/result mismatch")
    Check(not (p.stage=="ready" or p.stage=="awarded" or p.stage=="disenchanted") or p.winner,
        "Resolved item must name its recipient")
    Check(not p.winner or p.stage=="ready" or p.stage=="awarded" or p.stage=="disenchanted",
        "Winner cannot be declared before resolution")
    Check(p.expires >= now and p.expires <= now+90, "Expired or future-dated popup")
    if p.revision < self.revision or (not self.current and p.revision == self.revision) then return end
    local previous = self.current
    p.safeToRoll = previous and previous.open==p.open and
        (previous.stage=="collect" or previous.safeToRoll or previous.round<p.round) or false
    if not self.current or self.current.open ~= p.open then
        self.attempted, self.delivery, self.sequence = {}, nil, 0
    end
    self.sequence=math.max(self.sequence,p.lastSequence)
    self.remoteSession, self.revision, self.current = p.session,p.revision,p
    self.view(p)
    if p.stage=="rolling" and p.called and now < p.deadline then
        if p.safeToRoll then self:Roll()
        elseif not previous then
            self.notice("You joined during a roll call, so there's no automatic reroll. Ask the Loot Master to check your first roll.")
        end
    end
end

function Participation:Choose(choice)
    local p = self.current
    Check(p and self.clock() < p.expires, "No current popup; ask the Loot Master to Publish")
    Check(self.member(self.following), "Loot Master is no longer in the readable group")
    Check(not self.delivery or self.delivery.status~="sending",
        "Your choice is waiting for the Loot Master to confirm; wait for the retry or tell the Loot Master")
    Check((choice=="pass" and (p.stage=="collect" or p.stage=="rolling" or p.stage=="ready"))
        or (p.stage=="collect" and self:RecordedChoice()=="none" and choice==p.allowed),
        "Choice unavailable; contact the Loot Master for a correction")
    self.sequence=self.sequence+1
    Check(self.sequence<=1000000, "Choice sequence exhausted; contact LM")
    local now=self.clock()
    self.delivery={session=p.session,open=p.open,choice=choice,sequence=self.sequence,
        revision=p.revision,status="sending",attempts=0,nextRetry=now,expires=math.min(p.expires,now+30)}
    self:RetryChoice()
end

function Participation:RetryChoice()
    local d=self.delivery
    d.attempts,d.nextRetry=d.attempts+1,self.clock()+8
    local ok,reason=pcall(function()
        self:Send(self.following, {"4","R",d.session,d.open,d.choice,d.sequence})
    end)
    if not ok then
        d.status="failed"
        self:ShowOffer(self.current)
        error(reason,0)
    end
    self:ShowOffer(self.current)
end

function Participation:Tick()
    self:TickCouncil()
    self:TickAnswer()
    self:TickBid()
    local d,p=self.delivery,self.current
    if not d or d.status~="sending" then return end
    local now=self.clock()
    local allowed=p and (p.stage=="collect" or d.choice=="pass"
        and (p.stage=="rolling" or p.stage=="ready"))
    if not p or now>=d.expires or now>=p.expires or not allowed
        or d.attempts>=3 and now>=d.nextRetry then
        d.status="unconfirmed"
        self:ShowOffer(p)
        self.notice("The Loot Master didn't confirm your choice. Nothing was passed or awarded for you; tell the Loot Master so they can fix it.")
        return
    end
    if now<d.nextRetry then return end
    local readable,present=pcall(self.member,self.following)
    if not readable or not present then
        d.status="failed"
        self:ShowOffer(p)
        error(readable and "Loot Master left the readable group; choice NOT confirmed" or present,0)
    end
    self:RetryChoice()
end

function Participation:RecordedChoice()
    local p,d=self.current,self.delivery
    if not p then return nil end
    if d and d.status=="confirmed" and d.recordedRevision>=p.revision then return d.choice end
    return p.choice
end

function Participation:DeliveryText()
    local d=self.delivery
    if not d then return "Not sent yet." end
    if d.status=="confirmed" then
        return "The Loot Master has it ("..d.choice..", entry "..d.recordedRevision
            .."); a later correction can still change it."
    end
    if d.status=="sending" then
        return "Sending "..d.choice..", waiting for the Loot Master (try "..d.attempts.." of 3)."
    end
    return "Not confirmed ("..d.status.."): tell the Loot Master. Running out of time is not a Pass."
end

function Participation:Roll()
    local p = self.current
    Check(p and self.member(self.following) and p.stage=="rolling" and p.called
        and self.clock() < math.min(p.deadline,p.expires), "No roll call is open for you")
    Check(p.safeToRoll, "Joined mid-call; reconcile the original roll with LM instead of rerolling")
    local key = p.session .. ":" .. p.open .. ":" .. p.round
    if self.attempted[key] then return false end
    self.attempted[key] = true
    self.roll()
    return true
end

-- Blind auction: one secret bid (or Pass) to the Loot Master. A newer bid replaces the older one.
function Participation:Bid(amount, spec)
    local b, now = self.auction, self.clock()
    Check(b and b.state == "open" and now < b.deadline and now < b.expires, "Bidding is closed for this item")
    Check(self.member(self.following), "Loot Master is no longer in the readable group")
    local d = self.bid
    Check(not (d and d.open == b.open and d.status == "sending"),
        "Your last bid is still waiting for the Loot Master; wait a moment")
    Check(spec == "ms" or spec == "os" or spec == "pass", "Choose main spec, off spec or Pass")
    if spec == "pass" then
        amount = 0
    else
        Check(type(amount) == "number" and amount % 1 == 0 and amount >= b.minimum and amount <= 999999,
            "Bid a whole number of DKP, at least " .. b.minimum)
        local w = self:Wallet()
        Check(w and w.balance ~= nil, "Wait for your DKP; ask the Loot Master to press Publish")
        Check(w.balance >= b.minimum, "You have " .. w.balance .. " DKP, below the " .. b.minimum
            .. " DKP minimum bid; you can only Pass")
        Check(amount <= w.balance, "You have " .. w.balance .. " DKP; bid at most " .. w.balance)
    end
    self.bidSequence = math.max(self.bidSequence + 1, math.floor(now) * 1000)
    Check(self.bidSequence <= MAX_BID_SEQUENCE, "Bid sequence exhausted; whisper the Loot Master your bid")
    self.bid = {session=b.session, open=b.open, amount=amount, spec=spec, sequence=self.bidSequence,
        status="sending", attempts=0, nextRetry=now, expires=math.min(b.expires, b.deadline + 10)}
    self:RetryBid()
end

function Participation:RetryBid()
    local d = self.bid
    d.attempts, d.nextRetry = d.attempts + 1, self.clock() + 8
    local ok, reason = pcall(function()
        self:Send(self.following, {"4","Q",d.session,d.open,d.amount,d.spec,d.sequence})
    end)
    if not ok then
        d.status = "failed"
        self:Refresh()
        error(reason, 0)
    end
    self:Refresh()
end

function Participation:TickBid()
    local d, b = self.bid, self.auction
    if not d or d.status ~= "sending" then return end
    local now = self.clock()
    if not b or b.open ~= d.open or b.session ~= d.session or b.state ~= "open" or now >= d.expires
        or d.attempts >= 3 and now >= d.nextRetry then
        d.status = "unconfirmed"
        self:Refresh()
        self.notice("The Loot Master didn't confirm your bid. Whisper the Loot Master your bid instead.")
        return
    end
    if now < d.nextRetry or now >= b.deadline then return end
    local readable, present = pcall(self.member, self.following)
    if not readable or not present then
        d.status = "failed"
        self:Refresh()
        error(readable and "Loot Master left the readable group; bid NOT confirmed" or present, 0)
    end
    self:RetryBid()
end

-- The player's own bid, in plain words. Only this player's popup shows it.
function Participation:BidText()
    local d, b = self.bid, self.auction
    if not d or not b or d.open ~= b.open or d.session ~= b.session then return "You haven't bid." end
    local what = d.spec == "pass" and "Pass"
        or (d.amount .. " DKP, " .. (d.spec == "os" and "off spec" or "main spec"))
    if d.status == "sending" then
        return "Sending your bid (" .. what .. "), waiting for the Loot Master (try " .. d.attempts .. " of 3)."
    elseif d.status == "confirmed" then
        if d.result == "pass" then return "The Loot Master has your Pass." end
        return "The Loot Master has your bid: " .. what
            .. (d.result == "trial" and " (trial: counted as off spec)." or ".")
    elseif d.status == "refused" then
        if d.result == "removed" then
            return "The Loot Master removed your bid. You have no bid recorded; bid again before the deadline or contact them."
        end
        if d.result == "low" then return "Not counted: the minimum bid is " .. b.minimum .. " DKP." end
        if d.result == "high" then return "Not counted: you have only " .. d.balance .. " DKP." end
        if d.result == "closed" then return "Not counted: bidding was already closed." end
        if d.result == "stale" then return "Not counted: an older or conflicting bid retry was ignored; your latest accepted bid remains." end
        if d.result == "ineligible" then return "Not counted: this spec is not eligible in the current phase. Ask the Loot Master to check." end
        return "Not counted: you aren't a current member. Talk to the Loot Master."
    end
    return "Not confirmed: whisper the Loot Master your bid instead."
end

-- Officer council: the player answers main spec, off spec or pass. A later answer replaces the earlier one
-- until the item is awarded; the Loot Master's ledger records each one.
function Participation:Answer(answer)
    local c, now = self.council, self.clock()
    Check(c and c.state == "open" and now < c.expires, "The council isn't taking answers for this item")
    Check(COUNCIL_ANSWERS[answer], "Answer main spec, off spec or pass")
    Check(self.member(self.following), "Loot Master is no longer in the readable group")
    local d = self.answer
    Check(not (d and d.session == c.session and d.open == c.open and d.status == "sending"),
        "Your last answer is still waiting for the Loot Master; wait a moment")
    self.answerSequence = math.max(self.answerSequence + 1, math.floor(now) * 1000)
    Check(self.answerSequence <= MAX_BID_SEQUENCE, "Answer sequence exhausted; type ms, os or pass in raid chat")
    self.answer = {session=c.session, open=c.open, answer=answer, sequence=self.answerSequence,
        status="sending", attempts=0, nextRetry=now}
    self:RetryAnswer()
end

function Participation:RetryAnswer()
    local d = self.answer
    d.attempts, d.nextRetry = d.attempts + 1, self.clock() + 8
    local ok, reason = pcall(function()
        self:Send(self.following, {"4","M",d.session,d.open,d.answer,d.sequence})
    end)
    if not ok then
        d.status = "failed"
        self:Refresh()
        error(reason, 0)
    end
    self:Refresh()
end

function Participation:TickAnswer()
    local d, c = self.answer, self.council
    if not d or d.status ~= "sending" then return end
    local now = self.clock()
    -- While the game holds addon messages (a boss fight), the answer waits in the queue; retries wait too.
    if self.holding then d.nextRetry = math.max(d.nextRetry, now + 8); return end
    if not c or c.open ~= d.open or c.session ~= d.session then
        d.status = "unconfirmed"
        return
    end
    if c.state ~= "open" or now >= c.expires then
        d.status, d.result = "refused", "closed"
        self:Refresh()
        return
    end
    if d.attempts >= 3 and now >= d.nextRetry then
        d.status = "unconfirmed"
        self:Refresh()
        self.notice("The Loot Master didn't confirm your answer. Type ms, os or pass in raid chat instead.")
        return
    end
    if now < d.nextRetry then return end
    local readable, present = pcall(self.member, self.following)
    if not readable or not present then
        d.status = "failed"
        self:Refresh()
        error(readable and "Loot Master left the readable group; answer NOT confirmed" or present, 0)
    end
    self:RetryAnswer()
end

-- The Loot Master repeats an open council notice so players who join late or reload still get the popup.
function Participation:TickCouncil()
    local c = self.ledger and self.lastCouncil
    if not c or c.state ~= "open" or self.clock() < (self.councilSent or 0) + COUNCIL_REFRESH then return end
    self:PublishCouncil()
end

-- The player's own council answer, in plain words.
function Participation:AnswerText()
    local d, c = self.answer, self.council
    if not d or not c or d.open ~= c.open or d.session ~= c.session then return "You haven't answered." end
    local what = COUNCIL_ANSWERS[d.answer]
    if d.status == "sending" then
        if self.holding then
            return "Your answer (" .. what .. ") is waiting: the game holds addon messages during the fight."
        end
        return "Sending " .. what .. ", waiting for the Loot Master (try " .. d.attempts .. " of 3)."
    elseif d.status == "confirmed" then
        return "The Loot Master has your answer: " .. what .. "."
    elseif d.status == "refused" then
        if d.result == "closed" then return "Not recorded: the council had already closed this item." end
        if d.result == "stale" then
            return "Not recorded: an older or conflicting retry was ignored; your latest recorded answer stands."
        end
        return "Not recorded: the Loot Master couldn't take it. Type ms, os or pass in raid chat."
    end
    return "Not confirmed: type ms, os or pass in raid chat instead."
end

addon.Participation = Participation
