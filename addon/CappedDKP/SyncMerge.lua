-- SPDX-License-Identifier: Apache-2.0
-- Original code. The one narrow exception to "a different journal is never merged": a Loot Master whose
-- journal forked from the writer's can offer the last few account-level changes it recorded. The writer
-- never copies the other journal. It checks that the offer sits on its own chain, refuses the whole offer if
-- any unsynced event is not a plain account-level record, and then re-records each change itself, as itself,
-- through the same ledger rules, with a provenance note naming who recorded it first. Awards and anything
-- tied to a run, a drop or an open item are never imported, and neither are shared-rule changes. Identity
-- and the offer are not signed: the game server names the sender, so this is an auditable record and not a
-- proof, and GitHub stays authoritative. This extends the object defined in Sync.lua.
local _, addon = ...
local Check = addon.Check
local Rules, Wire, Chain = addon.Rules, addon.Wire, addon.Chain
local Sync = addon.Sync
local V = Sync.Valid
local clip, whole, isName, isHead, isId, isKind, isList = V.Clip, V.Whole, V.Name, V.Head, V.Id, V.Kind, V.List

Sync.PROPOSAL_EVENTS = 25
Sync.PROPOSAL_TTL = 3600
Sync.MAX_PROPOSALS = 8

-- The only data fields copied out of an offered event, and whether the writer may record it without a tap.
-- Identity mappings are written automatically when nothing else touched the same account since the fork; a
-- change to points or to which account a character belongs to always waits for the writer's one tap.
local IMPORTABLE = {
    adjust = {fields = {"character", "amount", "reason"}, optional = {"checker"}},
    battletag = {fields = {"character", "tag", "reason"}, auto = true},
    discord = {fields = {"character", "id", "reason"}, auto = true},
    discordname = {fields = {"character", "name", "reason"}, auto = true},
    alt = {fields = {"id", "character", "spec"}}
}

-- Writer events that change what an account is, as opposed to what it earned.
local CONFLICTS = {
    battletag = true, discord = true, discordname = true, alt = true, depart = true, returned = true,
    account = true, rosteradd = true
}

local REFUSAL = {
    mode = "is not the ledger writer; offer the changes to the writer's client",
    role = "accepts offers only from a Loot Master or the guild leader",
    busy = "is still hashing its journal; try again in a moment",
    base = "holds a different journal further back than the last " .. Sync.PROPOSAL_EVENTS
        .. " events; reconcile through the GitHub ledger",
    kind = "cannot import every unsynced record (awards, runs and shared rules never merge); reconcile through the GitHub ledger",
    actor = "cannot import a record that another character made",
    shape = "cannot read one of the offered records",
    queue = "already holds too many offers; they must review some first",
    rejected = "declined these changes",
    have = "already holds every one of these records"
}

local function find(list, id)
    for _, item in ipairs(list) do
        if item.id == id then return item end
    end
end

local function describe(kind, data)
    if kind == "adjust" then
        return string.format("%s: %+d DKP (%s)", clip(data.character, 40), data.amount, clip(data.reason, 80))
    elseif kind == "battletag" then return "BattleTag mapping for " .. clip(data.character, 40)
    elseif kind == "discord" then return "Discord ID mapping for " .. clip(data.character, 40)
    elseif kind == "discordname" then return "Discord name for " .. clip(data.character, 40)
    elseif kind == "alt" then return clip(data.character, 40) .. " linked as an alt of " .. clip(data.id, 40) end
    return clip(kind, 24)
end

-- Returns the whitelisted data and whether it may be recorded without a tap, or nil and the refusal code.
local function clean(event, sender)
    local spec = IMPORTABLE[event.kind]
    if not spec then return nil, "kind" end
    if event.actor ~= sender then return nil, "actor" end
    local data = {}
    for _, key in ipairs(spec.fields) do
        local value = event.data[key]
        local good
        if key == "amount" then good = whole(value, -1e6, 1e6)
        else good = type(value) == "string" and #value <= 300 and value:match("%S") and not value:find("[%c|]") end
        if not good then return nil, "shape" end
        data[key] = value
    end
    for _, key in ipairs(spec.optional or {}) do
        local value = event.data[key]
        if value ~= nil then
            if type(value) ~= "string" or #value > 300 or not value:match("%S") or value:find("[%c|]") then
                return nil, "shape"
            end
            data[key] = value
        end
    end
    return data, spec.auto == true
