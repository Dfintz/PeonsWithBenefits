-- SPDX-License-Identifier: Apache-2.0
-- Original code. Cooperative hand-over of the ledger writer role. The current writer offers the ledger to a
-- registered Loot Master on another account; that client confirms its replica is identical to the writer's
-- journal and accepts; only then does the writer record the `handover` event, whose rules (another account,
-- a loot master or the leader as target) the ledger itself enforces. Writing is paused while an offer is open,
-- so the journal cannot move under the receiver. A client becomes the writer only by accepting that exact
-- offer, never because a message told it so. This extends the object defined in Sync.lua.
local _, addon = ...
local Check = addon.Check
local Rules = addon.Rules
local Sync = addon.Sync
local V = Sync.Valid
local clip, whole, isName, isHead, isId = V.Clip, V.Whole, V.Name, V.Head, V.Id

Sync.HANDOVER_TTL = 300
Sync.HANDOVER_MAX_TTL = 900
Sync.ACCEPT_GRACE = 600

local function mayWrite(s, character)
    return Rules.RoleSource(s, character, "lootmasters") or Rules.RoleSource(s, character, "leader")
end

-- Writer side. Only the hosting client can offer, and only while nothing is open that the receiver would
-- inherit half-finished; the real handover rule is run first so a refusal costs nothing.
function Sync:OfferHandover(target, reason)
    Check(not self.practice(), "Practice mode never communicates")
    Check(self.store.mode == "host", "Only the client that hosts the ledger can hand it over")
    if self.blocked then error("Sync is paused: " .. tostring(self.blocked.reason), 0) end
    if self.offer then
        error("A handover to " .. self.offer.to .. " is already pending. Cancel it with /cdkp sync cancel first.", 0)
    end
    Check(isName(target), "Name the new writer by full character name")
    Check(target ~= self.me, "Choose another character; this client already records")
    reason = addon.Text(reason, "Reason")
    Check(#reason <= 200, "The reason can have at most 200 characters")
    local s = self.ledger.state
    Check(s.config, "Set up the guild before handing the ledger over")
    Check(not s.loot, "Finish or cancel the current item before handing the ledger over")
    Check(self:PendingApprovals() == 0, "Wait for the pending remote approvals to finish or expire first")
    local count, head, ready = self:Position()
    Check(ready and head, "Wait until the local chain has been computed")
    local ok, err = pcall(self.ledger.Preview, self.ledger, "handover", {to = target, reason = reason})
    Check(ok, "The ledger rules refuse this handover: " .. clip(err, 160))
    local offer = {id = self.token(), to = target, n = count, h = head, expires = self.clock() + Sync.HANDOVER_TTL,
        reason = reason}
    -- Filed first, so a reply that arrives while the send is still running finds its offer.
    self.offer = offer
    local sent, why = self:Transmit(target, "hoffer", {id = offer.id, n = count, h = head, to = target,
        reason = reason, e = offer.expires})
    if not sent then
        if self.offer == offer then self.offer = nil end
        error("Could not reach " .. target .. ": " .. tostring(why), 0)
    end
    if self.offer == offer then
        self:Log("Offered the ledger to " .. target .. " at event " .. count)
        self:Alert("info", "Handover offered to " .. target .. ". Writing is paused until they answer;"
            .. " cancel with /cdkp sync cancel." .. (self.online(target) == false and " (" .. target
            .. " appears to be offline.)" or ""))
    end
    self:Changed()
    return offer.id
end

function Sync:CancelHandover()
    local offer = self.offer
    Check(offer, "There is no pending handover to cancel")
    self.offer = nil
    self:Transmit(offer.to, "hcancel", {id = offer.id})
    self:Log("Cancelled the handover offer to " .. offer.to)
    self:Alert("info", "Handover to " .. offer.to .. " cancelled; writing resumed.")
    self:Changed()
    return true
end

-- Receiver side. Accepting is a promise to become the writer when the handover event arrives, so it runs
-- every check the writer's client will run: same journal position, same head, and the handover rule itself
-- evaluated on this replica as if the writer had recorded it.
function Sync:AcceptHandover()
    Check(not self.practice(), "Practice mode never communicates")
    local offer = self.incomingOffer
    Check(offer, "There is no handover offer to accept")
    Check(offer.expires > self.clock(), "This offer has expired; ask " .. offer.from .. " to offer it again")
    Check(self.store.mode == "follow", "Follow the current writer before accepting: /cdkp sync follow <character>")
    Check(self:IsSource(offer.from), offer.from .. " is not the ledger writer this client follows")
    if self.blocked then error("Sync is paused: " .. tostring(self.blocked.reason), 0) end
    local count, head, ready = self:Position()
    Check(ready and head, "Wait until the local chain has been computed")
    Check(count >= offer.n, "This replica is behind the writer (" .. count .. " of " .. offer.n
        .. " events). Pull first: /cdkp sync pull")
    Check(self.chain:HeadAt(offer.n) == offer.h, "This replica's journal differs from the writer's at event "
        .. offer.n .. ". Do not accept; ask the leader to review")
    Check(count == offer.n, "The writer recorded more events since this offer; ask them to offer it again")
    local ok, err = pcall(self.ledger.Preview, self.ledger, "handover", {to = self.me, reason = offer.reason},
        offer.from)
    Check(ok, "The ledger rules refuse this handover on your replica: " .. clip(err, 160))
    local store = self.store
    local accepted = {id = offer.id, from = offer.from, n = offer.n, h = offer.h,
        expires = offer.expires + Sync.ACCEPT_GRACE}
    store.accepted = accepted
    local sent, why = self:Transmit(offer.from, "haccept", {id = offer.id, n = offer.n, h = offer.h})
    if not sent then
        if store.accepted == accepted then store.accepted = nil end
        error("Could not reach " .. offer.from .. ": " .. tostring(why), 0)
    end
    -- On a synchronous transport the handover may already have arrived and made this client the writer.
    if self.incomingOffer == offer and store.mode == "follow" then
        offer.accepted = true
        self:Log("Accepted the ledger from " .. offer.from .. " at event " .. offer.n)
        self:Alert("info", "Accepted. You become the writer when " .. offer.from .. " records the handover.")
    end
    self:Changed()
    return true
end

function Sync:DeclineHandover(why)
    local offer = self.incomingOffer
    Check(offer, "There is no handover offer to decline")
    why = type(why) == "string" and why:match("%S") and clip(why, 120) or "declined by the receiver"
    self.incomingOffer = nil
    local store = self.store
    if store.accepted and store.accepted.id == offer.id then store.accepted = nil end
    self:Transmit(offer.from, "hnack", {id = offer.id, why = why})
    self:Log("Declined the ledger from " .. offer.from .. ": " .. why)
    self:Changed()
    return true
end

-- Receiver side. Hard failures this client can see for itself are answered at once so the writer does not
-- sit paused; a replica that is merely behind cannot judge its own role yet and leaves that to Accept.
function Sync.handlers.hoffer(self, sender, m)
    local shaped = isId(m.id) and whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h) and isName(m.to)
        and type(m.reason) == "string" and m.reason:match("%S") and #m.reason <= 200 and whole(m.e, 0, 4e9)
    if not shaped then return self:Drop("malformed") end
    if m.to ~= self.me then return self:Drop("misaddressed") end
    if not self:IsWriter(sender) then return self:Drop("not-writer") end
    local held = self.incomingOffer
    if held and held.id == m.id and held.from == sender then return end
    local function refuse(why)
        self:Transmit(sender, "hnack", {id = m.id, why = why})
        self:Alert("warn", "Declined the ledger handover offered by " .. sender .. ": " .. why)
    end
    local now = self.clock()
    if m.e <= now then return refuse("expired") end
    if m.e > now + Sync.HANDOVER_MAX_TTL then return refuse("ttl") end
    if self.store.mode == "host" then return refuse("mode") end
    local s, count = self.ledger.state, #self.ledger.database.events
    if self.chain:Ready() and count >= m.n then
        if self.chain:HeadAt(m.n) ~= m.h then return refuse("fork") end
        if count > m.n then return refuse("stale") end
        local mine = s.characters[self.me]
        if not mine or mine == s.characters[sender] then return refuse("account") end
        if not mayWrite(s, self.me) then return refuse("role") end
    end
    local store = self.store
    if store.accepted and store.accepted.id ~= m.id then store.accepted = nil end
    local reason = clip(m.reason, 200)
    self.incomingOffer = {id = m.id, from = sender, n = m.n, h = m.h, expires = m.e, reason = reason, at = now}
    self:Log(sender .. " offered the ledger at event " .. m.n)
    self:Alert("info", sender .. " offers to hand the ledger over to you at event " .. m.n .. " (" .. reason
        .. "). Review it with /cdkp sync handover, then accept or decline.")
    self:Changed()
