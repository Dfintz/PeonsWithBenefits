-- SPDX-License-Identifier: Apache-2.0
-- Original code. Ledger synchronization core: one active writer, read-only replicas that pull verified
-- journal batches, and alerts that pause instead of merging. It is transport-agnostic and dependency-
-- injected (see Sync.New), so it is exercised offline. The game server identifies the sender of a message;
-- nothing is signed. A replica therefore trusts only its explicit source and the replayed writer account,
-- verifies every batch against its own hash chain and the ledger rules, and treats any head mismatch as a
-- fork to report, never to merge. The one exception, SyncMerge.lua, never copies a divergent journal: a Loot
-- Master can offer account-level changes and the writer re-records them itself. SyncApprovals.lua,
-- SyncHandover.lua and SyncMerge.lua extend this object.
local _, addon = ...
local Check = addon.Check
local Rules, Wire, Chain = addon.Rules, addon.Wire, addon.Chain

local Sync = {handlers = {}}
Sync.__index = Sync

Sync.MODES = {standalone = true, follow = true, host = true}
Sync.BATCH_EVENTS = 25
Sync.BATCH_BYTES = 16 * 1024
Sync.PULL_TIMEOUT = 120
Sync.PROGRESS_GRACE = 60
Sync.SERVE_COOLDOWN = 60
Sync.FOLLOWER_TTL = 900
Sync.CURRENT_FRESH = 120
Sync.REFRESH = 300
Sync.BUSY_RETRY = 20
Sync.RATE_PACKETS = 60
Sync.MAX_FOLLOWERS = 40
Sync.MAX_PEERS = 40
Sync.MAX_ALERTS = 20
Sync.MAX_REQUESTS = 16
Sync.MAX_GIVEN = 100
Sync.MAX_LOG = 50
Sync.MAX_EVENTS = 1e7
Sync.TAKEOVER_WAIT = 5
Sync.TAKEOVER_PER_COPY = 2.5
Sync.TAKEOVER_WAIT_MAX = 45
Sync.TAKEOVER_FRESH = 90
Sync.BUSY_ASK = 5
Sync.RECORDER_HISTORY = 5
Sync.RETIP_COOLDOWN = 15
Sync.SURVEY_COOLDOWN = 120
-- Revision of the journal replay rules. Raise it whenever the same journal would replay to different balances, so
-- role holders on an older build are named before the next weekly reset.
Sync.RULES = 4

local ROLES = {"leader", "officers", "lootmasters", "raidleaders"}

-- Characters that may record the journal: a Loot Master or the guild leader.
local function mayRecord(s, name)
    return Rules.RoleSource(s, name, "lootmasters") ~= nil or Rules.RoleSource(s, name, "leader") ~= nil
end

local function clip(value, limit)
    local text = (tostring(value):gsub("%c", " "))
    if #text > limit then text = text:sub(1, limit - 3) .. "..." end
    return text
end

local function whole(value, low, high)
    return type(value) == "number" and value == value and value == math.floor(value)
        and value >= low and value <= high
end

local function isName(value)
    return type(value) == "string" and #value >= 1 and #value <= 64 and not value:find("[%c|]")
end

local function isHead(value)
    return type(value) == "string" and #value == 64 and not value:find("[^0-9a-f]")
end

local function isId(value)
    return type(value) == "string" and #value >= 4 and #value <= 12 and not value:find("[^%w]")
end

local function isKind(value)
    return type(value) == "string" and #value >= 1 and #value <= 24 and not value:find("[^%w]")
end

local function isList(value)
    if type(value) ~= "table" then return false end
    local total = 0
    for key in pairs(value) do
        if type(key) ~= "number" then return false end
        total = total + 1
    end
    return total == #value
end

-- A group test's id (see Practice.GroupParams); a test copy's messages carry it so tests never hear each other.
local function isScope(value)
    return type(value) == "string" and #value <= 40 and value:match("^%d+%-%d+$") ~= nil
end

Sync.Valid = {Clip = clip, Whole = whole, Name = isName, Head = isHead, Id = isId, Kind = isKind, List = isList}