end

-- Heads of the offered events this journal already holds as provenance notes, so a repeat changes nothing.
local function recorded(self)
    local seen = {}
    for _, event in ipairs(self.ledger.database.events) do
        local note = type(event.data) == "table" and event.data.imported
        if type(note) == "table" and type(note.head) == "string" then seen[note.head] = true end
    end
    return seen
end

-- Answers are best-effort: a change that was recorded or declined must not read as failed because the
-- courtesy reply could not be sent (transport off, proposer left the group).
local function tell(self, target, fields)
    local ok, sent, why = pcall(self.Transmit, self, target, "dres", fields)
    if ok then return sent, why end
    return nil, sent
end

local function reply(self, sender, id, ok, why, extra)
    local fields = {id = id, ok = ok, why = why}
    for key, value in pairs(extra or {}) do fields[key] = value end
    return tell(self, sender, fields)
end

local function owner(s, name)
    if type(name) ~= "string" then return nil end
    return s.characters[name] or (s.accounts[name] and name) or nil
end

-- True when any change the writer recorded since the fork concerns the same account's identity or membership.
local function overlaps(self, item, forkAt)
    local s = self.ledger.state
    local target = owner(s, item.data.character) or owner(s, item.data.id)
    if not target then return true end
    local events = self.ledger.database.events
    for index = forkAt, #events do
        local event = events[index]
        if CONFLICTS[event.kind] and type(event.data) == "table" then
            for _, key in ipairs({"character", "id", "account"}) do
                if owner(s, event.data[key]) == target then return true end
            end
        end
    end
    return false
end

local function makeRoom(self)
    local list = self.proposals
    if #list < Sync.MAX_PROPOSALS then return true end
    for index, proposal in ipairs(list) do
        if proposal.status ~= "pending" then
            table.remove(list, index)
            return true
        end
    end
    return false
end

local function summary(items)
    local lines = {}
    for index, item in ipairs(items) do lines[index] = describe(item.kind, item.data) end
    return lines
end

