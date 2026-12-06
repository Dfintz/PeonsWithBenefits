-- SPDX-License-Identifier: Apache-2.0
-- Original append-only, single-writer local journal. No upstream library code.
local _, addon = ...
local Ledger = {}
Ledger.__index = Ledger

local function cachedExport(self, key, build, variant)
    self.exportCache = self.exportCache or {}
    local previous = self.exportCache[key]
    if previous and previous.revision == self.exportRevision and previous.variant == variant then return previous.value end
    local value = build()
    self.exportCache[key] = {revision = self.exportRevision, value = value, variant = variant}
    return value
end

local emptyArrayFields = {
    events = true, officers = true, lootmasters = true, raidleaders = true,
    names = true, present = true, bosses = true, items = true
}
local resetDependent = {
    week=true,farm=true,run=true,boss=true,drop=true,drops=true,open=true,opendrop=true,
    claim=true,offer=true,start=true,roll=true,rollrepair=true,pass=true,close=true,
    award=true,progression=true,bank=true,settlecredit=true,shadow=true,cutover=true,
    bidopen=true,bids=true,confirmbids=true,decay=true,bidreceipt=true,raidnight=true,nightend=true,raidpenalty=true,specialaward=true,
    lootmethod=true,councilanswer=true,councilaward=true
}

local escapes = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b",
    ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t"
}
local function escape(character)
    return escapes[character] or string.format("\\u%04x", string.byte(character))
end