end

-- Writer side. Idempotent: it acts only on the pending offer it made, so a repeated or late message changes
-- nothing. If anything moved since the offer, the offer is withdrawn instead of recording a stale handover.
function Sync.handlers.haccept(self, sender, m)
    if not (isId(m.id) and whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h)) then return self:Drop("malformed") end
    local offer = self.offer
    if not offer or offer.id ~= m.id or sender ~= offer.to or offer.expires <= self.clock() then return end
    if m.n ~= offer.n or m.h ~= offer.h then
        return self:Alert("warn", sender .. " accepted a different journal position than the one offered; ignored")
    end
    local count, head, ready = self:Position()
    if self.blocked or not ready or count ~= offer.n or head ~= offer.h then
        self.offer = nil
        self:Transmit(sender, "hcancel", {id = offer.id})
        self:Log("Withdrew the handover offer to " .. sender .. ": the ledger changed or sync is paused")
        self:Alert("error", "Handover to " .. sender .. " withdrawn because the ledger changed or sync is paused."
            .. " Writing resumed once sync is healthy.")
        self:Changed()
        return
    end
    self:Register(sender)
    self.override = "handover"
    local ok, err = pcall(self.ledger.Execute, self.ledger, "handover", {to = offer.to, reason = offer.reason})
    self.override = nil
    if not ok then
        if self.offer == offer then self.offer = nil end
        self:Transmit(sender, "hcancel", {id = offer.id})
        self:Log("Handover to " .. sender .. " failed: " .. clip(err, 120))
        self:Alert("error", "Handover to " .. sender .. " failed: " .. clip(err, 160) .. " Writing resumed.")
        self:Changed()
        return
    end
    self:Log("Handed the ledger over to " .. sender .. " at event " .. offer.n)
    self:Changed()