-- Peer side: offers the last few events of a journal that forked from the writer's.
function Sync:Propose()
    Check(not self.practice(), "Practice mode never communicates")
    Check(self.store.mode == "follow", "Follow the ledger writer first: /cdkp sync follow| and the writer's full name")
    Check(self.blocked and self.blocked.fork, "Nothing to offer: this journal has not diverged from the writer's")
    local s = self.ledger.state
    Check(Rules.RoleSource(s, self.me, "lootmasters") or Rules.RoleSource(s, self.me, "leader"),
        "Only a Loot Master or the guild leader can offer changes")
    local target = self:Target()
    Check(target, "No writer is known; use /cdkp sync follow| and the writer's full name")
    local count, _, ready = self:Position()
    Check(ready, "Wait until the local chain has been computed")
    local events = self.ledger.database.events
    local first, list, bytes = math.max(0, count - Sync.PROPOSAL_EVENTS), {}, 0
    for index = first + 1, count do
        local encoded, text = pcall(Wire.Encode, events[index])
        Check(encoded, "Could not read the local journal for an offer")
        bytes = bytes + #text + 1
        list[#list + 1] = events[index]
    end
    Check(bytes <= Sync.BATCH_BYTES, "The unsynced events are too large to offer over chat; reconcile through the GitHub ledger")
    local id = self.token()
    local sent, why = self:Transmit(target, "dprop", {id = id, n = first, prev = self.chain:HeadAt(first), events = list})
    Check(sent, "Could not reach " .. target .. ": " .. tostring(why))
    self.proposalOut = {id = id, target = target, at = self.clock(), count = #list, status = "sent"}
    self:Alert("info", "Sent your last " .. #list .. " journal events to " .. target
        .. "; they review only the plain account-level changes their journal lacks. You will be told what they decide.")
    self:Changed()
    return true
end

function Sync.handlers.dprop(self, sender, m)
    local shaped = isId(m.id) and whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.prev) and isList(m.events)
        and #m.events >= 1 and #m.events <= Sync.PROPOSAL_EVENTS
    if not shaped then return self:Drop("malformed") end
    for index, event in ipairs(m.events) do
        if not (type(event) == "table" and event.version == addon.Ledger.EVENT_VERSION and isKind(event.kind) and type(event.data) == "table"
            and isName(event.actor) and whole(event.time, 0, 4e9) and event.id == m.n + index) then
            return self:Drop("malformed")
        end
    end
    self.proposals = self.proposals or {}
    local key = sender .. "|" .. m.id
    for _, proposal in ipairs(self.proposals) do
        if proposal.key == key then
            return reply(self, sender, m.id, proposal.status ~= "rejected", proposal.status == "rejected" and "rejected" or nil,
                {done = proposal.status ~= "pending" or nil})
        end
    end
    if self.store.mode ~= "host" then return reply(self, sender, m.id, false, "mode") end
    local s = self.ledger.state
    if not (Rules.RoleSource(s, sender, "lootmasters") or Rules.RoleSource(s, sender, "leader")) then
        return reply(self, sender, m.id, false, "role")
    end
    if not self.chain:Ready() then return reply(self, sender, m.id, false, "busy") end
    if self.chain:HeadAt(m.n) ~= m.prev then return reply(self, sender, m.id, false, "base") end
    local ok, _, heads = pcall(Chain.Extend, m.prev, m.events)
    if not ok then return self:Drop("malformed") end
    local first
    for index = 1, #m.events do
        if self.chain:HeadAt(m.n + index) ~= heads[index] then
            first = index
            break
        end
    end
    if not first then return reply(self, sender, m.id, true, "have", {done = true}) end
    local seen, items = recorded(self), {}
    for index = first, #m.events do
        local event = m.events[index]
        local data, flag = clean(event, sender)
        if not data then return reply(self, sender, m.id, false, flag, {k = event.kind}) end
        if not seen[heads[index]] then
            items[#items + 1] = {id = event.id, kind = event.kind, data = data, actor = event.actor,
                time = event.time, head = heads[index], status = "pending", auto = flag}
        end
    end
    if #items == 0 then return reply(self, sender, m.id, true, "have", {done = true}) end
    for index = #self.proposals, 1, -1 do
        local older = self.proposals[index]
        if older.from == sender and older.status == "pending" then table.remove(self.proposals, index) end
    end
    if not makeRoom(self) then return reply(self, sender, m.id, false, "queue") end
    local now, forkAt, overlap, auto = self.clock(), m.n + first, false, true
    for _, item in ipairs(items) do
        if overlaps(self, item, forkAt) then overlap = true end
        if not item.auto then auto = false end
    end
    local proposal = {id = m.id, key = key, from = sender, at = now, expires = now + Sync.PROPOSAL_TTL,
        items = items, lines = summary(items), overlap = overlap, status = "pending", applied = 0}
    self.proposals[#self.proposals + 1] = proposal
    reply(self, sender, m.id, true, nil, {n = #items})
    if auto and not overlap and not self.blocked and not self.offer then
        local done, err = pcall(self.ApplyProposal, self, proposal.id, sender)
        if done then return end
        self:Alert("warn", "Could not record the identity changes offered by " .. sender .. " automatically: "
            .. clip(err, 120) .. " Review them with /cdkp sync proposals.")
    else
        self:Alert("info", sender .. " offers " .. #items .. " change" .. (#items == 1 and "" or "s")
            .. " recorded while out of sync. Review them with /cdkp sync proposals.")
    end
    self:Changed()
end

-- Writer side: re-records every pending change in order and stops at the first one the rules refuse, so a
-- later change never lands without the earlier one it may depend on.
function Sync:ApplyProposal(id, from)
    Check(not self.practice(), "Practice mode never communicates")
    local proposal = find(self.proposals or {}, id)
    Check(proposal and (from == nil or proposal.from == from), "No offer " .. tostring(id))
    Check(proposal.status == "pending", "Offer " .. proposal.id .. " was already " .. proposal.status)
    Check(self.store.mode == "host", "Only the ledger writer can record these changes; run /cdkp sync host on the writer's client")
    Check(not self.blocked, "Sync is paused (" .. tostring(self.blocked and self.blocked.reason) .. "); review it, then /cdkp sync resume")
    Check(not self.offer, "A handover is pending; wait for it or cancel it with /cdkp sync cancel")
    Check(proposal.expires > self.clock(), "This offer has expired; ask for it again")
    local seen = recorded(self)
    for _, item in ipairs(proposal.items) do
        if item.status == "pending" then
            if seen[item.head] then
                item.status, proposal.applied = "applied", proposal.applied + 1
            else
                local data = addon.Copy(item.data)
                data.imported = {from = proposal.from, id = item.id, actor = item.actor, time = item.time, head = item.head}
                local ok, err = pcall(self.ledger.Execute, self.ledger, item.kind, data)
                if not ok then
                    item.why = clip(err, 160)
                    self:Changed()
                    error("Could not record " .. describe(item.kind, item.data) .. ": " .. item.why, 0)
                end
                item.status, proposal.applied = "applied", proposal.applied + 1
            end
        end
    end
    proposal.status = "applied"
    self:Log("Recorded " .. proposal.applied .. " change(s) offered by " .. proposal.from)
    self:Alert("info", "Recorded " .. proposal.applied .. " change" .. (proposal.applied == 1 and "" or "s")
        .. " offered by " .. proposal.from .. ". They stay on the forked journal until it is reseeded from this writer.")
    tell(self, proposal.from, {id = proposal.id, ok = true, done = true, n = proposal.applied})
    self:Changed()
    return proposal.applied
end

function Sync:DismissProposal(id, why)
    local proposal = find(self.proposals or {}, id)
    Check(proposal, "No offer " .. tostring(id))
    Check(proposal.status == "pending", "Offer " .. proposal.id .. " was already " .. proposal.status)
    why = type(why) == "string" and why:match("%S") and clip(why, 120) or "declined"
    proposal.status, proposal.why = "rejected", why
    tell(self, proposal.from, {id = proposal.id, ok = false, done = true, why = "rejected"})
    self:Log("Declined the changes offered by " .. proposal.from .. ": " .. why)
    self:Changed()
    return true
end

-- Peer side: the writer's answer to an offer. Only the offer still outstanding can change.
function Sync.handlers.dres(self, sender, m)
    if not (isId(m.id) and type(m.ok) == "boolean") then return self:Drop("malformed") end
    local out = self.proposalOut
    if not out or out.id ~= m.id or out.target ~= sender then return end
    if out.status ~= "sent" and out.status ~= "staged" then return end
    local why = type(m.why) == "string" and REFUSAL[m.why] and m.why or nil
    if m.ok and m.done then
        out.status = "applied"
        self:Alert("info", sender .. (why == "have" and " already holds every one of these records"
            or " recorded your changes") .. (self.rehearsal and ". Your group test copy re-syncs by itself."
            or ". Reseed this journal from the writer or the GitHub ledger, then run /cdkp sync resume."))
    elseif m.ok then
        if out.status == "staged" then return end
        out.status = "staged"
        local n = whole(m.n, 1, Sync.PROPOSAL_EVENTS) and m.n
        self:Alert("info", sender .. " received " .. (n and n .. " change" .. (n == 1 and "" or "s") .. " missing from their journal"
            or "your changes") .. " and will review " .. (n == 1 and "it" or "them") .. ".")
    else
        out.status, out.why = m.done and "rejected" or "refused", why
        local text = REFUSAL[why or "shape"]
        if why == "kind" and isKind(m.k) then text = text .. " (" .. m.k .. ")" end
        self:Alert("warn", sender .. " " .. text)
    end
    self:Changed()
end

function Sync:ExpireMerge(now)
    local changed = false
    local list = self.proposals or {}
    for index = #list, 1, -1 do
        if list[index].expires <= now then
            table.remove(list, index)
            changed = true
        end
    end
    local out = self.proposalOut
    if out and now - out.at > Sync.PROPOSAL_TTL then
        self.proposalOut, changed = nil, true
    end
    if changed then self:Changed() end
end

function Sync:Proposals()
    local incoming = {}
    for _, proposal in ipairs(self.proposals or {}) do incoming[#incoming + 1] = proposal end
    table.sort(incoming, function(a, b)
        if a.at ~= b.at then return a.at > b.at end
        return a.id < b.id
    end)
    return {incoming = incoming, outgoing = self.proposalOut}
end
