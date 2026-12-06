-- SPDX-License-Identifier: Apache-2.0
-- Original code. Remote officer approval for the ledger writer. While a client hosts the synced ledger,
-- every record that names an independent second officer (the checker, or a progression plan's approving
-- officer) is sent as the exact request to that officer's client instead of trusting a typed name; there is
-- no switch to turn this off. The officer reviews it on a replica at the very same journal position, then
-- approves or rejects it, and the writer records the event again with the receipt stamped on it. Every
-- synced client also checks the receipts on records it receives. Identity is what the game server reports
-- for the sender and nothing is signed, so a receipt is an auditable record, not a cryptographic proof.
-- This extends the object defined in Sync.lua.
local _, addon = ...
local Check = addon.Check
local Rules, Ledger = addon.Rules, addon.Ledger
local Sync = addon.Sync
local V = Sync.Valid
local clip, whole, isName, isHead, isId, isKind = V.Clip, V.Whole, V.Name, V.Head, V.Id, V.Kind

Sync.APPROVAL_TTL = 600
Sync.APPROVAL_MAX_TTL = 900
Sync.APPROVAL_NUDGE = 30
Sync.MAX_INCOMING = 8

-- A progression plan names its independent approving officer in `approval`; every other record names its
-- second officer in `checker`. A progression award copies its plan's approval, which was approved with the
-- plan, and is itself checked through `checker`.
local APPROVER_FIELDS = {plan = "approval", lateplan = "approval"}
local APPROVER_LABELS = {checker = "checker", approval = "approving officer"}

function Sync.ApproverField(kind)
    return APPROVER_FIELDS[kind] or "checker"
end

local function approverOf(kind, data)
    if type(data) ~= "table" then return nil end
    local value = data[Sync.ApproverField(kind)]
    if type(value) == "string" and value:match("%S") then return value end
end

local function find(list, id)
    for _, item in ipairs(list) do
        if item.id == id then return item end
    end
end

local function remove(list, item)
    for index, candidate in ipairs(list) do
        if candidate == item then
            table.remove(list, index)
            return true
        end
    end
end

local function canonical(data)
    local ok, text = pcall(Ledger.EncodeJSON, data, true)
    Check(ok, "This record cannot be sent for remote approval: " .. clip(text, 120))
    return text
end

-- Names the exact request: what is recorded, where in the journal, by whom and approved by whom.
local function requestKey(kind, data, count, head, writer, officer)
    return addon.SHA256(table.concat({"approval-v2", kind, canonical(data), tostring(count), head, writer, officer}, "\n"))
end

local function requestDigest(key, expires)
    return addon.SHA256(key .. "\n" .. tostring(expires))
end

local PREPARED_FIELDS = {membershipSnapshot=true, weeklyResetCheck=true, pendingOrder=true, storage=true,
    greedPriority=true, firstRaidPolicy=true, tieRollPolicy=true, lateCreditDecay=true, heldDecay=true}

