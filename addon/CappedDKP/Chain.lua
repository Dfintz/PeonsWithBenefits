-- SPDX-License-Identifier: Apache-2.0
-- Original code. Incremental SHA-256 hash chain over each journal event's portable canonical JSON. The
-- construction is the one tools/capped_dkp_ledger.py chain_heads() uses, so every client and the offline
-- tools reach the same head for the same journal. It detects divergence and corruption; it is not a
-- signature, so it never proves who recorded an event.
local _, addon = ...
local Chain = {}
Chain.__index = Chain
Chain.ZERO = string.rep("0", 64)

function Chain.Canonical(event)
    return addon.Ledger.EncodeJSON(event, true)
end

function Chain.Next(previous, text)
    return addon.SHA256(previous .. "\n" .. text)
end

-- Heads for a run of events that follow `previous`: returns the last head and every intermediate head.
function Chain.Extend(previous, events)
    local head, heads = previous, {}
    for index, event in ipairs(events) do
        head = Chain.Next(head, Chain.Canonical(event))
        heads[index] = head
    end
    return head, heads
end

-- now() returns milliseconds and only matters for Step's time budget.
function Chain.New(ledger, now)
    return setmetatable({ledger = ledger, now = now, heads = {[0] = Chain.ZERO}, computed = 0}, Chain)
end

-- Events only ever append, so a different table at the last hashed position (or a shorter journal) means
-- the journal was replaced and every head is recomputed.
function Chain:Fresh()
    local events = self.ledger.database.events
    if self.computed > #events or (self.computed > 0 and events[self.computed] ~= self.anchor) then
        self:Reset()
    end
    return events
end

function Chain:Reset()
    self.heads, self.computed, self.anchor, self.failure = {[0] = Chain.ZERO}, 0, nil, nil
end

-- Hashes pending events, at most `limit` of them and for at most `budget` milliseconds, so login and
-- frames never stall on a long journal. Returns hashed, total, failure.
function Chain:Step(limit, budget)
    local events = self:Fresh()
    local total, done = #events, 0
    local started = budget and self.now and self.now()
    while not self.failure and self.computed < total and (not limit or done < limit) do
        local index = self.computed + 1
        local ok, text = pcall(Chain.Canonical, events[index])
        if not ok then
            self.failure = "Event " .. index .. " cannot be hashed: " .. tostring(text)
            break
        end
        self.heads[index] = Chain.Next(self.heads[index - 1], text)
        self.computed, self.anchor, done = index, events[index], done + 1
        if started and self.now() - started >= budget then break end
    end
    return self.computed, total, self.failure
end

function Chain:Ready()
    local events = self:Fresh()
    return self.computed == #events and not self.failure
end

-- The head over the whole journal, or nil while hashing is incomplete.
function Chain:Head()
    return self:Ready() and self.heads[self.computed] or nil
end

function Chain:HeadAt(count)
    self:Fresh()
    if type(count) ~= "number" or count < 0 or count > self.computed then return nil end
    return self.heads[count]
end

-- Accepts heads of events a verified batch just appended, so followers do not hash them twice.
function Chain:Adopt(first, heads)
    local events = self:Fresh()
    if self.computed ~= first - 1 or #events < first - 1 + #heads then return false end
    for index, head in ipairs(heads) do self.heads[first - 1 + index] = head end
    self.computed = first - 1 + #heads
    self.anchor = events[self.computed]
    return true
end

addon.Chain = Chain