-- Persisted state is rebuilt field by field, so a damaged or hand-edited SavedVariables table can never
-- carry unbounded or mistyped data into the live objects.
local function tail(raw, limit, clean)
    local list = {}
    if type(raw) ~= "table" then return list end
    for index = math.max(1, #raw - limit + 1), #raw do
        local entry = clean(raw[index])
        if entry then list[#list + 1] = entry end
    end
    return list
end

local function cleanAlert(item)
    if type(item) ~= "table" or not whole(item.time, 0, 4e9) or type(item.text) ~= "string" then return nil end
    local level = (item.level == "warn" or item.level == "error") and item.level or "info"
    return {time = item.time, level = level, text = clip(item.text, 200)}
end

local function cleanLog(item)
    if type(item) ~= "table" or not whole(item.time, 0, 4e9) or type(item.text) ~= "string" then return nil end
    return {time = item.time, text = clip(item.text, 200)}
end

local function cleanRequest(item)
    if type(item) ~= "table" or not (isId(item.id) and isHead(item.key) and isHead(item.digest)
        and isName(item.officer) and isKind(item.kind) and whole(item.n, 0, Sync.MAX_EVENTS)
        and isHead(item.h) and whole(item.expires, 0, 4e9) and whole(item.at, 0, 4e9)) then return nil end
    if item.version ~= 2 or not isHead(item.intent) or type(item.prepared) ~= "string" then return nil end
    local prepared = Wire.Decode(item.prepared)
    if type(prepared) ~= "table" or type(prepared.data) ~= "table" or prepared.version ~= addon.Ledger.EVENT_VERSION
        or prepared.id ~= item.n + 1 or prepared.kind ~= item.kind then return nil end
    local status = (item.status == "approved" or item.status == "rejected") and item.status or "waiting"
    return {id = item.id, key = item.key, digest = item.digest, officer = item.officer, kind = item.kind,
        n = item.n, h = item.h, expires = item.expires, at = item.at, status = status,
        version = 2, intent = item.intent, prepared = item.prepared,
        why = type(item.why) == "string" and clip(item.why, 120) or nil}
end

local function cleanGiven(item)
    if type(item) ~= "table" or not (isId(item.id) and isName(item.writer) and isHead(item.digest)
        and isKind(item.kind) and whole(item.time, 0, 4e9)) then return nil end
    return {id = item.id, writer = item.writer, kind = item.kind, digest = item.digest, time = item.time,
        ok = item.ok == true, n = whole(item.n, 0, Sync.MAX_EVENTS) and item.n or 0,
        version = item.version == 2 and 2 or nil}
end

local function cleanAccepted(item)
    if type(item) ~= "table" or not (isId(item.id) and isName(item.from) and whole(item.n, 0, Sync.MAX_EVENTS)
        and isHead(item.h) and whole(item.expires, 0, 4e9)) then return nil end
    return {id = item.id, from = item.from, n = item.n, h = item.h, expires = item.expires}
end

function Sync.Sanitize(raw)
    raw = type(raw) == "table" and raw or {}
    local approvals = type(raw.approvals) == "table" and raw.approvals or {}
    -- Version 1 stores audited receipts only after `/cdkp sync enforce on`, which also set `since`. A store
    -- that never switched it on has no baseline yet; it gets one when it next hosts or matches the writer.
    local since = whole(approvals.since, 0, Sync.MAX_EVENTS) and approvals.since or nil
    if raw.version ~= 2 and approvals.enforce ~= true then since = nil end
    local store = {
        version = 2,
        missingSeed = raw.missingSeed==true or nil,
        mode = Sync.MODES[raw.mode] and raw.mode or "standalone",
        source = isName(raw.source) and raw.source or nil,
        accepted = cleanAccepted(raw.accepted),
        alerts = tail(raw.alerts, Sync.MAX_ALERTS, cleanAlert),
        approvals = {
            since = since,
            requests = tail(approvals.requests, Sync.MAX_REQUESTS, cleanRequest),
            given = tail(approvals.given, Sync.MAX_GIVEN, cleanGiven),
            log = tail(approvals.log, Sync.MAX_LOG, cleanLog)
        }
    }
    if store.mode == "follow" and not store.source then store.mode = "standalone" end
    if addon.MemberView and addon.MemberView.Sanitize then store.memberView = addon.MemberView.Sanitize(raw.memberView) end
    return store
end

-- options: ledger, store (persisted table or nil), self (local Character-Realm), send(target, text) -> true |
-- nil, reason, clock() seconds (server time), now() milliseconds (hash budget), online(character) -> true |
-- false | nil, report(level, text), notify(), practice() -> boolean, token() -> id, version, budget,
-- rehearsal ({checker = fictional name, scope = test id} only for a group test's own instance: records naming that
-- checker are not sent for remote approval or audited, because no real client can answer for it; every message
-- carries the scope and only messages with the same scope are read, so a copy from another test is never heard).
function Sync.New(options)
    local ledger = options.ledger
    Check(type(ledger) == "table" and ledger.database and ledger.state, "Sync needs a ledger")
    Check(type(options.send) == "function", "Sync needs a transport")
    Check(isName(options.self), "Sync needs the local character name")
    Check(options.rehearsal==nil or type(options.rehearsal)=="table" and isName(options.rehearsal.checker)
        and isScope(options.rehearsal.scope), "Group test sync needs a valid isolated test id")
    local clock = options.clock or ledger.clock
    Check(type(clock) == "function", "Sync needs a server clock")
    local counter = 0
    local report = options.report or function() end
    local self = setmetatable({
        ledger = ledger, store = Sync.Sanitize(options.store), clock = clock, send = options.send,
        me = options.self, online = options.online or function() end, report = report,
        compatibilityProbe = options.compatibilityProbe,
        -- connected: true for a connected group member, false when out of the group or disconnected, nil if unknown.
        connected = options.connected or options.online or function() end,
        members = options.members or function() return {} end,
        member = type(options.member) == "function" and options.member or function() return nil end,
        notify = options.notify or function() end, practice = options.practice or function() return false end,
        rehearsal = options.rehearsal and {checker=options.rehearsal.checker,scope=options.rehearsal.scope} or nil,
        version = options.version, budget = options.budget or 5, rate = options.rate or Sync.RATE_PACKETS,
        token = options.token or function()
            counter = counter + 1
            return string.format("%04x%04x", math.floor(clock()) % 0x10000, counter % 0x10000)
        end,
        chain = Chain.New(ledger, options.now), assembler = Wire.Assembler(clock),
        followers = {}, served = {}, peers = {}, rates = {}, rateCount = 0, drops = {}, incoming = {}, contenders = {},
        builds = {}
    }, Sync)
    if not ledger.dispatcher then
        ledger.dispatcher = addon.Dispatcher.New(function(message) self:Alert("error", message) end)
    end
    self.guard = function(kind, data) return self:WriteGuard(kind, data) end
    self.gate = function(kind, data, entry, stored) return self:ApprovalGate(kind, data, entry, stored) end
    ledger.writeGuard, ledger.approvalGate = self.guard, self.gate
    self.unsubscribe = ledger.dispatcher:Subscribe(function(entry) self:OnEvent(entry) end)
    if not self.rehearsal and #ledger.database.events==0 and
        (self.store.mode~="standalone" or (self.store.approvals.since or 0)>0 or self.store.accepted) then
        self.store.missingSeed=true
    end
    self:OnWriterChange(nil)
    if self.store.missingSeed and #ledger.database.events==0 then
        self:Alert("warn","This PC previously used an officer journal. Restore the reviewed guild copy; do not start another journal.")
    end
    if self.store.mode == "host" then self:StartAudit(#ledger.database.events) end
    return self
end

function Sync:Stop()
    local ledger = self.ledger
    if ledger.writeGuard == self.guard then ledger.writeGuard = nil end
    if ledger.approvalGate == self.gate then ledger.approvalGate = nil end
    if self.unsubscribe then self.unsubscribe() self.unsubscribe = nil end
    self.assembler:Reset()
    self.outstanding, self.followers, self.offer, self.incomingOffer = nil, {}, nil, nil
    self.incoming = {}
end

function Sync:Changed() self.notify() end
function Sync:Drop(reason) self.drops[reason] = (self.drops[reason] or 0) + 1 end

-- SyncApprovals.lua replaces this. Without it nothing is required and nothing is stamped on an event.
function Sync:ApprovalGate() end

function Sync:Alert(level, text)
    text = clip(text, 200)
    local list, now = self.store.alerts, self.clock()
    local last = list[#list]
    if last and last.text == text and now - last.time < 60 then return end
    list[#list + 1] = {time = now, level = level, text = text}
    while #list > Sync.MAX_ALERTS do table.remove(list, 1) end
    self.report(level, text)
    self:Changed()
end

function Sync:Log(text)
    local log = self.store.approvals.log
    log[#log + 1] = {time = self.clock(), text = clip(text, 200)}
    while #log > Sync.MAX_LOG do table.remove(log, 1) end
end

function Sync:Position()
    local count = #self.ledger.database.events
    return count, self.chain:Head(), self.chain:Ready()
end

-- Authority comes only from the replayed journal: a character may sync if the ledger gives it a role.
function Sync:Authority(character)
    local s = self.ledger.state
    if not s.config or not isName(character) then return nil end
    for _, role in ipairs(ROLES) do
        if Rules.RoleSource(s, character, role) then return role end
    end
end

-- The writer is the replayed writer account; before any handover it is any loot master or the leader.
function Sync:IsWriter(character)
    local s = self.ledger.state
    local writer = s.writer
    if writer then return s.characters[character] ~= nil and s.characters[character] == writer.account end
    return Rules.RoleSource(s, character, "lootmasters") ~= nil or Rules.RoleSource(s, character, "leader") ~= nil
end

-- Batches are believed only from the explicit source and from characters of the replayed writer account.
function Sync:IsSource(sender)
    if sender == self.store.source then return true end
    local s = self.ledger.state
    local writer = s.writer
    return writer ~= nil and sender ~= self.me and s.characters[sender] == writer.account
end

function Sync:Known(sender)
    return self:Authority(sender) ~= nil or self:IsSource(sender)
end

function Sync:Admit(sender)
    local now = self.clock()
    local rate = self.rates[sender]
    if not rate or now >= rate.start + 10 then
        if not rate then
            if self.rateCount >= 80 then self.rates, self.rateCount = {}, 0 end
            self.rateCount = self.rateCount + 1
        end
        rate = {start = now, count = 0}
        self.rates[sender] = rate
    end
    rate.count = rate.count + 1
    return rate.count <= self.rate
end

-- The control messages that name the sender's replay rules (`r`). Each check is the handler's own shape check, so
-- malformed traffic still changes nothing; builds before the revision send these messages without `r`.
local RULED = {
    query = function() return true end,
    status = function() return true end,
    pull = function(message) return whole(message.n, 0, Sync.MAX_EVENTS) and isHead(message.h) end
}
RULED.tip = RULED.pull

local SEED = "Use the reviewed officer journal for this guild first; never start a second journal."
function Sync:HasSeed()
    local ledger = self.ledger
    local first = ledger.database.events[1]
    if self.rehearsal then
        if ledger.practice~="group" or not ledger.groupTest or ledger.groupTest.id~=self.rehearsal.scope then return false end
        if not first then return ledger.database.version==addon.Ledger.VERSION end
    end
    local key = first and first.data and first.data.guildKey
    return ledger.database.version == addon.Ledger.VERSION and first and first.kind == "setup"
        and first.version == addon.Ledger.EVENT_VERSION and type(key) == "string" and #key <= 25
        and key:match("^club:[1-9]%d*$") and (self.rehearsal~=nil or key == ledger.guildKey)
end

function Sync:Transmit(target, kind, fields)
    if self.practice() then return nil, "Practice mode never communicates" end
    if self.ledger.guildLock then return nil, tostring(self.ledger.guildLock) end
    if self.store.mode == "standalone" then return nil, "Sync is off" end
    if not self:HasSeed() then return nil, SEED end
    if not self.rehearsal then
        if self.builds[target] and not RULED[kind] then return nil,"Incompatible officer: update the addon." end
        if (kind=="batch" or kind=="dprop" or kind=="areq") and
            (not self:Authority(self.me) or not self:Authority(target) or self.member(target)~=true) then
            return nil,"Private records require a verified guild role."
        end
    end
    local scope = self.rehearsal and self.rehearsal.scope
    local guildKey = not self.rehearsal and self.ledger.guildKey or nil
    local copy = {}
    for key, value in pairs(fields or {}) do copy[key] = value end
    copy.g, copy.gk, copy.r = scope, guildKey, Sync.RULES
    fields = copy
    local ok, text = pcall(Wire.Pack, kind, fields)
    if not ok then return nil, clip(text, 120) end
    if #text > Wire.MAX_MESSAGE then return nil, "Message is too large (" .. #text .. " bytes)" end
    -- The kind lets the transport send small control messages before long transfers.
    return self.send(target, text, kind)
end

function Sync:Receive(sender, packet)
    if self.practice() or self.store.mode == "standalone" then return end
    if self.ledger.guildLock then return self:Drop("guild") end
    if not isName(sender) or sender == self.me then return end
    if not self:Known(sender) then return self:Drop("stranger") end
    if not self:HasSeed() then return self:Drop("guild") end
    if not self.rehearsal and self.member(sender) ~= true then return self:Drop("roster") end
    if not self:Admit(sender) then return self:Drop("rate") end
    local text, state, reason = self.assembler:Feed(sender, packet)
    if not text then
        if state == "partial" then self:Progress(sender)
        elseif state == "rejected" then self:Drop(tostring(reason)) end
        return
    end
    local message = Wire.Unpack(text)
    if not message then return self:Drop("malformed") end
    -- A group test copy reads only its own test's messages; any other copy reads only messages without a test id.
    if message.g ~= (self.rehearsal and self.rehearsal.scope)
        or self.rehearsal and message.gk~=nil then return self:Drop("scope") end
    if not self.rehearsal and message.gk ~= self.ledger.guildKey then return self:Drop("guild") end
    local ruled = RULED[message.t]
    if ruled and not self.rehearsal and ruled(message) then self:NoteBuild(sender, message.r) end
    if message.r ~= Sync.RULES then return self:Drop("version") end
    local handler = Sync.handlers[message.t]
    if not handler then return self:Drop("unknown") end
    local ok, err = pcall(handler, self, sender, message)
    if not ok then self:Alert("warn", "Sync " .. message.t .. " from " .. sender .. " failed: " .. clip(err, 120)) end
end

function Sync:Progress(sender)
    local out = self.outstanding
    if out and out.target == sender then out.deadline = math.max(out.deadline, self.clock() + Sync.PROGRESS_GRACE) end
end

function Sync:SetMode(mode, source)
    Check(Sync.MODES[mode], "Unknown sync mode")
    local store = self.store
    store.mode, store.source = mode, mode == "follow" and source or nil
    self.outstanding, self.lastCurrent, self.lastTip, self.tipped, self.pullTarget = nil, nil, nil, nil, nil
    if mode ~= "host" then self.offer, self.proposals = nil, nil end
    if mode ~= "follow" then self.incomingOffer, self.proposalOut = nil, nil end
    if mode == "host" then self:StartAudit(#self.ledger.database.events) end
    self.assembler:Reset()
    self:Changed()
end

-- Receipts are audited for the events after the point where this client first hosted or first matched the
-- writer, so the history a new replica copies in is not reported again. The point is kept from then on.
function Sync:StartAudit(n)
    local approvals = self.store.approvals
    if approvals.since == nil and whole(n, 0, Sync.MAX_EVENTS) then approvals.since = n end
end

function Sync:Follow(source)
    Check(not self.practice(), "Practice mode never communicates")
    Check(self:HasSeed(), SEED)
    Check(isName(source), "Name the source by full character name")
    Check(source ~= self.me, "A client cannot follow itself")
    Check(not self.offer, "Cancel the pending handover offer first")
    self:SetMode("follow", source)
    self.blocked = nil
    self.wantPull = true
    self:Settle()
    return true
end

function Sync:Host()
    Check(not self.practice(), "Practice mode never communicates")
    local s, store = self.ledger.state, self.store
    local writer = s.writer
    if writer then
        Check(s.characters[self.me] == writer.account, "The ledger writer is " .. writer.character
            .. ". Ask them to hand the ledger over, or the leader can take over.")
    else
        Check(s.config and Rules.RoleSource(s, self.me, "leader"),
            "Before the first handover, only the configured guild leader may host. Set up the ledger, host there, then hand it to one Loot Master.")
    end
    if store.mode == "host" then return true end
    Check(not self.blocked, "Sync is paused: " .. tostring(self.blocked and self.blocked.reason))
    if store.mode == "follow" then
        local count, head, ready = self:Position()
        local last = self.lastCurrent
        Check(ready, "Wait until the local chain has been computed")
        Check(last and last.n == count and last.h == head and self.clock() - last.at <= Sync.CURRENT_FRESH,
            "Confirm this replica is up to date first: /cdkp sync pull")
    end
    self:SetMode("host")
    self:Alert("warn", "This client now hosts the ledger. Only one client may host; a second host forks the journal.")
    self:Settle()
    return true
end

function Sync:Standalone()
    Check(not self.offer, "Cancel the pending handover offer first")
    self:SetMode("standalone")
    self.blocked, self.followers = nil, {}
    return true
end

function Sync:Resume()
    Check(self.blocked, "Sync is not paused")
    self.blocked = nil
    self:Alert("info", "Sync resumed after review; verification continues on the next exchange")
    self:Settle()
    return true
end

-- The characters of whoever records now: the replayed writer account, or the followed source before any handover.
function Sync:RecorderCharacters()
    local s, list = self.ledger.state, {}
    if s.writer then
        for character, account in pairs(s.characters) do
            if account == s.writer.account then list[#list + 1] = character end
        end
    elseif self.store.source then
        list[1] = self.store.source
    end
    table.sort(list)
    return list
end

-- True once every recorder character is known to be out of the group or disconnected; otherwise false and why.
-- A copy outside any group can't tell who left, so it never counts the recorder as gone.
function Sync:RecorderAway()
    local names = self:RecorderCharacters()
    if #names == 0 then return false, "No recorder is known to this copy" end
    local grouped = false
    for _, name in ipairs(self.members() or {}) do
        if name ~= self.me then grouped = true break end
    end
    if not grouped then return false, "This PC is not in a group, so it can't tell whether the recorder left" end
    for _, character in ipairs(names) do
        local state = self.connected(character)
        if state == true then return false, character .. " is still connected in your group" end
        if state ~= false then return false, "Can't tell whether " .. character .. " is still in your group" end
    end
    return true
end

-- Asks every other role holder in the group for its journal position before a Loot Master takes over. The query
-- says this client is taking over (c), so a copy that tries at the same time waits for whichever is first by name.
function Sync:AskCopies()
    Check(not self.practice(), "Practice mode never communicates")
    local count, head, ready = self:Position()
    Check(ready and head, "Wait until this copy's journal has been checked")
    local recorder, asked = {}, {}
    for _, name in ipairs(self:RecorderCharacters()) do recorder[name] = true end
    for _, name in ipairs(self.members() or {}) do
        if isName(name) and name ~= self.me and not recorder[name] and self:Authority(name) then
            asked[name] = true
            pcall(self.Transmit, self, name, "query", {c = true})
        end
    end
    self.takeoverCheck = {at = self.clock(), n = count, h = head, asked = asked, busy = {}}
    self:Changed()
    return true
end

-- Why this client could not take over recording by itself, or nil: its role, its mode, its journal and whether the
-- recorder is gone. The other copies in the group are not consulted here.
function Sync:TakeoverReady()
    if self.practice() then return "Practice mode never communicates" end
    local s = self.ledger.state
    if not s.config then return "This client has no guild records" end
    if not mayRecord(s, self.me) then return "Only a Loot Master or the guild leader can take over recording" end
    if s.writer and s.characters[self.me] == s.writer.account then return "You are already the ledger writer" end
    if self.store.mode ~= "follow" then return "Follow the recorder first, so this copy stays up to date" end
    if self.blocked then return "Sync is paused: " .. tostring(self.blocked.reason) end
    if self.offer then return "Cancel the pending handover offer first" end
    local count, head, ready = self:Position()
    if not (ready and head) then return "Wait until this copy's journal has been checked" end
    if self.outstanding and self.outstanding.deadline > self.clock() then
        return "Still copying from " .. self.outstanding.target
    end
    local away, why = self:RecorderAway()
    if not away then return why end
    local last = self.lastCurrent
    if not (last and last.n == count and last.h == head) then
        return "The recorder never confirmed that this copy is complete; a backup with a confirmed copy should take over"
    end
end

-- True while this client is checking a takeover it could carry out. Its status answers say so (k), and a copy with
-- the same journal and a later name then waits for it instead of taking over too.
function Sync:TakeoverActive()
    local check = self.takeoverCheck
    if not check or self.clock() - check.at > Sync.TAKEOVER_FRESH then return false end
    return self:TakeoverReady() == nil
end

-- Why this client may not take over recording yet, or nil. On top of TakeoverReady, the other copies in the group are
-- asked first. None may already record, hold a newer or different journal, or be taking over right now with the
-- same journal and an earlier name. The second value is "ask" when the copies have to be asked, and "wait" while
-- answers are due: up to a few seconds per copy, because every message waits about a second in each client's queue.
function Sync:TakeoverBlocker()
    local why = self:TakeoverReady()
    if why then return why end
    local s, now = self.ledger.state, self.clock()
    local count, head = self:Position()
    local check = self.takeoverCheck
    if not check or check.n ~= count or check.h ~= head or now - check.at > Sync.TAKEOVER_FRESH then
        return "The other copies in the group have to be asked first", "ask"
    end
    local names, seen = {}, {}
    local function add(name)
        if not seen[name] then seen[name], names[#names + 1] = true, name end
    end
    for name in pairs(check.asked) do add(name) end
    for name, at in pairs(self.contenders) do
        if name ~= self.me and now - at <= Sync.TAKEOVER_FRESH then add(name) end
    end
    -- Sorted, and the most important reason first, so every client explains the same situation the same way.
    table.sort(names)
    local found, silent, busy, first = {}, 0, 0, nil
    for _, name in ipairs(names) do
        local peer = self.peers[name]
        -- Only an answer that compares with this journal counts; a copy still checking its own is still due.
        local answered = peer and peer.at >= check.at and peer.relation ~= nil and peer.relation ~= "unknown"
        local contending = name < self.me and mayRecord(s, name)
            and (now - (self.contenders[name] or -math.huge) <= Sync.TAKEOVER_FRESH or answered and peer.k == true)
        if not answered then
            if self.connected(name) ~= false then
                if contending then first = first or name
                elseif check.busy[name] then busy = busy + 1
                else silent = silent + 1 end
            end
        else
            -- A host behind this journal is an old recorder that never heard of a later takeover, not a recorder.
            local verdict = peer.role == "host" and (peer.relation == "same" or peer.relation == "behind") and "host"
                or peer.relation == "behind" and "newer"
                or peer.relation == "fork" and "differs"
                or peer.relation == "same" and contending and "first"
                or nil
            if verdict and not found[verdict] then found[verdict] = {name = name, n = peer.n} end
        end
    end
    if found.host then return found.host.name .. " already records; follow them instead" end
    if found.newer then
        return found.newer.name .. " has a newer copy (" .. tostring(found.newer.n)
            .. " events). Follow them first to catch up, or let them take over"
    end
    if found.differs then
        return found.differs.name .. "'s copy differs from this one; compare with GitHub before anyone takes over"
    end
    if found.first then
        return found.first.name .. " is taking over too and is first in line; this copy follows them once they do"
    end
    if first then return "Waiting for " .. first .. ", who is taking over too, to answer", "wait" end
    local waited = now - check.at
    if busy > 0 and waited < Sync.TAKEOVER_WAIT_MAX then
        return "Waiting for " .. busy .. " other cop" .. (busy == 1 and "y" or "ies") .. " to finish checking "
            .. (busy == 1 and "its journal" or "their journals"), "wait"
    end
    local allowed = math.min(Sync.TAKEOVER_WAIT + Sync.TAKEOVER_PER_COPY * #names, Sync.TAKEOVER_WAIT_MAX)
    if silent > 0 and waited < allowed then
        return "Waiting for " .. silent .. " other cop" .. (silent == 1 and "y" or "ies") .. " to answer", "wait"
    end
end

-- Emergency path when the writer cannot hand over. The guild leader may always take the ledger back; a Loot
-- Master may take it only when TakeoverBlocker allows. It records a handover to this character; if the old
-- writer is still active, their later events no longer replay.
function Sync:Takeover(reason)
    Check(not self.practice(), "Practice mode never communicates")
    local s = self.ledger.state
    local leader = s.config and Rules.RoleSource(s, self.me, "leader")
    if leader then
        Check(s.writer, "No writer is recorded yet; use /cdkp sync host instead")
        Check(s.characters[self.me] ~= s.writer.account, "You are already the ledger writer")
        Check(not self.blocked, "Sync is paused: " .. tostring(self.blocked and self.blocked.reason)
            .. ". Review it and run /cdkp sync resume before taking over.")
        addon.Text(reason, "Takeover reason")
        Check(not self.offer, "Cancel the pending handover offer first")
    else
        Check(s.config and Rules.RoleSource(s, self.me, "lootmasters"),
            "Only the guild leader or a Loot Master can take over the ledger")
        addon.Text(reason, "Takeover reason")
        local blocker, step = self:TakeoverBlocker()
        if step == "ask" then
            self:AskCopies()
            error("Asked the other copies in your group; take over again in a few seconds.", 0)
        end
        Check(not blocker, blocker)
    end
    local previous = self:RecorderCharacters()
    local asked = self.takeoverCheck and self.takeoverCheck.asked or {}
    self.override, self.takingOver = "handover", true
    local ok, err = pcall(self.ledger.Execute, self.ledger, "handover",
        {to = self.me, reason = reason, takeover = not leader or nil})
    self.override, self.takingOver = nil, nil
    if not ok then error(err, 0) end
    if self.store.mode ~= "host" then self:SetMode("host") end
    self.takeoverCheck = nil
    -- Everyone asked hears about the next events; their clients switch to this copy only after checking that it
    -- continues theirs with this takeover. The old recorder is told when it comes back (GroupChanged, Survey).
    for name in pairs(asked) do self:Register(name) end
    if leader then
        self:Alert("warn", "You took over the ledger. Other clients must follow you with /cdkp sync follow "
            .. self.me .. "; if the previous writer is still active their journal has forked.")
    else
        self:Alert("warn", "You took over recording from " .. table.concat(previous, ", ") .. ". Tell the raid. "
            .. "Copies in your group switch to you when your next update reaches them; anyone left behind can "
            .. "follow you in Sync status.")
    end
    -- The takeover was already tipped while nobody was registered, so tell the new followers now.
    self:Tip()
    return true
end

function Sync:WriteGuard(kind, data)
    local mode = self.store.mode
    if kind=="setup" and not self.practice() and not self.rehearsal and self.store.missingSeed then error(SEED,0) end
    -- Practice writes go only to the disposable fictional ledger, so sync authority does not apply.
    if mode == "standalone" or self.override == kind or self.practice() then return end
    if mode == "follow" then
        error("This client is a read-only replica of " .. tostring(self.store.source)
            .. ". Ask the ledger writer to record this, or take over with /cdkp sync host.", 0)
    end
    if self.blocked then error("Sync is paused: " .. self.blocked.reason, 0) end
    if self.offer then
        error("A handover to " .. self.offer.to .. " is pending. Wait for it or cancel it with /cdkp sync cancel.", 0)
    end
    local s, writer = self.ledger.state, self.ledger.state.writer
    if writer then
        Check(s.characters[self.me] == writer.account, "This client is no longer the ledger writer; follow the recorded writer")
    else
        Check(s.config and Rules.RoleSource(s, self.me, "leader"),
            "Only the configured guild leader may write before the first handover")
    end
end

-- Follow-mode source: an online character of the replayed writer account, else the explicit source.
function Sync:Target()
    local s = self.ledger.state
    local writer = s.writer
    if writer then
        local found
        for character, account in pairs(s.characters) do
            if account == writer.account and character ~= self.me and self.online(character) == true
                and self.connected(character) ~= false and (not found or character < found) then found = character end
        end
        if found then return found end
    end
    return self.store.source
end

function Sync:Pull(force)
    local store = self.store
    if store.mode ~= "follow" then return nil, "This client does not follow a source" end
    if self.blocked then return nil, "Sync is paused: " .. self.blocked.reason end
    local target = self:Target()
    if not target then return nil, "No source is set; use /cdkp sync follow <character>" end
    local count, head, ready = self:Position()
    if not ready then
        self.wantPull = true
        return nil, self.chain.failure or "The local chain is still being computed"
    end
    local out, now = self.outstanding, self.clock()
    if out and out.deadline > now and not force then return nil, "A transfer from " .. out.target .. " is in progress" end
    local ok, sent, why = pcall(self.Transmit, self, target, "pull", {n = count, h = head})
    if not ok then sent, why = nil, clip(sent, 160) end
    if not sent then
        -- The source can't be reached now (left the group, messaging restricted): ask again after the refresh
        -- interval or when the group changes, and say so once instead of on every frame.
        self.lastContact = now
        if not force and why ~= self.pullProblem then
            self:Alert("warn", "Can't ask " .. target .. " for the journal: " .. tostring(why))
        end
        self.pullProblem = why
        return nil, why
    end
    self.pullProblem = nil
    self.outstanding = {target = target, n = count, sent = now, deadline = now + Sync.PULL_TIMEOUT}
    self.pullTarget = target
    self:Changed()
    return true
end

function Sync:Query(target)
    Check(isName(target), "Name the character by full character name")
    return self:Transmit(target, "query", {})
end

function Sync:StatusFields()
    local count, head = self:Position()
    local writer = self.ledger.state.writer
    return {n = count, h = head, busy = head == nil or nil, role = self.store.mode, w = writer and writer.character or "",
        b = self.blocked and clip(self.blocked.reason, 80) or nil, a = self.version,
        k = self:TakeoverActive() or nil, s = self:WriterSince()}
end

function Sync:Register(sender)
    local now = self.clock()
    if not self.followers[sender] then
        local oldest, oldestAt, total = nil, math.huge, 0
        for name, record in pairs(self.followers) do
            total = total + 1
            if record.at < oldestAt then oldest, oldestAt = name, record.at end
        end
        if total >= Sync.MAX_FOLLOWERS then self.followers[oldest] = nil end
    end
    self.followers[sender] = {at = now}
end

-- A tip names the recorder this journal has and when it took the pen, so a client that hears it from a copy knows
-- whom to ask, and a host can tell an older recorder's journal from a takeover of its own.
function Sync:TipFields()
    local count, head = self:Position()
    local writer = self.ledger.state.writer
    return {n = count, h = head, w = writer and writer.character or nil, s = self:WriterSince()}
end

function Sync:Tip()
    local _, head = self:Position()
    if not head then return end
    local now, fields = self.clock(), self:TipFields()
    -- One unreachable recipient (left the group, transport refused) must not stop the others' tips.
    for name, record in pairs(self.followers) do
        if now - record.at > Sync.FOLLOWER_TTL then self.followers[name] = nil
        else pcall(self.Transmit, self, name, "tip", fields) end
    end
end

-- Characters of the accounts that recorded before the current writer: the guild leader, who hosts before any
-- handover, and everyone named in the journal's latest handovers. Taken from the journal, so a host still knows them
-- after a reload.
function Sync:PreviousRecorders()
    local events = self.ledger.database.events
    if self.previous and self.previous.n == #events then return self.previous.list end
    local s, accounts, found = self.ledger.state, {}, 0
    -- Names recorded before 0.1.45 may carry a realm part; resolve them as the role lists do.
    local function owner(name)
        local registered = isName(name) and Rules.RegisteredName(s, name)
        return registered and s.characters[registered]
    end
    local leader = s.config and owner(s.config.leader)
    if leader then accounts[leader] = true end
    for index = #events, 1, -1 do
        local e = events[index]
        if type(e) == "table" and e.kind == "handover" and type(e.data) == "table" then
            for _, name in pairs({e.actor, e.data.to}) do
                local account = owner(name)
                if account then accounts[account] = true end
            end
            found = found + 1
            if found >= Sync.RECORDER_HISTORY then break end
        end
    end
    local current, list = s.writer and s.writer.account, {}
    for character, account in pairs(s.characters) do
        if accounts[account] and account ~= current and character ~= self.me then list[#list + 1] = character end
    end
    table.sort(list)
    self.previous = {n = #events, list = list}
    return list
end

-- A host asks the other role holders in its group for their journal position, so it notices when someone recorded
-- past it while it was away (a takeover). Rate limited; tried again until its journal is hashed and it is grouped.
-- A group test has one recorder, its host, so a test host has nothing to ask.
function Sync:Survey()
    if self.practice() or self.store.mode ~= "host" or self.rehearsal then return end
    local now = self.clock()
    if self.surveyed and now - self.surveyed < Sync.SURVEY_COOLDOWN then return end
    local _, head, ready = self:Position()
    if not (ready and head) then return end
    local asked = false
    for _, name in ipairs(self.members() or {}) do
        if isName(name) and name ~= self.me and self:Authority(name) and self.connected(name) ~= false then
            local ok, sent = pcall(self.Transmit, self, name, "query", {})
            asked = asked or (ok and sent ~= nil and sent ~= false)
        end
    end
    if asked then self.surveyed = now end
end

-- The group changed. A host tells earlier recorders that are back about its journal and asks the others whether
-- anyone recorded past it; a copy that couldn't reach its recorder asks again. Runs at most every RETIP_COOLDOWN,
-- the last change included (see Tick).
function Sync:GroupChanged()
    if self.practice() or self.store.mode == "standalone" then return end
    self.regroupDue = true
end

function Sync:Regroup()
    self.regroupDue, self.regrouped = nil, self.clock()
    if self.store.mode == "host" then
        local fields = self:TipFields()
        if fields.h then
            for _, name in ipairs(self:PreviousRecorders()) do
                if not self.followers[name] and self.connected(name) ~= false then
                    pcall(self.Transmit, self, name, "tip", fields)
                end
            end
        end
        self:Survey()
    elseif self.store.mode == "follow" and not self.blocked and self.pullProblem then
        self:Pull()
    end
end

-- Another client holds a longer journal that continues this one. A host stops writing. If the recorder that journal
-- names may record, this client asks it for the rest and follows it once that continues with its takeover.
function Sync:Behind(sender, n, recorder)
    recorder = isName(recorder) and recorder ~= self.me and recorder or nil
    local switch = recorder ~= nil and self:MayMigrate(recorder)
    if self.store.mode == "host" and not self.blocked then
        local reason = sender .. " holds " .. n .. " events but this host has " .. #self.ledger.database.events
        self:Alert("error", reason .. (switch and ("; writing is paused. If " .. recorder
            .. " took over recording, this client follows them.")
            or "; writing is paused until you review it with /cdkp sync resume."))
        self.blocked = {reason = reason, at = self.clock(), behind = true}
        self:Changed()
    end
    if switch then self:Migrate(recorder) end
end

-- A client that still hosts an older copy of this journal never heard of the recorder that came after it. Tell it,
-- at most once a minute.
function Sync:TellStale(host, theirWriter)
    local writer = self.ledger.state.writer
    if not writer or theirWriter == writer.character then return end
    local now = self.clock()
    self.toldStale = self.toldStale or {}
    if self.toldStale[host] and now - self.toldStale[host] < 60 then return end
    self.toldStale[host] = now
    pcall(self.Transmit, self, host, "tip", self:TipFields())
end

function Sync:BuildBatch(after)
    local events = self.ledger.database.events
    local list, bytes = {}, 0
    for index = after + 1, math.min(#events, after + Sync.BATCH_EVENTS) do
        local size = #Wire.Encode(events[index])
        if size > Sync.BATCH_BYTES then
            if #list == 0 then return nil, index end
            break
        end
        if bytes + size > Sync.BATCH_BYTES then break end
        list[#list + 1] = events[index]
        bytes = bytes + size + 1
    end
    local last = after + #list
    return {from = after + 1, prev = self.chain:HeadAt(after), head = self.chain:HeadAt(last), events = list}
end

-- "behind" (the peer has more events; that alone doesn't mean they continue this journal), "same", "ahead"
-- (consistent prefix) or "fork"; "unknown" while hashing. No side effects.
function Sync:Relation(n, head)
    if not self.chain:Ready() then return "unknown" end
    local count = #self.ledger.database.events
    if n > count then return "behind" end
    if self.chain:HeadAt(n) ~= head then return "fork" end
    return n == count and "same" or "ahead"
end

function Sync:Compare(sender, n, head)
    local relation = self:Relation(n, head)
    if relation == "fork" then self:Fork(sender, n) end
    return relation
end

-- The journal event at which the current writer took the pen; 0 before any handover.
function Sync:WriterSince()
    local writer = self.ledger.state.writer
    return writer and writer.since or 0
end

function Sync:AlertOnce(level, key, text)
    self.alerted = self.alerted or {}
    if self.alerted[key] then return end
    self.alerted[key] = true
    self:Alert(level, text)
end

-- Name incompatible officers without pausing the current recorder or other compatible clients.
function Sync:NoteBuild(sender, revision)
    local build
    if revision == nil then build = "older"
    elseif not whole(revision, 0, 1e6) then return
    elseif revision < Sync.RULES then build = "older"
    elseif revision > Sync.RULES then build = "newer" end
    if self.builds[sender] == build then return end
    if build and not self.builds[sender] then
        local total = 0
        for _ in pairs(self.builds) do total = total + 1 end
        if total >= Sync.MAX_PEERS then return end
    end
    self.builds[sender] = build
    if build == "older" then
        self:AlertOnce("warn", "old:" .. sender, sender .. " runs an older PwB Loot build: update the addon. No journal exchange.")
    elseif build == "newer" then
        self:AlertOnce("warn", "new:" .. sender, "This PC runs an older PwB Loot build than " .. sender
            .. ": update the addon. No journal exchange.")
    end
    self:Changed()
end

-- The role holders heard on an older build, and those on a newer one than this PC, by name.
function Sync:Builds()
    local older, newer = {}, {}
    for name, build in pairs(self.builds) do
        local list = build == "older" and older or newer
        list[#list + 1] = name
    end
    table.sort(older)
    table.sort(newer)
    return older, newer
end

-- What a host makes of another client's longer or different journal, from a tip or a status answer. A paused copy is
-- ignored. A journal whose writer took the pen before this one's did (an old recorder that kept recording, or a copy
-- of it) was replaced by this journal: say so once and tell that client, which then pauses itself. Otherwise someone
-- took over this journal, or two writers took over at the same point: pause, and follow the named recorder if its
-- journal continues this one. Older clients don't say when their writer took over and get the cautious pause.
function Sync:HostSees(sender, relation, n, writer, since, paused)
    if paused then return end
    -- The group test host's copy is the test's record: a joined player's copy that differs never pauses it.
    if self.rehearsal then
        return self:AlertOnce("warn", "test:" .. sender, sender .. "'s group test copy differs from yours at event " .. n
            .. "; yours stays the test's record. They can press Re-sync my copy.")
    end
    local mine = self:WriterSince()
    if since ~= nil and since < mine then
        self:AlertOnce("warn", "stale:" .. sender, sender .. " holds a journal from before this one's recorder took over "
            .. "at event " .. mine .. " (recorder there: " .. (isName(writer) and writer or "unknown")
            .. "); nothing was merged. Anything recorded only there must be entered again.")
        self:TellStale(sender, writer)
        return
    end
    if relation == "behind" then self:Behind(sender, n, writer)
    else self:Fork(sender, n) end
end

function Sync:Fork(sender, n)
    local reason = sender .. " holds a different journal at event " .. n .. "; nothing was merged"
    local mode = self.store.mode
    -- A group test host's copy is the test's record, so a copy that differs never pauses it.
    local blocks = mode == "host" and not self.rehearsal or (mode == "follow" and self:IsSource(sender))
    -- Every later tip or status from the same peer reports the same divergence; one alert per pause is enough.
    if blocks and self.blocked and self.blocked.with == sender then return end
    local text = reason .. ". Reconcile through the GitHub ledger, then run /cdkp sync resume."
    if mode == "follow" and blocks then text = reason .. ". Reconcile through GitHub, then /cdkp sync resume. Loot Masters: /cdkp sync propose." end
    -- A group test copy is thrown away, never reconciled; Try Changes offered makes this fork on purpose.
    local level = "error"
    if self.rehearsal then
        level = "warn"
        text = reason .. (mode == "host" and ". Your copy stays the test's record; that player can press Re-sync my copy."
            or ". Group test copy: Try Changes offered goes on by itself; otherwise press Re-sync my copy.")
    end
    -- A copy that doesn't pause is told once per sender, not on every later update from it.
    if not blocks then return self:AlertOnce(level, "fork:" .. sender, text) end
    self:Alert(level, text)
    self.blocked = {reason = reason, at = self.clock(), fork = mode == "follow" or nil, with = sender}
    self:Changed()
end

function Sync:Confirm(sender, n, head)
    self.lastCurrent = {from = sender, at = self.clock(), n = n, h = head}
    self.lastContact = self.lastCurrent.at
    self:StartAudit(n)
end

function Sync:Peer(sender, fields)
    if not self.peers[sender] then
        local oldest, oldestAt, total = nil, math.huge, 0
        for name, record in pairs(self.peers) do
            total = total + 1
            if record.at < oldestAt then oldest, oldestAt = name, record.at end
        end
        if total >= Sync.MAX_PEERS then self.peers[oldest] = nil end
    end
    fields.at = self.clock()
    self.peers[sender] = fields
end

local function refuse(self, sender, why)
    self.refused = self.refused or {}
    local now = self.clock()
    if self.refused[sender] and now - self.refused[sender] < 30 then return end
    self.refused[sender] = now
    return self:Transmit(sender, "nack", {why = why})
end

function Sync.handlers.query(self, sender, m)
    if not self:Authority(sender) then return refuse(self, sender, "auth") end
    -- A copy asking because it is taking over; one with the same journal and a later name waits for it.
    if m.c == true and mayRecord(self.ledger.state, sender) then self.contenders[sender] = self.clock() end
    return self:Transmit(sender, "status", self:StatusFields())
end

function Sync.handlers.status(self, sender, m)
    local role = (m.role == "host" or m.role == "follow") and m.role or nil
    local peer = {n = whole(m.n, 0, Sync.MAX_EVENTS) and m.n or nil, h = isHead(m.h) and m.h or nil, role = role,
        w = type(m.w) == "string" and clip(m.w, 64) or nil, busy = m.busy == true, b = type(m.b) == "string" and clip(m.b, 80) or nil,
        a = type(m.a) == "string" and clip(m.a, 20) or nil, k = m.k == true or nil,
        s = whole(m.s, 0, Sync.MAX_EVENTS) and m.s or nil}
    self:Peer(sender, peer)
    if peer.n and peer.h then
        if self.store.mode == "host" then
            peer.relation = self:Relation(peer.n, peer.h)
            if peer.relation == "behind" or peer.relation == "fork" then
                self:HostSees(sender, peer.relation, peer.n, peer.w, peer.s, peer.b ~= nil)
            end
        else
            peer.relation = self:Compare(sender, peer.n, peer.h)
            if peer.relation == "same" and self:IsSource(sender) then self:Confirm(sender, peer.n, peer.h) end
            if peer.relation == "behind" and self.store.mode == "follow" and self:IsSource(sender) then self:Pull() end
        end
        if role == "host" and peer.relation == "ahead" then self:TellStale(sender, peer.w) end
    end
    -- A copy asked for a takeover that is still checking its own journal is asked again shortly (see Tick).
    local check = self.takeoverCheck
    if check and check.asked[sender] then
        local comparable = peer.relation ~= nil and peer.relation ~= "unknown"
        check.busy[sender] = not comparable and (check.busy[sender] or self.clock() + Sync.BUSY_ASK) or nil
    end
    self:Changed()
end

function Sync.handlers.pull(self, sender, m)
    if not (whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h)) then return end
    if not self:Authority(sender) then return refuse(self, sender, "auth") end
    if m.n == 0 and not self.rehearsal then return refuse(self, sender, "seed") end
    local count, head, ready = self:Position()
    if self.chain.failure then return self:Transmit(sender, "nack", {why = "chain"}) end
    if not ready then return self:Transmit(sender, "nack", {why = "busy"}) end
    if m.n > count then
        -- Remembered, so the tip sent once this client has caught up reaches it instead of leaving it to poll.
        self:Register(sender)
        return self:Transmit(sender, "nack", {why = "ahead", n = count})
    end
    if self.chain:HeadAt(m.n) ~= m.h then
        self:Alert("warn", sender .. " reported a journal that diverges from this one at event " .. m.n)
        return self:Transmit(sender, "nack", {why = "fork", n = m.n})
    end
    self:Register(sender)
    if m.n == count then return self:Transmit(sender, "current", {n = count, h = head}) end
    local now, last = self.clock(), self.served[sender]
    if last and last.n == m.n and now - last.at < Sync.SERVE_COOLDOWN then
        return self:Transmit(sender, "nack", {why = "busy"})
    end
    local batch, oversize = self:BuildBatch(m.n)
    if not batch then return self:Transmit(sender, "nack", {why = "big", n = oversize}) end
    self.served[sender] = {n = m.n, at = now}
    return self:Transmit(sender, "batch", batch)
end

function Sync.handlers.current(self, sender, m)
    if not (whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h)) then return end
    local relation = self:Compare(sender, m.n, m.h)
    local tip = self.lastTip
    if relation == "same" and tip and tip.from == sender and tip.n > m.n then return end
    local out = self.outstanding
    if out and out.target == sender and out.n == m.n then self.outstanding = nil end
    if relation == "same" and self:IsSource(sender) then self:Confirm(sender, m.n, m.h) end
    self:Changed()
end

function Sync.handlers.tip(self, sender, m)
    if not (whole(m.n, 0, Sync.MAX_EVENTS) and isHead(m.h)) then return end
    -- The recorder the tip names: the sender itself, or the client whose journal the sender copies. Older clients'
    -- tips name nobody and come only from their recorder.
    local recorder = isName(m.w) and m.w or sender
    if self.store.mode == "host" then
        local relation = self:Relation(m.n, m.h)
        if relation == "behind" or relation == "fork" then
            self:HostSees(sender, relation, m.n, recorder, whole(m.s, 0, Sync.MAX_EVENTS) and m.s or nil, false)
        end
        return
    end
    local relation, mode = self:Compare(sender, m.n, m.h), self.store.mode
    -- The source's own statement of its head: reaching it confirms this copy as a "current" reply would.
    if self:IsSource(sender) then self.lastTip = {from = sender, n = m.n, h = m.h} end
    if relation == "same" and self:IsSource(sender) then self:Confirm(sender, m.n, m.h) end
    if relation == "unknown" and mode == "follow" and self:IsSource(sender) then self.wantPull = true end
    if relation == "behind" then
        if mode == "follow" and self:IsSource(sender) then self:Pull()
        else self:Behind(sender, m.n, recorder) end
    end
end

-- A longer journal from a Loot Master or the leader may be a takeover of this client's recorder, or of this host.
-- The client asks for it and switches only if it continues this journal with that sender's own takeover.
function Sync:MayMigrate(sender)
    if self.practice() then return false end
    local s = self.ledger.state
    if not (Rules.RoleSource(s, sender, "lootmasters") or Rules.RoleSource(s, sender, "leader")) then return false end
    local refused = self.noMigrate
    if refused and refused.to == sender and refused.n == #self.ledger.database.events then return false end
    local mode = self.store.mode
    if mode == "host" then return not self.blocked or self.blocked.behind == true end
    return mode == "follow" and not self.blocked and not self:IsSource(sender) and self:RecorderAway() == true
end

function Sync:Migrate(sender)
    local count, head, ready = self:Position()
    if not (ready and head) then return end
    local now, current = self.clock(), self.migrating
    if current and current.to == sender and now - current.at < Sync.PULL_TIMEOUT then return end
    self.migrating = {to = sender, at = now}
    local ok, sent = pcall(self.Transmit, self, sender, "pull", {n = count, h = head})
    if not (ok and sent) then self.migrating = nil end
end

local NACK = {
    seed = "requires a reviewed officer journal; no private journal was sent to an empty client",
    auth = "is not accepting this character: it holds no role in their ledger",
    busy = "is busy; the request is retried automatically",
    fork = "reports that this journal diverges from theirs",
    ahead = "has fewer events than this replica",
    big = "cannot send an event that is too large for chat; transfer the journal with SavedVariables or the GitHub ledger",
    chain = "cannot hash its journal and is not serving"
}

-- Right after a handover the new writer has not fetched the handover event yet, so it is exactly one event
-- behind this replica; its "ahead" refusal is then expected and not worth an alert.
function Sync:JustHandedTo(sender, theirs)
    local events = self.ledger.database.events
    local last = events[#events]
    return theirs == #events - 1 and last ~= nil and last.kind == "handover" and type(last.data) == "table"
        and last.data.to == sender
end

function Sync.handlers.nack(self, sender, m)
    local why = m.why
    if type(why) ~= "string" or not NACK[why] then return end
    if self.migrating and self.migrating.to == sender then
        self.migrating = nil
        -- A copy that differs is not asked again on every later tip; that would repeat the same alert.
        if why == "fork" then self.noMigrate = {to = sender, n = #self.ledger.database.events} end
    end
    local out = self.outstanding
    if out and out.target == sender then
        self.outstanding = nil
        -- Without this the next tick would ask again at once. A busy source is asked again soon; one that
        -- refuses is asked again only after the refresh interval.
        self.lastContact = self.clock() - (why == "busy" and Sync.REFRESH - Sync.BUSY_RETRY or 0)
    end
    if why == "fork" then
        self:Fork(sender, whole(m.n, 0, Sync.MAX_EVENTS) and m.n or #self.ledger.database.events)
    elseif why ~= "busy" then
        if not (why == "ahead" and self:JustHandedTo(sender, whole(m.n, 0, Sync.MAX_EVENTS) and m.n)) then
            self:Alert(why == "ahead" and "info" or "warn", sender .. " " .. NACK[why])
        end
        if why == "big" and self.store.mode == "follow" and self:IsSource(sender) then
            self.blocked = {reason = "an event is too large to sync over chat", at = self.clock()}
        end
    end
    self:Changed()
end

function Sync.handlers.batch(self, sender, m)
    if not self:HasSeed() or not self.rehearsal and (not self:Authority(self.me) or not self:Authority(sender)) then
        return self:Drop("authority")
    end
    -- A batch from someone other than the source is accepted only while switching to them (see Migrate): a
    -- replica whose recorder is gone, or a host that paused because this sender holds more events.
    local mode, migrating = self.store.mode, self.migrating
    local switching = migrating ~= nil and migrating.to == sender and self.clock() - migrating.at <= Sync.PULL_TIMEOUT
        and (mode == "follow" and not self.blocked and not self:IsSource(sender)
            or mode == "host" and self.blocked ~= nil and self.blocked.behind == true)
    if not switching and (mode ~= "follow" or self.blocked) then return end
    if not (whole(m.from, 1, Sync.MAX_EVENTS) and isHead(m.prev) and isHead(m.head) and isList(m.events)
        and #m.events >= 1 and #m.events <= Sync.BATCH_EVENTS) then return end
    for _, event in ipairs(m.events) do
        if type(event) ~= "table" or event.version ~= addon.Ledger.EVENT_VERSION then
            self:Alert("warn", "Incompatible journal from " .. sender .. ": update the addon. Batch not applied.")
            return self:Drop("version")
        end
    end
    if not switching and not self:IsSource(sender) then
        return self:Alert("warn", "Ignored a journal batch from " .. sender .. ": it is not this replica's source")
    end
    local events = self.ledger.database.events
    local count = #events
    if not self.chain:Ready() then return end
    if m.from <= count then return end
    if m.from ~= count + 1 then return self:Alert("warn", sender .. " sent events " .. m.from .. "+ but this replica has " .. count) end
    local out = self.outstanding
    if out and out.target == sender and out.n == count then self.outstanding = nil end
    if m.prev ~= self.chain:HeadAt(count) then
        if switching then self.migrating, self.noMigrate = nil, {to = sender, n = count} end
        return self:Fork(sender, count)
    end
    local ok, tipHead, heads = pcall(Chain.Extend, m.prev, m.events)
    if not ok or tipHead ~= m.head then
        if switching then self.migrating = nil end
        return self:Alert("error", "A journal batch from " .. sender .. " failed its integrity check and was discarded")
    end
    if switching then
        -- Only that sender's own takeover may come next; nothing earlier is taken from anyone but the source.
        local first = m.events[1]
        local data = type(first.data) == "table" and first.data or {}
        local s = self.ledger.state
        local takeover = first.kind == "handover" and first.actor == sender and data.to == sender
            and (data.takeover == true or Rules.RoleSource(s, sender, "leader") ~= nil)
        self.migrating = nil
        if not takeover then
            -- Not retried for this sender until this copy changes, so each later tip does not repeat the warning.
            self.noMigrate = {to = sender, n = count}
            return self:Alert("warn", sender .. " holds a longer journal, but this copy is missing events from before "
                .. "their takeover, so nothing was copied. If " .. sender .. " records now, follow them in Sync status "
                .. "(/cdkp sync follow|" .. sender .. ").")
        end
        self:SetMode("follow", sender)
        self.blocked = nil
        self:Alert("info", sender .. " took over recording; this client now follows them")
    end
    self.applying = true
    local applied, failure = 0, nil
    for index, event in ipairs(m.events) do
        local good, err = pcall(self.ledger.AppendVerified, self.ledger, event)
        if not good then failure = err break end
        applied = index
    end
    self.applying = false
    if applied > 0 then
        local kept = {}
        for index = 1, applied do kept[index] = heads[index] end
        self.chain:Adopt(m.from, kept)
        self.lastCurrent = nil
        self.lastContact = self.clock()
        -- Reaching the head the source last tipped confirms this copy without waiting for its "current" reply.
        local tip, count, head = self.lastTip, self:Position()
        if not failure and tip and tip.from == sender and tip.n == count and tip.h == head then
            self:Confirm(sender, count, head)
        end
    end
    if failure then
        local reason = "event " .. (count + applied + 1) .. " from " .. sender .. " was refused: " .. clip(failure, 120)
        self:Alert("error", "Sync is paused because " .. reason .. ". Update PwB Loot on every client or reconcile through the GitHub ledger.")
        self.blocked = {reason = reason, at = self.clock()}
    end
    self:Settle()
    if not failure and applied == #m.events and self.store.mode == "follow" then self:Pull(true) end
    self:Changed()
end

-- Hashing is incremental and time-budgeted, so login and frames never stall on a long journal.
function Sync:Settle()
    if self.applying or self.store.mode == "standalone" or self.practice() then return end
    local chain = self.chain
    if not chain:Ready() and not chain.failure then
        local _, _, failure = chain:Step(nil, self.budget)
        if failure then
            self:Alert("error", failure .. ". Sync cannot serve or verify this journal; the local ledger is unaffected.")
        end
    end
    local head = chain:Head()
    if not head then return end
    if self.tipped ~= head then
        self.tipped = head
        self:Tip()
    end
    -- A host that has just started (or reloaded) checks once whether anyone recorded past it meanwhile.
    if self.store.mode == "host" and not self.surveyed then self:Survey() end
    if self.store.mode == "follow" and not self.blocked and (self.wantPull or self:Target() ~= self.pullTarget) then
        self.wantPull = false
        self:Pull()
    end
end

function Sync:OnEvent(entry)
    -- A paused (practice) client must not audit or react to the temporary journal: its alerts are saved.
    if self.store.mode == "standalone" or self.practice() then return end
    if self.Audit then self:Audit(entry) end
    if entry.kind == "handover" then self:OnWriterChange(entry) end
    if not self.applying then self:Settle() end
end

-- A host whose replay names another writer demotes itself; a follower named writer flips only if it
-- accepted that exact handover (or the leader is taking over), so no client becomes writer unasked.
function Sync:OnWriterChange(entry)
    local s = self.ledger.state
    local writer = s.writer
    if not writer then
        if self.store.mode == "host" and not (s.config and Rules.RoleSource(s, self.me, "leader")) then
            self:SetMode("standalone")
            self:Alert("warn", "This saved sync host is not the configured guild leader and no writer is recorded; sync was turned off. Start again from the leader.")
        end
        return
    end
    local mine = s.characters[self.me] == writer.account
    local mode = self.store.mode
    if mine and mode == "follow" then
        local accepted = self.store.accepted
        local expected = accepted ~= nil and entry ~= nil and entry.kind == "handover" and entry.data.to == self.me
            and entry.id == accepted.n + 1 and accepted.expires > self.clock()
        if self.takingOver or expected then
            self:SetMode("host")
            self.store.accepted = nil
            -- The previous writer now follows this client, so it is told about every later event.
            if entry and entry.actor ~= self.me then self:Register(entry.actor) end
            self:Alert("info", "You are now the ledger writer")
        else
            self:Alert("warn", "The journal names " .. self.me .. " as the ledger writer but this client did not accept"
                .. " that handover. Run /cdkp sync host to confirm.")
        end
    elseif not mine and mode == "host" then
        local source = entry and entry.actor ~= self.me and entry.actor or writer.character
        local deliberate = entry ~= nil and entry.actor == self.me
        self:SetMode("follow", source)
        self.wantPull = true
        self:Alert(deliberate and "info" or "warn", "The ledger writer is now " .. writer.character
            .. "; this client is a read-only replica of " .. source)
    end
end

function Sync:Expire()
    local now = self.clock()
    local out = self.outstanding
    if out and now >= out.deadline then
        self.outstanding = nil
        -- A silent source is asked again only after the refresh interval, not on every tick.
        self.lastContact = now
        self:Alert("warn", "No reply from " .. out.target .. ". Check they are online and list this character; "
            .. "update the addon on every officer PC. Do not start a second journal.")
        if not self.rehearsal and self.compatibilityProbe then pcall(self.compatibilityProbe,out.target) end
    end
    if self.ExpireApprovals then self:ExpireApprovals(now) end
    if self.ExpireHandover then self:ExpireHandover(now) end
    if self.ExpireMerge then self:ExpireMerge(now) end
    for name, at in pairs(self.contenders) do
        if now - at > Sync.TAKEOVER_FRESH then self.contenders[name] = nil end
    end
    self.assembler:Prune()
end

function Sync:Tick()
    if self.practice() or self.store.mode == "standalone" then return end
    local chain = self.chain
    if not chain:Ready() and not chain.failure then
        local _, _, failure = chain:Step(nil, self.budget)
        if failure then
            self:Alert("error", failure .. ". Sync cannot serve or verify this journal; the local ledger is unaffected.")
        elseif chain:Ready() then
            self:Settle()
        end
    end
    self:Expire()
    local now = self.clock()
    if self.regroupDue and not (self.regrouped and now - self.regrouped < Sync.RETIP_COOLDOWN) then self:Regroup() end
    local check = self.takeoverCheck
    if check and now - check.at <= Sync.TAKEOVER_FRESH then
        for name, due in pairs(check.busy) do
            if now >= due then
                check.busy[name] = now + Sync.BUSY_ASK
                pcall(self.Transmit, self, name, "query", {c = true})
            end
        end
    end
    if self.store.mode == "follow" and not self.blocked and chain:Ready() and not self.outstanding
        and now - (self.lastContact or 0) >= Sync.REFRESH then
        self:Pull()
    end
end

function Sync:Status()
    local count, head, ready = self:Position()
    local writer = self.ledger.state.writer
    local followers = 0
    for _ in pairs(self.followers) do followers = followers + 1 end
    return {
        mode = self.store.mode, source = self.store.source, count = count, head = head, ready = ready,
        computed = self.chain.computed, failure = self.chain.failure,
        writer = writer and writer.character, writerAccount = writer and writer.account,
        blocked = self.blocked and self.blocked.reason, target = self.store.mode == "follow" and self:Target() or nil,
        outstanding = self.outstanding and self.outstanding.target, followers = followers,
        alerts = self.store.alerts, peers = self.peers, lastCurrent = self.lastCurrent,
        enforce = self.store.mode == "host" and not self.practice(), auditSince = self.store.approvals.since,
        practice = self.practice() and true or nil,
        offer = self.offer, incomingOffer = self.incomingOffer,
        drops = self.drops, forked = self.blocked and self.blocked.fork or nil,
        proposals = self.proposals, proposalOut = self.proposalOut
    }
end

addon.Sync = Sync