-- Implementation markers stay bound in the digest; show rank/reset evidence and their effects below.
local function describe(kind, data, state, entry)
    local keys = {}
    for key in pairs(data) do
        if type(key) == "string" and not PREPARED_FIELDS[key] then keys[#keys + 1] = key end
    end
    table.sort(keys)
    local parts = {kind}
    for _, key in ipairs(keys) do
        local value, shown = data[key], nil
        if type(value) == "table" then
            local total = 0
            for _ in pairs(value) do total = total + 1 end
            shown = "[" .. total .. " items]"
        else
            shown = clip(value, 60)
        end
        parts[#parts + 1] = clip(key, 24) .. "=" .. shown
    end
    local text = clip(table.concat(parts, " "), 300)
    if data.lateCreditDecay then text = text .. "\nLate boss earnings include any weekly decay since the kill." end
    if data.tieRollPolicy then text = text .. "\nValid tie rolls stay recorded across missed roll calls." end
    local snapshot = data.membershipSnapshot
    if snapshot then
        if snapshot.same and state.lastSnapshot and state.lastSnapshot.entry == snapshot.same then
            snapshot = addon.Copy(state.lastSnapshot.snapshot)
            snapshot.readAt = data.membershipSnapshot.readAt
        end
        text = text .. "\nGuild rank snapshot: " .. canonical(snapshot)
    end
    if data.weeklyResetCheck then text = text .. "\nWeekly reset check: " .. canonical(data.weeklyResetCheck) end
    if entry.membership then text = text .. "\nMembership changes: " .. canonical(entry.membership) end
    return text
end

local function preparedRequest(request)
    local entry = addon.Wire.Decode(request.prepared)
    Check(type(entry) == "table" and type(entry.data) == "table", "Prepared approval is unreadable; request approval again")
    return entry
end

local function requestFields(self, request)
    local entry = preparedRequest(request)
    local data = entry.data
    entry.data = nil
    return {a = 2, id = request.id, k = request.kind, d = data, p = entry, n = request.n, h = request.h,
        w = self.me, o = request.officer, e = request.expires, x = request.digest}
end

local function rejection(request)
    return request.officer .. " rejected this record: " .. (request.why or "declined")
        .. ". Correct it and record it again."
end

-- Called by Ledger:Execute after the record validated and before it is stored. It returns nothing unless
-- this client hosts and the record names a second officer; it returns the receipt to stamp once an approval
-- is on file, and raises otherwise, so nothing is written until that officer approved this exact request.
function Sync:ApprovalGate(kind, data, entry, stored)
    local store = self.store
    local approvals = store.approvals
    local checker = approverOf(kind, data)
    if store.mode ~= "host" or self.practice() or not checker then return end
    if self.rehearsal and checker == self.rehearsal.checker then return end
    local s, now = self.ledger.state, self.clock()
    local role = APPROVER_LABELS[Sync.ApproverField(kind)]
    Check(isName(checker), "Name the " .. role .. " by full character name")
    Check(Rules.RoleSource(s, checker, "officers"), checker .. " is not an officer in this ledger")
    local mine, theirs = s.characters[self.me], s.characters[checker]
    Check(mine and theirs, "Register the recorder's and the " .. role .. "'s characters before asking for remote approval")
    Check(mine ~= theirs, "The " .. role .. " must be on a different account than the recorder")
    local count, head, ready = self:Position()
    Check(ready and head, "Wait until the local chain has been computed before asking for approval")
    local intent = requestKey(kind, data, count, head, self.me, checker)
    local requests = approvals.requests
    local request
    for _, item in ipairs(requests) do
        if item.version == 2 and item.intent == intent then
            request = item
            break
        end
    end
    if request and request.expires <= now then
        remove(requests, request)
        request = nil
    end
    self.nudged = self.nudged or {}
    if request then
        local prepared = preparedRequest(request)
        local key = requestKey(kind, prepared, count, head, self.me, checker)
        if request.n ~= count or request.h ~= head or key ~= request.key
            or requestDigest(key, request.expires) ~= request.digest then
            remove(requests, request)
            error("The prepared approval changed; request approval again", 0)
        end
        if request.status == "approved" then
            local receipt = {version = 2, id = request.id, officer = request.officer, digest = request.digest,
                base = request.n, head = request.h, expires = request.expires}
            return receipt, function(recorded)
                remove(approvals.requests, request)
                self.nudged[request.id] = nil
                self:Log("Recorded event " .. tostring(recorded) .. " (" .. kind .. ") with "
                    .. request.officer .. "'s approval")
                self:Changed()
            end, prepared
        end
        if request.status == "rejected" then
            remove(requests, request)
            self.nudged[request.id] = nil
            self:Changed()
            error(rejection(request), 0)
        end
        if now - (self.nudged[request.id] or request.at) >= Sync.APPROVAL_NUDGE then
            self.nudged[request.id] = now
            self:Transmit(checker, "areq", requestFields(self, request))
        end
        error("Waiting for " .. checker .. " to approve this record. Record it again after they approve it.", 0)
    end
    local expires = now + Sync.APPROVAL_TTL
    local prepared = addon.Copy(stored or entry)
    Check(type(prepared) == "table" and type(prepared.data) == "table", "Remote approval needs a prepared event")
    prepared.data.remoteApproval = nil
    local key = requestKey(kind, prepared, count, head, self.me, checker)
    request = {id = self.token(), key = key, digest = requestDigest(key, expires), officer = checker, kind = kind,
        n = count, h = head, expires = expires, at = now, status = "waiting",
        version = 2, intent = intent, prepared = canonical(prepared)}
    while #requests >= Sync.MAX_REQUESTS do table.remove(requests, 1) end
    -- Filed first, so a reply that arrives while the send is still running finds its request.
    requests[#requests + 1] = request
    local sent, why = self:Transmit(checker, "areq", requestFields(self, request))
    if not sent then
        remove(requests, request)
        error("Could not reach " .. checker .. " for approval: " .. tostring(why), 0)
    end
    self.nudged[request.id] = now
    self:Log("Asked " .. checker .. " to approve " .. describe(kind, prepared.data, s, prepared))
    self:Changed()
    if request.status == "rejected" then
        remove(requests, request)
        error(rejection(request), 0)
    end
    error("Remote approval requested from " .. checker .. ". Record this again once they approve it."
        .. (self.online(checker) == false and " (" .. checker .. " appears to be offline.)" or ""), 0)
end

local function deny(self, sender, m, why)
    return self:Transmit(sender, "ares", {id = m.id, ok = false, x = m.x, n = m.n, h = m.h, why = clip(why, 120)})
end

-- Makes room for one more incoming request by dropping the oldest answered one; a full queue of open
-- requests refuses the newcomer rather than silently losing a request an officer has not seen yet.
local function makeRoom(self)
    local total, victim = 0, nil
    for _, item in pairs(self.incoming) do
        total = total + 1
        if item.status ~= "pending" and (not victim or item.at < victim.at) then victim = item end
    end
    if total < Sync.MAX_INCOMING then return true end
    if victim then
        self.incoming[victim.id] = nil
        return true
    end
    return false
end

-- Officer side. Every outcome is idempotent: the writer repeats an unanswered request, and a duplicate
-- gets the same answer again rather than a second entry.
function Sync.handlers.areq(self, sender, m)
    local shaped = isId(m.id) and isKind(m.k) and type(m.d) == "table" and whole(m.n, 0, Sync.MAX_EVENTS)
        and isHead(m.h) and isName(m.w) and isName(m.o) and whole(m.e, 0, 4e9) and isHead(m.x)
    if not shaped then return self:Drop("malformed") end
    if sender ~= m.w or not self:IsWriter(sender) then return self:Drop("not-writer") end
    if m.o ~= self.me then return self:Drop("misaddressed") end
    if m.a ~= 2 then return deny(self, sender, m, "Update both addons: approval must bind the complete prepared event") end
    if type(m.p) ~= "table" or m.p.data ~= nil or m.p.kind ~= m.k or m.p.actor ~= sender
        or m.p.version ~= addon.Ledger.EVENT_VERSION or m.p.id ~= m.n + 1 or not whole(m.p.time, 0, m.e) or m.d.remoteApproval ~= nil then
        return self:Drop("malformed")
    end
    local entry = addon.Copy(m.p)
    entry.data = addon.Copy(m.d)
    local ok, key = pcall(requestKey, m.k, entry, m.n, m.h, m.w, m.o)
    if not ok or requestDigest(key, m.e) ~= m.x then
        return deny(self, sender, m, "The request digest does not match its contents")
    end
    local previous = self.incoming[m.id]
    if previous then
        if previous.from ~= sender or previous.x ~= m.x then return self:Drop("duplicate") end
        if previous.status ~= "pending" then
            self:Transmit(sender, "ares", {id = previous.id, ok = previous.status == "approved", x = previous.x,
                n = previous.n, h = previous.h, why = previous.why})
        end
        return
    end
    local s, now = self.ledger.state, self.clock()
    if self.store.mode == "host" then return deny(self, sender, m, "This client hosts the ledger; approvals are given from a replica") end
    if self.blocked then return deny(self, sender, m, "Sync is paused on the officer's client") end
    if not Rules.RoleSource(s, self.me, "officers") then
        return deny(self, sender, m, self.me .. " is not an officer in this copy of the guild records")
    end
    local mine, theirs = s.characters[self.me], s.characters[sender]
    if not (mine and theirs) or mine == theirs then
        return deny(self, sender, m, "The checker must be a registered character on a different account than the recorder")
    end
    if approverOf(m.k, m.d) ~= self.me then return deny(self, sender, m, "The request names a different checker") end
    if m.e <= now then return deny(self, sender, m, "The request has already expired") end
    if m.e > now + Sync.APPROVAL_MAX_TTL then
        return deny(self, sender, m, "The request lasts longer than " .. Sync.APPROVAL_MAX_TTL .. " seconds")
    end
    local count = #self.ledger.database.events
    if self.chain:Ready() and count >= m.n then
        if self.chain:HeadAt(m.n) ~= m.h then
            return deny(self, sender, m, "The officer's journal differs from the writer's at event " .. m.n)
        end
        if count > m.n then return deny(self, sender, m, "The ledger moved on since this request; record it again") end
    end
    if not makeRoom(self) then return deny(self, sender, m, "The officer's approval queue is full") end
    local summary = describe(m.k, entry.data, s, entry)
    self.incoming[m.id] = {id = m.id, from = sender, k = m.k, d = entry.data, entry = entry,
        n = m.n, h = m.h, e = m.e, x = m.x, at = now,
        status = "pending", summary = summary}
    self:Alert("info", sender .. " asks you to approve: " .. summary .. " (request " .. m.id
        .. "). Review it with /cdkp sync approvals.")
    -- The writer usually journals something (such as the roll call) just before asking, so the request can
    -- arrive ahead of that event; fetch it now rather than make the officer pull by hand.
    if count < m.n and self.store.mode == "follow" then self:Pull() end
    self:Changed()
end

-- Why Approve cannot be tried yet, or nil once this replica has reached the writer's base. Approve still
-- performs every check itself; this only lets the prompt wait instead of offering a button that refuses.
function Sync:ApprovalWait(request)
    local count, _, ready = self:Position()
    if not ready then return "Checking this replica's journal" end
    if count < request.n then
        return "Catching up with " .. request.from .. " (" .. count .. " of " .. request.n .. " events)"
    end
    request.summary = describe(request.k, request.entry.data, self.ledger.state, request.entry)
end

local function record(self, request, ok)
    local given = self.store.approvals.given
    given[#given + 1] = {id = request.id, writer = request.from, kind = request.k, digest = request.x,
        time = self.clock(), ok = ok, n = request.n, version = 2}
    while #given > Sync.MAX_GIVEN do table.remove(given, 1) end
end

local function pending(self, id)
    local request = type(id) == "string" and self.incoming[id] or nil
    Check(request, "No approval request " .. tostring(id))
    Check(request.status == "pending", "Request " .. request.id .. " was already " .. request.status)
    return request
end

-- Officer side: approving means this replica holds exactly the writer's journal and the real ledger rules
-- accept the record as the writer asked. Anything else is refused with the reason, and the request stays
-- open so it can still be rejected.
function Sync:Approve(id)
    Check(not self.practice(), "Practice mode never communicates")
    local request = pending(self, id)
    Check(request.e > self.clock(), "This request has expired; ask the writer to record it again")
    local mode = self.store.mode
    Check(mode ~= "host", "Approvals are given from a replica; this client hosts the ledger")
    Check(mode == "follow", "Follow the ledger writer first: /cdkp sync follow <character>")
    Check(not self.blocked, "Sync is paused: " .. tostring(self.blocked and self.blocked.reason))
    Check(self:IsWriter(request.from), request.from .. " is no longer the ledger writer")
    Check(Rules.RoleSource(self.ledger.state, self.me, "officers"), "You are not an officer in this copy of the guild records")
    local count, _, ready = self:Position()
    Check(ready, "Wait until the local chain has been computed")
    if count < request.n then self:Pull() end
    Check(count >= request.n, "This replica is behind the writer (" .. count .. " of " .. request.n
        .. " events) and is catching up; approve again in a moment")
    Check(self.chain:HeadAt(request.n) == request.h, "This replica's journal differs from the writer's at event "
        .. request.n .. ". Do not approve; ask the leader to review")
    Check(count == request.n, "The writer recorded more events since this request; ask them to record it again")
    local key = requestKey(request.k, request.entry, request.n, request.h, request.from, self.me)
    Check(requestDigest(key, request.e) == request.x, "The prepared approval changed; ask the writer to request approval again")
    local ok, err = pcall(self.ledger.PreviewPrepared, self.ledger, request.entry)
    Check(ok, "The ledger rules refuse this record on your replica: " .. clip(err, 160))
    local sent, why = self:Transmit(request.from, "ares", {id = request.id, ok = true, x = request.x, n = request.n,
        h = request.h})
    Check(sent, "Could not reach " .. request.from .. ": " .. tostring(why))
    request.status = "approved"
    record(self, request, true)
    self:Log("Approved " .. request.summary .. " for " .. request.from)
    self:Changed()
    return true
end

function Sync:Reject(id, why)
    local request = pending(self, id)
    why = type(why) == "string" and why:match("%S") and clip(why, 120) or "declined by the officer"
    request.status, request.why = "rejected", why
    -- A rejection that is lost on the way just lets the writer's request run out.
    self:Transmit(request.from, "ares", {id = request.id, ok = false, x = request.x, n = request.n, h = request.h,
        why = why})
    record(self, request, false)
    self:Log("Rejected " .. request.summary .. " for " .. request.from .. ": " .. why)
    self:Changed()
    return true
end

-- Writer side: only a waiting request can change, so late or repeated replies do nothing.
function Sync.handlers.ares(self, sender, m)
    if not (isId(m.id) and isHead(m.x) and whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h)
        and type(m.ok) == "boolean") then return self:Drop("malformed") end
    local request = find(self.store.approvals.requests, m.id)
    if not request or request.status ~= "waiting" then return end
    if sender ~= request.officer or m.x ~= request.digest or m.n ~= request.n or m.h ~= request.h then
        return self:Alert("warn", "Ignored a reply about approval request " .. m.id .. " that does not match what was asked")
    end
    if request.expires <= self.clock() then return end
    if m.ok then
        request.status = "approved"
        self:Log(sender .. " approved " .. request.kind .. " (request " .. request.id .. ")")
        self:Alert("info", sender .. " approved " .. request.kind .. ". Record it again to finish.")
    else
        request.status = "rejected"
        request.why = type(m.why) == "string" and m.why:match("%S") and clip(m.why, 120) or "declined"
        self:Log(sender .. " rejected " .. request.kind .. " (request " .. request.id .. "): " .. request.why)
        self:Alert("warn", sender .. " rejected " .. request.kind .. ": " .. request.why)
    end
    self:Changed()
end

function Sync:ExpireApprovals(now)
    local requests, changed = self.store.approvals.requests, false
    for index = #requests, 1, -1 do
        local request = requests[index]
        if request.expires <= now then
            table.remove(requests, index)
            changed = true
            if request.status == "waiting" then
                self:Log("No answer from " .. request.officer .. " for " .. request.kind .. "; the request expired")
            elseif request.status == "approved" then
                self:Log("The approval from " .. request.officer .. " for " .. request.kind .. " was never used")
            end
        end
    end
    for id, request in pairs(self.incoming) do
        if request.e <= now then
            self.incoming[id] = nil
            changed = true
        end
    end
    if changed then self:Changed() end
end

-- Checks a recorded event against this client's own receipts. It runs for every journal event this client
-- records or replicates after its audit started (see Sync:StartAudit), and it only ever alerts. A receipt
-- counts only when it is the one this officer issued for exactly this position: the same request and
-- digest, the same base, and the record that directly follows that base.
function Sync:Audit(entry)
    local ok, err = pcall(function()
        local approvals = self.store.approvals
        local since = approvals.since
        if since == nil or type(entry) ~= "table" or not whole(entry.id, 0, Sync.MAX_EVENTS)
            or entry.id <= since then return end
        local data = entry.data
        local checker = approverOf(entry.kind, data)
        if not checker or (self.rehearsal and checker == self.rehearsal.checker) then return end
        local label = "Event " .. entry.id .. " (" .. clip(entry.kind, 24) .. ")"
        local receipt = data.remoteApproval
        if type(receipt) ~= "table" then
            return self:Alert("warn", label .. " names " .. APPROVER_LABELS[Sync.ApproverField(entry.kind)] .. " "
                .. clip(checker, 64) .. " but carries no remote approval")
        end
        local s = self.ledger.state
        local account = s.characters[checker]
        if account == nil or account ~= s.characters[self.me] then return end
        for _, given in ipairs(approvals.given) do
            if given.ok and given.id == receipt.id and given.digest == receipt.digest and given.n == receipt.base
                and entry.id == given.n + 1 then
                if given.version ~= 2 then return end
                local prepared = addon.Copy(self.ledger.database.events[entry.id] or entry)
                prepared.data.remoteApproval = nil
                local key = requestKey(prepared.kind, prepared, given.n, receipt.head, prepared.actor, checker)
                if receipt.version == 2 and receipt.officer == checker and given.writer == prepared.actor
                    and receipt.head == self.chain:HeadAt(given.n)
                    and requestDigest(key, receipt.expires) == given.digest then return end
            end
        end
        self:Alert("error", label .. " says " .. clip(checker, 64)
            .. " approved it remotely, but this client has no matching approval receipt")
    end)
    if not ok then self:Alert("warn", "Approval audit failed: " .. clip(err, 120)) end
end

-- Approvals that are still live: waiting for an answer, or approved and not yet used.
function Sync:PendingApprovals()
    local now, total = self.clock(), 0
    for _, request in ipairs(self.store.approvals.requests) do
        if request.expires > now and (request.status == "waiting" or request.status == "approved") then
            total = total + 1
        end
    end
    return total
end

function Sync:Approvals()
    local approvals, incoming = self.store.approvals, {}
    for _, request in pairs(self.incoming) do incoming[#incoming + 1] = request end
    table.sort(incoming, function(a, b)
        if a.at ~= b.at then return a.at > b.at end
        return a.id < b.id
    end)
    return {since = approvals.since, incoming = incoming, requests = approvals.requests,
        given = approvals.given, log = approvals.log}
end