end

function Sync.handlers.hnack(self, sender, m)
    if not isId(m.id) then return self:Drop("malformed") end
    local offer = self.offer
    if not offer or offer.id ~= m.id or sender ~= offer.to then return end
    local why = type(m.why) == "string" and m.why:match("%S") and clip(m.why, 120) or "declined"
    self.offer = nil
    self:Log(sender .. " did not take the ledger: " .. why)
    self:Alert("warn", sender .. " did not take the ledger: " .. why .. ". Writing resumed.")
    self:Changed()
end

function Sync.handlers.hcancel(self, sender, m)
    if not isId(m.id) then return self:Drop("malformed") end
    local held, store = self.incomingOffer, self.store
    local accepted = store.accepted
    local changed = false
    if held and held.id == m.id and held.from == sender then
        self.incomingOffer, changed = nil, true
    end
    if accepted and accepted.id == m.id and accepted.from == sender then
        store.accepted, changed = nil, true
    end
    if changed then
        self:Log(sender .. " withdrew the handover offer")
        self:Alert("info", sender .. " withdrew the handover offer.")
        self:Changed()
    end
end

-- An offer is good only while the journal stands where it was offered; once it has moved on, or the time is
-- up, it is dropped on both sides, and the writer's pause lifts.
function Sync:ExpireHandover(now)
    local changed = false
    local offer = self.offer
    if offer and offer.expires <= now then
        self.offer = nil
        self:Transmit(offer.to, "hcancel", {id = offer.id})
        self:Log("The handover offer to " .. offer.to .. " expired unanswered")
        self:Alert("warn", offer.to .. " did not answer the handover offer. Writing resumed.")
        changed = true
    end
    local count = #self.ledger.database.events
    local held = self.incomingOffer
    if held and (held.expires <= now or count > held.n) then
        self.incomingOffer, changed = nil, true
    end
    local accepted = self.store.accepted
    if accepted and (accepted.expires <= now or count > accepted.n) then
        self.store.accepted, changed = nil, true
    end
    if changed then self:Changed() end
end