-- Portable form: pure ASCII like Python's json.dumps(ensure_ascii=True), so every client and the
-- offline tools hash identical bytes. DEL and non-ASCII UTF-8 become lowercase \uXXXX escapes.
local function asciiEscape(text)
    if not text:find("[\127-\255]") then return text end
    local parts, index = {}, 1
    while index <= #text do
        local start = text:find("[\127-\255]", index)
        if not start then parts[#parts + 1] = text:sub(index); break end
        if start > index then parts[#parts + 1] = text:sub(index, start - 1) end
        local lead = text:byte(start)
        local size, code = 1, lead
        if lead >= 194 and lead <= 223 then size, code = 2, lead - 192
        elseif lead >= 224 and lead <= 239 then size, code = 3, lead - 224
        elseif lead >= 240 and lead <= 244 then size, code = 4, lead - 240
        end
        addon.Check(lead == 127 or size > 1, "Invalid UTF-8 in journal text")
        for offset = 1, size - 1 do
            local byte = text:byte(start + offset)
            addon.Check(byte and byte >= 128 and byte <= 191, "Invalid UTF-8 in journal text")
            code = code * 64 + byte - 128
        end
        addon.Check(size == 1 or code >= (size == 2 and 128 or size == 3 and 2048 or 65536),
            "Invalid UTF-8 in journal text")
        addon.Check(code <= 1114111 and not (code >= 55296 and code <= 57343), "Invalid UTF-8 in journal text")
        if code >= 65536 then
            code = code - 65536
            parts[#parts + 1] = string.format("\\u%04x\\u%04x", 55296 + math.floor(code / 1024), 56320 + code % 1024)
        else
            parts[#parts + 1] = string.format("\\u%04x", code)
        end
        index = start + size
    end
    return table.concat(parts)
end

local function jsonString(value, portable)
    local text = '"' .. value:gsub('[%z\1-\31\\"]', escape) .. '"'
    if portable then return asciiEscape(text) end
    return text
end

local function jsonEncode(value, stack, keyHint, portable, budget, depth)
    if budget then
        budget.nodes = budget.nodes - 1
        addon.Check(budget.nodes >= 0, "Too many JSON values")
    end
    local kind = type(value)
    if kind == "nil" then return "null" end
    if kind == "boolean" then return value and "true" or "false" end
    if kind == "number" then
        addon.Check(value == value and value ~= math.huge and value ~= -math.huge,
            "Cannot export a non-finite JSON number")
        if portable then
            -- Python reads "-0" as the integer 0. Exponent forms differ between runtimes, and %.14g can
            -- drop digits Python's repr keeps, so only values that print exactly are hashed.
            if value == 0 then
                if budget then addon.Check(1 / value ~= -math.huge, "Negative zero needs original table storage") end
                return "0"
            end
            local text = tostring(value)
            addon.Check(value > -1e14 and value < 1e14 and not text:find("[eE]") and tonumber(text) == value,
                "Number is not portable across clients; journal chain refused")
            return text
        end
        return tostring(value)
    end
    if kind == "string" then
        if budget then addon.Check(not value:find("%z"), "NUL is not supported by the compact JSON decoder") end
        return jsonString(value, portable)
    end
    addon.Check(kind == "table", "Cannot export JSON value of type " .. kind)
    if budget then addon.Check(depth <= budget.depth, "JSON nesting is too deep") end
    stack = stack or {}
    addon.Check(not stack[value], "Cannot export a cyclic JSON value")
    stack[value] = true

    local count, maximum, array = 0, 0, true
    for key in pairs(value) do
        count = count + 1
        if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then
            array = false
        elseif key > maximum then
            maximum = key
        end
    end
    array = array and maximum == count
    if count == 0 then array = emptyArrayFields[keyHint] == true end

    local result
    if array then
        local parts = {}
        for index = 1, count do
            parts[index] = jsonEncode(value[index], stack, nil, portable, budget, budget and depth + 1)
        end
        result = "[" .. table.concat(parts, ",") .. "]"
    else
        local keys = {}
        for key in pairs(value) do
            addon.Check(type(key) == "string", "JSON object keys must be strings")
            keys[#keys + 1] = key
        end
        table.sort(keys)
        local parts = {}
        for _, key in ipairs(keys) do
            if budget then
                budget.nodes = budget.nodes - 1
                addon.Check(budget.nodes >= 0 and not key:find("%z"), "Unsupported compact JSON key")
            end
            parts[#parts + 1] = jsonString(key, portable) .. ":"
                .. jsonEncode(value[key], stack, key, portable, budget, budget and depth + 1)
        end
        result = "{" .. table.concat(parts, ",") .. "}"
    end
    stack[value] = nil
    return result
end

-- The same encoder the exports use. portable=true yields the ASCII-only canonical text that the
-- sync hash chain and tools/capped_dkp_ledger.py agree on.
function Ledger.EncodeJSON(value, portable, limits)
    local budget = limits and {nodes = limits.nodes, depth = limits.depth}
    local text = jsonEncode(value, nil, nil, portable == true, budget, 1)
    addon.Check(not limits or #text <= limits.bytes, "JSON size is out of range")
    return text
end

local function csvCell(value)
    if type(value) == "number" then return tostring(value) end
    local text = tostring(value == nil and "" or value)
    if text:match("^%s*[=+@%-]") then text = "'" .. text end
    return '"' .. text:gsub('"', '""') .. '"'
end

local function csvRow(values)
    local cells = {}
    for index, value in ipairs(values) do cells[index] = csvCell(value) end
    return table.concat(cells, ",")
end

local function sameText(a, b)
    return tostring(a == nil and "" or a) == tostring(b == nil and "" or b)
end

-- A membership audit row matters when the read changed the account; replay recomputes every row.
local function changedMembership(before, row)
    if not before then return true end
    if (row.capForfeited or 0) > 0 or row.previousBalance ~= row.balance then return true end
    if row.previousReserve ~= nil and row.previousReserve ~= row.reserve then return true end
    if row.previousCap ~= nil and row.previousCap ~= row.cap then return true end
    return not (sameText(row.character, before.membershipCharacter) and sameText(row.rank, before.membershipRank)
        and sameText(row.status, before.membershipStatus) and sameText(row.cap, before.activeCap)
        and sameText(row.issue, before.membershipIssue))
end

local function compactMembership(state, rows)
    local kept
    for id, row in pairs(rows) do
        if changedMembership(state.accounts[id], row) then
            kept = kept or {}
            kept[id] = row
        end
    end
    return kept
end

local function applyPrepared(state, entry)
    local snapshot = entry.data.membershipSnapshot
    local reference = type(snapshot) == "table" and snapshot.same and addon.Copy(snapshot) or nil
    local candidate = addon.Copy(state)
    addon.Rules.Apply(candidate, entry)
    if candidate.awards[entry.id] then
        entry.result = addon.Copy(candidate.awards[entry.id])
    elseif entry.data.award and candidate.awards[entry.data.award] then
        entry.result = addon.Copy(candidate.awards[entry.data.award])
    elseif entry.kind == "depart" then
        entry.result = addon.Copy(entry.departure)
    elseif entry.kind == "boss" and not (addon.Policy and addon.Policy.Active(candidate)) then
        entry.result = {}
        for id, a in pairs(candidate.accounts) do
            local old = state.accounts[id]
            local credit = a.credits[candidate.runs[entry.data.run].raid]
            local received, blocked = a.points.received - old.points.received, a.points.blocked - old.points.blocked
            if credit then
                entry.result[id] = {
                    credited = received, forfeited = blocked, raw = credit.raw,
                    group = credit.group, fullClearBonus = credit.bonus == true
                }
            end
        end
    end
    local stored = addon.Copy(entry)
    if reference then stored.data.membershipSnapshot = reference end
    if stored.membership and entry.data.storage == "compact-v1" then
        stored.membership = compactMembership(state, stored.membership)
    end
    return entry, candidate, stored
end

function Ledger.New(database, actor, clock, dispatcher)
    addon.Check(type(database) == "table" and type(database.events) == "table"
        and database.version == 1, "Unsupported database; restore a backup, do not erase history")
    local count = 0
    for key in pairs(database.events) do
        addon.Integer(key, "Journal index", 1)
        addon.Check(key <= #database.events, "Journal has a gap; restore a backup")
        count = count + 1
    end
    addon.Check(count == #database.events, "Journal has a gap; restore a backup")
    local self = setmetatable({
        database = database, actor = actor, clock = clock, dispatcher = dispatcher,
        state = addon.Rules.Empty(), exportRevision = 0, exportCache = {}
    }, Ledger)
    for id, entry in ipairs(database.events) do
        addon.Check(entry.id == id and entry.version == 1, "Invalid journal sequence/version")
        addon.Integer(entry.time, "Recorded server time", 0)
        addon.Check(type(entry.data) == "table", "Invalid journal payload")
        local replay = addon.Copy(entry)
        addon.Rules.Apply(self.state, replay)
        addon.Check(not (replay.refund and replay.refund.forfeited > 0 and not entry.refund),
            "Legacy refund overflow needs explicit ledger reconciliation; database preserved unchanged")
    end
    return self
end

function Ledger:WeeklyResetCheck(week)
    if self.practice then
        return {available = false, reason = "TEST MODE: fictional weekly reset; live API not consulted"}
    end
    return addon.Client and addon.Client.WeeklyResetCheck
        and addon.Client.WeeklyResetCheck(week)
        or {available = false, reason = "weekly reset verifier unavailable"}
end

-- True while this live journal refuses new DKP and loot until the guild leader adopts confirmed-v2. The write guard
-- and the screens that grey out paused actions both ask here, so they can't disagree.
function Ledger:WritesPaused()
    return self.requireCurrentPolicy == true and addon.Policy.Paused(self.state)
end

-- Only the live client's own journal sets requireCurrentPolicy: replay and replicated entries keep their history.
function Ledger:RequireCurrentPolicy(kind)
    if not (self.requireCurrentPolicy and self.state.config) then return end
    if not self.state.config.membershipPolicy then
        addon.Check(kind == "policy" or kind == "adopt" or kind == "cancel",
            "Legacy ledger preserved: cancel any open item, export a backup, then the leader must record policy adoption")
    elseif self:WritesPaused() then
        addon.Check(addon.Policy.PAUSED_KINDS[kind], addon.Policy.PAUSED_MESSAGE)
    end
end

-- Validates and prepares one event without writing it. actor lets an officer's replica dry-run the
-- writer's request through the real rules (Preview); Execute always records as self.actor.
function Ledger:Build(kind, data, actor)
    data = data or {}
    self:RequireCurrentPolicy(kind)
    local entry = {
        version = 1, id = #self.database.events + 1, kind = kind,
        actor = actor or self.actor, time = self.clock(), data = addon.Copy(data)
    }
    entry.data.storage = nil
    if kind=="open" or kind=="opendrop" then entry.data.needResolution="balance-v1" end
    if kind == "nightend" then entry.data.attendance = "reviewed-v1" end
    if kind == "creditrepair" then entry.data.firstRaidPolicy = "repair-v1" end
    if kind == "raidpenalty" then entry.data.penaltyPolicy = "settled-v1" end
    if kind == "ruleset" then entry.data.runPolicy = "current-v1" end
    if kind == "setup" then entry.data.membershipPolicy = "membership-v1" end
    if kind == "setup" or kind == "lootmode" or kind == "lootsetting" then
        entry.data.rulesPolicy = addon.Rulesets.CUSTOM_POLICY
        entry.data.options = addon.Rulesets.PrepareOptions(self.state,kind,entry.data)
    end
    if kind == "category" then entry.data.categoryPolicy = "commitment-v1" end
    if kind == "lootrules" then entry.data.decayPolicy = addon.Auction.DECAY_POLICY end
    if kind == "decay" then entry.data.heldDecay = addon.Auction.HELD_DECAY end
    if kind == "boss" then
        local run = self.state.runs[data.run]
        if run and run.guildOptions then entry.data.lateCreditDecay = addon.Auction.GUILD_LATE_DECAY
        elseif addon.Rulesets.PWB(self.state) then entry.data.lateCreditDecay = addon.Auction.LATE_CREDIT_DECAY end
    end
    if kind == "close" and self.state.loot and self.state.loot.auction
        and self.state.loot.auction.profile == "pwb" then entry.data.tieRollPolicy = "standing-v1" end
    if addon.Policy.Active(self.state) and resetDependent[kind] or kind == "decay" then
        local expected = kind == "week" and {start = data.start, finish = data.finish} or self.state.week
        if kind == "decay" then
            addon.Integer(data.lastReset, "Last fixed reset", 0)
            expected = {start = data.lastReset, finish = data.lastReset + 604800}
        end
        if expected then
            local check = self:WeeklyResetCheck(expected)
            entry.data.weeklyResetCheck = addon.Copy(check)
            addon.Check(not (check.available and not check.matches),
                "Weekly reset API disagrees with the recorded boundary; reset-dependent writes paused. Reconcile with officers before continuing")
        end
    end
    if addon.Policy.Active(self.state) then entry.data.pendingOrder = "hold-v2" end
    if addon.Policy.Active(self.state) and (kind == "open" or kind == "opendrop") then
        entry.data.greedPriority = "full-first-v1"
    end
    if kind ~= "decay" and (kind == "policy" or kind == "adopt" or kind == "rosteradd"
        or self.state.config and self.state.config.membershipPolicy) then
        local snapshot
        if self.rankProvider then snapshot = self.rankProvider()
        elseif addon.Client then snapshot = addon.Client.GuildRanks()
        else snapshot = {ranks = {}, issue = "Guild rank API unavailable; inspect membership policy warnings"} end
        -- Cancellation must remain possible when a rank change invalidates an open item.
        if kind ~= "cancel" then
            entry.data.storage = "compact-v1"
            local last = self.state.lastSnapshot
            if last and addon.Rules.SameRankRead(last.snapshot, snapshot) then
                entry.data.membershipSnapshot = {
                    same = last.entry, readAt = type(snapshot.readAt) == "number" and snapshot.readAt or nil}
            else
                entry.data.membershipSnapshot = addon.Copy(snapshot)
            end
        end
    end
    addon.Integer(entry.time, "Server time", 0)
    return applyPrepared(self.state, entry)
end

function Ledger:Commit(entry, candidate, stored)
    self.database.events[entry.id] = stored
    self.state = candidate
    self:InvalidateExports()
    -- Set only while this client's own write is published, so listeners can tell it from a replicated append.
    local outer = self.committing
    self.committing = entry.id
    if self.dispatcher then self.dispatcher:Publish(entry) end
    self.committing = outer
    return entry.id
end

-- Optional hooks, both nil by default so a stand-alone ledger behaves exactly as before:
--   writeGuard(kind, data)            raises to refuse a local write (read-only replica, handover freeze);
--   approvalGate(kind, data, entry, stored) raises until approved, then returns a receipt, a completion
--                                     callback and (when remote) the exact prepared event to commit.
function Ledger:ApplyResetDecay()
    local due = addon.Auction and addon.Auction.ResetDue(self.state, self.clock())
    if due then return self:Execute("decay", due) end
end

-- guildLock is set by Guilds while these records aren't confirmed as this character's guild's. Test mode keeps its own
-- fictional ledger on this object, so it stays usable.
function Ledger:RequireGuild()
    if self.guildLock and not self.practice then addon.Check(false, self.guildLock) end
end

function Ledger:Execute(kind, data)
    data = data or {}
    self:RequireGuild()
    if self.writeGuard then self.writeGuard(kind, data) end
    -- Refuse a paused write before the reset-decay catch-up, so a refusal never records anything.
    self:RequireCurrentPolicy(kind)
    local adoptingLegacy = self.requireCurrentPolicy and self.state.config and not self.state.config.membershipPolicy
        and (kind == "policy" or kind == "adopt")
    if not adoptingLegacy and kind ~= "decay" and kind ~= "cancel" and kind ~= "handover" then
        self:ApplyResetDecay()
    end
    if self.chatClaims then self.chatClaims:BeforeWrite(kind) end
    local entry, candidate, stored = self:Build(kind, data)
    local approval, spent, prepared
    if self.approvalGate then approval, spent, prepared = self.approvalGate(kind, data, entry, stored) end
    if prepared then
        addon.Check(prepared.kind == kind and prepared.actor == self.actor, "Approved record does not match this writer's action")
        entry, candidate = self:PreviewPrepared(prepared)
        stored = addon.Copy(prepared)
    end
    if approval then
        entry.data.remoteApproval = approval
        stored.data.remoteApproval = addon.Copy(approval)
    end
    local id = self:Commit(entry, candidate, stored)
    if spent then spent(id) end
    return id
end

-- Dry run for an officer's replica: the real rules and enrichment, nothing written or published.
function Ledger:Preview(kind, data, actor)
    local entry = self:Build(kind, data, actor)
    return entry
end

-- Approval previews apply the writer's recorded inputs, never the reviewer's live API readings.
function Ledger:PreviewPrepared(prepared)
    addon.Check(type(prepared) == "table" and prepared.version == 1
        and prepared.id == #self.database.events + 1 and type(prepared.data) == "table",
        "Approved record is not at the current journal position; request approval again")
    self:RequireCurrentPolicy(prepared.kind)
    addon.Integer(prepared.time, "Prepared server time", 0)
    local entry, candidate, stored = applyPrepared(self.state, {
        version = prepared.version, id = prepared.id, kind = prepared.kind, actor = prepared.actor,
        time = prepared.time, data = addon.Copy(prepared.data)
    })
    addon.Check(Ledger.EncodeJSON(stored, true) == Ledger.EncodeJSON(prepared, true),
        "Prepared effects differ from the ledger rules; request approval again")
    return entry, candidate
end

-- Replica append for an event the writer's client already recorded. It runs through the same rules and
-- is stored exactly as received so the hash chain matches the writer's journal.
function Ledger:AppendVerified(entry)
    self:RequireGuild()
    addon.Check(type(entry) == "table" and type(entry.kind) == "string" and type(entry.actor) == "string"
        and type(entry.data) == "table", "Invalid replicated journal event")
    addon.Check(entry.version == 1 and entry.id == #self.database.events + 1, "Replicated journal event is out of order")
    addon.Integer(entry.time, "Recorded server time", 0)
    local candidate, replay = addon.Copy(self.state), addon.Copy(entry)
    addon.Rules.Apply(candidate, replay)
    addon.Check(not (replay.refund and replay.refund.forfeited > 0 and not entry.refund),
        "Legacy refund overflow needs explicit ledger reconciliation; database preserved unchanged")
    local stored = addon.Copy(entry)
    self.database.events[entry.id] = stored
    self.state = candidate
    self:InvalidateExports()
    if self.dispatcher then self.dispatcher:Publish(stored) end
    return entry.id
end

function Ledger:InvalidateExports()
    self.exportRevision = (self.exportRevision or 0) + 1
    self.exportCache = {}
end

function Ledger:Snapshot() return addon.Copy(self.state) end

function Ledger:Balances()
    return cachedExport(self, "balances.tsv", function()
        local lines, accounts = {
            "account\tbalance\tweeklyNeed\tforfeited\tearningsForfeited\trefundForfeited\tstatus\tcap\tfloor\tarchivedReserve\tmembershipCharacter\tcapForfeited"
        }, {}
        for id in pairs(self.state.accounts) do accounts[#accounts + 1] = id end
        table.sort(accounts)
        for _, id in ipairs(accounts) do
            local account = self.state.accounts[id]
            local points = addon.Models.PointInfo.Attach(addon.Copy(account.points))
            lines[#lines + 1] = table.concat({
                id, points:Balance(), next(account.needs) and "yes" or "no",
                points.blocked + (points.refundForfeited or 0) + (points.capForfeited or 0), points.blocked, points.refundForfeited or 0,
                addon.Rules.Status(self.state, account),
                addon.Rulesets and addon.Rulesets.PWB(self.state) and "unlimited"
                    or addon.Policy.Active(self.state) and not addon.Policy.Known(account) and "UNVERIFIED" or addon.Rules.Cap(self.state, account),
                tostring(addon.Rules.Floor(self.state, account)), points.reserve or 0, account.membershipCharacter or "",
                points.capForfeited or 0
            }, "\t")
        end
        return table.concat(lines, "\n")
    end)
end

function Ledger:CharacterRows()
    local rows, characters = {}, {}
    for character in pairs(self.state.characters) do characters[#characters + 1] = character end
    table.sort(characters)
    for _, character in ipairs(characters) do
        local id = self.state.characters[character]
        local account = self.state.accounts[id]
        local points = addon.Models.PointInfo.Attach(addon.Copy(account.points))
        rows[#rows + 1] = {
            character = character, account = id,
            battletag = account.battletag or "", battletagSource = account.battletag and "manual" or "missing",
            discordID = account.discord or "", discordSource = account.discord and "manual" or "missing",
            spec = self.state.specs[character], balance = points:Balance(),
            weeklyNeed = next(account.needs) ~= nil,
            forfeited = points.blocked + (points.refundForfeited or 0) + (points.capForfeited or 0),
            earningsForfeited = points.blocked, refundForfeited = points.refundForfeited or 0,
            departed = account.departed == true,
            discordName = account.discordName or "",
            discordNameSource = account.discordName and "manual" or "missing",
            membershipStatus = addon.Rules.Status(self.state, account),
            membershipCharacter = account.membershipCharacter or "", membershipRank = account.membershipRank or "",
            activeCap = addon.Rulesets and addon.Rulesets.PWB(self.state) and ""
                or addon.Policy.Active(self.state) and not addon.Policy.Known(account) and ""
                or addon.Rules.Cap(self.state, account),
            normalFloor = self.state.config.membershipPolicy and addon.Rules.Floor(self.state, account) or "",
            archivedReserve = points.reserve or 0,
            capForfeited = points.capForfeited or 0,
            membershipWarning = account.membershipIssue or "",
            verifiedRankTime = account.verifiedMembership and account.verifiedMembership.time or ""
        }
    end
    return rows
end

local characterFields = {
    "character", "account", "battletag", "battletagSource", "discordID",
    "discordSource", "spec", "balance", "weeklyNeed", "forfeited",
    "earningsForfeited", "refundForfeited", "departed", "discordName",
    "discordNameSource", "membershipStatus", "membershipCharacter", "membershipRank",
    "activeCap", "normalFloor", "archivedReserve", "capForfeited", "membershipWarning", "verifiedRankTime"
}

function Ledger:Characters(format)
    local key = "characters." .. (format or "tsv")
    return cachedExport(self, key, function()
        local rows = self:CharacterRows()
        if format == "json" then
            if self.practice then
                return jsonEncode({testMode = true, scenario = self.practice, characters = rows})
            end
            return jsonEncode(rows, nil, "items")
        end
        if format == "csv" then
            local fields = addon.Copy(characterFields)
            if self.practice then
                fields[#fields + 1], fields[#fields + 2] = "test_mode", "test_scenario"
            end
            local lines = {csvRow(fields)}
            for _, row in ipairs(rows) do
                local values = {}
                for _, field in ipairs(characterFields) do
                    local value = row[field]
                    if type(value) == "boolean" then value = value and "yes" or "no" end
                    values[#values + 1] = value
                end
                if self.practice then
                    values[#values + 1], values[#values + 2] = "TEST MODE", self.practice
                end
                lines[#lines + 1] = csvRow(values)
            end
            return table.concat(lines, "\r\n")
        end
        addon.Check(format == nil or format == "tsv", "Character export format must be tsv, csv or json")
        local lines = {
            table.concat(characterFields, "\t")
        }
        if self.practice then table.insert(lines, 1, "TEST MODE - fictional roster: " .. self.practice) end
        local function cell(value)
            if type(value) == "number" then return tostring(value) end
            local text = tostring(value)
            if text:match("^%s*[=+@%-]") then text = "'" .. text end
            return '"' .. text:gsub('"', '""') .. '"'
        end
        for _, record in ipairs(rows) do
            local row = {
                record.character, record.account, record.battletag or "", record.battletagSource,
                record.discordID or "", record.discordSource, record.spec, record.balance,
                record.weeklyNeed and "yes" or "no", record.forfeited, record.earningsForfeited,
                record.refundForfeited, record.departed and "yes" or "no",
                record.discordName or "", record.discordNameSource,
                record.membershipStatus, record.membershipCharacter, record.membershipRank,
                record.activeCap, record.normalFloor, record.archivedReserve,
                record.capForfeited, record.membershipWarning, record.verifiedRankTime
            }
            for i, value in ipairs(row) do row[i] = cell(value) end
            lines[#lines + 1] = table.concat(row, "\t")
        end
        return table.concat(lines, "\n")
    end)
end

-- Cached until the append-only journal revision changes.
function Ledger:ExportJSON()
    return cachedExport(self, "journal.json", function()
        return jsonEncode({
            format = "CappedDKP",
            exportVersion = 1,
            database = self.database,
            testMode = self.practice and true or nil,
            scenario = self.practice
        })
    end)
end

-- Encode the original stored entries, not replayed/recomputed audit data.
function Ledger:EventJSON(id)
    addon.Integer(id,"Journal entry ID",1)
    addon.Check(self.database.events[id],"Journal entry not found")
    return jsonEncode(self.database.events[id])
end

function Ledger:ExportPrefixJSON(count)
    addon.Integer(count,"Prefix event count",0)
    addon.Check(count<=#self.database.events,"Prefix is ahead of local history")
    local database={}
    for key,value in pairs(self.database) do if key~="events" then database[key]=value end end
    database.events={}
    for id=1,count do database.events[id]=self.database.events[id] end
    return jsonEncode({format="CappedDKP",exportVersion=1,database=database,
        testMode=self.practice and true or nil,scenario=self.practice})
end

function Ledger:ExportCSV(base)
    base=base or 0
    addon.Integer(base,"CSV base event ID",0)
    addon.Check(base<=#self.database.events,"CSV base is ahead of local history")
    return cachedExport(self, "journal.csv", function()
        local fields = {
            "event_id", "time", "actor", "event_type",
            "payload_json", "result_json", "refund_json", "membership_json"
        }
        if self.practice then fields[#fields + 1], fields[#fields + 2] = "test_mode", "test_scenario" end
        local lines = {csvRow(fields)}
        for id=base+1,#self.database.events do
            local entry=self.database.events[id]
            local values = {
                entry.id, entry.time, entry.actor, entry.kind,
                jsonEncode(entry.data), jsonEncode(entry.result or {}),
                jsonEncode(entry.refund or {}), jsonEncode(entry.membership or {})
            }
            if self.practice then values[#values + 1], values[#values + 2] = "TEST MODE", self.practice end
            lines[#lines + 1] = csvRow(values)
        end
        return table.concat(lines, "\r\n")
    end, base)
end

function Ledger:Export(format)
    if format == "json" then return self:ExportJSON() end
    if format == "csv" then return self:ExportCSV() end
    addon.Check(format == nil or format == "tsv", "Export format must be tsv, csv or json")
    return cachedExport(self, "audit.tsv", function()
        local lines = {
            self.practice and ("TEST MODE - fictional audit: " .. self.practice)
                or "CappedDKP audit v1 -- LOCAL record, not independently authenticated",
            "id\ttime\tactor\tevent\tpayload\tresult\trefundSettlement\tmembershipSettlement"
        }
        local function encode(value)
            if type(value) ~= "table" then return tostring(value):gsub("[\t\r\n]", " ") end
            local keys, parts = {}, {}
            for key in pairs(value) do keys[#keys + 1] = key end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, key in ipairs(keys) do parts[#parts + 1] = tostring(key) .. "=" .. encode(value[key]) end
            return "{" .. table.concat(parts, ";") .. "}"
        end
        for _, entry in ipairs(self.database.events) do
            lines[#lines + 1] = table.concat({
                entry.id, entry.time, entry.actor, entry.kind, encode(entry.data), encode(entry.result or {}),
                encode(entry.refund or {}), encode(entry.membership or {})
            }, "\t")
        end
        lines[#lines + 1] = "Events with storage=compact-v1 list only membership rows the event changed; "
            .. "membershipSnapshot={same=N} repeats event N's guild-rank read."
        lines[#lines + 1] = "\nCurrent award state (original events above remain unchanged)"
        lines[#lines + 1] = "awardID\titem\taccount\tcost\tneed\tmode\treversed\ttime\tactor"
        local ids = {}
        for id in pairs(self.state.awards) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local record = self.state.awards[id]
            local loot = addon.Models.Loot:New(record, record.account)
            lines[#lines + 1] = table.concat({
                id, loot:Id(), loot:Owner(), loot:Value(), tostring(record.need),
                record.mode, tostring(record.reversed), loot:Timestamp(), loot:Creator()
            }, "\t")
        end
        lines[#lines + 1] = "\n" .. self:Balances()
        lines[#lines + 1] = "\nCharacters (shared account values repeat for alts; do not sum rows)"
        lines[#lines + 1] = self:Characters()
        return table.concat(lines, "\n")
    end)
end

addon.Ledger = Ledger
