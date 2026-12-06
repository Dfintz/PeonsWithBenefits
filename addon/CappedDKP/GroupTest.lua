-- SPDX-License-Identifier: Apache-2.0
-- Original code. Group test control messages: the host's invite (the test's starting parameters and the chain
-- head of its starting journal) and the short join, decline, leave, end and change-marker replies. They are
-- Wire JSON, so accented names travel escaped and every field is read strictly. Only the invite and the end
-- notice go to the whole group; replies are whispers. Popups and ledger sync keep their own channels.
local _, addon = ...
local Check = addon.Check
local GroupTest = {}

GroupTest.PREFIX = "CDKPGT1"
GroupTest.INVITE_TTL = 1800
GroupTest.MAX_AGE = 30 * 24 * 60 * 60
GroupTest.PROMPT_GAP = 10
GroupTest.ANSWERED_LIMIT = 20
GroupTest.MARK_WAIT, GroupTest.FORK_WAIT = 30, 90
local KINDS = {ginv = true, gjoin = true, gno = true, gleave = true, gend = true, gmark = true, gmarked = true}

local function isId(value) return type(value) == "string" and #value <= 40 and value:match("^%d+%-%d+$") ~= nil end
local function isHead(value) return type(value) == "string" and value:match("^[0-9a-f]+$") ~= nil and #value == 64 end
local function whole(value, low, high)
    return type(value) == "number" and value == math.floor(value) and value >= low and value <= high
end

function GroupTest.Pack(kind, fields)
    Check(KINDS[kind], "Unknown group test message")
    Check(type(fields) == "table" and isId(fields.id), "A group test message needs the test id")
    return addon.Wire.Pack(kind, fields)
end

-- at is when this invite was sent; a repeated invite keeps the test's start, from which every copy is built.
function GroupTest.Invite(info, head, sequence, at)
    Check(isHead(head) and whole(sequence, 1, 1000), "Group test invite needs the starting head and a sequence")
    Check(whole(at, info.start, info.start + GroupTest.MAX_AGE), "Group test invite needs the time it was sent")
    return GroupTest.Pack("ginv", {id = info.id, host = info.host, start = info.start, mode = info.mode,
        roster = info.roster, head = head, n = sequence, at = at})
end

-- A received control message, cleaned, or nil and why. Never raises.
function GroupTest.Read(text)
    local message, why = addon.Wire.Unpack(text)
    if not message then return nil, why or "malformed" end
    local kind = message.t
    if not KINDS[kind] then return nil, "unknown message" end
    if not isId(message.id) then return nil, "test id" end
    if kind == "ginv" then
        local ok, params = pcall(addon.Practice.GroupParams, {id = message.id, host = message.host,
            start = message.start, mode = message.mode, roster = message.roster})
        if not ok then return nil, "invite" end
        if not isHead(message.head) then return nil, "starting head" end
        if not whole(message.n, 1, 1000) then return nil, "sequence" end
        if not whole(message.at, params.start, params.start + GroupTest.MAX_AGE) then return nil, "sent time" end
        return {kind = kind, id = params.id, params = params, head = message.head, n = message.n, at = message.at}
    elseif kind == "gjoin" then
        if type(message.same) ~= "boolean" then return nil, "copy flag" end
        return {kind = kind, id = message.id, same = message.same}
    elseif kind == "gmarked" then
        if type(message.ok) ~= "boolean" then return nil, "answer" end
        local reason = message.why
        if reason ~= nil and (type(reason) ~= "string" or #reason > 160) then return nil, "reason" end
        return {kind = kind, id = message.id, ok = message.ok, why = reason}
    end
    return {kind = kind, id = message.id}
end

local function listed(params, name)
    for _, character in ipairs(params.roster) do
        if character == name then return true end
    end
    return false
end
GroupTest.Listed = listed

-- Member side: what to do with an invite. Returns "prompt", "joined", "busy", "notlisted" or "ignore".
-- busy: this client is in practice or another test. Answered invites prompt again only for a newer sequence.
function GroupTest.NewInbox() return {answered = {}, order = {}, last = {}} end

function GroupTest.Consider(inbox, invite, sender, me, now, current)
    local params = invite.params
    if sender ~= params.host or sender == me then return "ignore" end
    if current and current.id == invite.id then return "joined" end
    if current then return "busy" end
    if not listed(params, me) then return "notlisted" end
    -- Judged by when this invite was sent, so Invite group again works however long the test has run.
    if now - invite.at > GroupTest.INVITE_TTL or invite.at - now > 300 then return "ignore" end
    local answered = inbox.answered[invite.id]
    if answered and invite.n <= answered then return "ignore" end
    local last = inbox.last[sender]
    if last and now - last < GroupTest.PROMPT_GAP and now >= last then return "ignore" end
    inbox.last[sender] = now
    return "prompt"
end

function GroupTest.Answered(inbox, invite)
    if not inbox.answered[invite.id] then
        inbox.order[#inbox.order + 1] = invite.id
        while #inbox.order > GroupTest.ANSWERED_LIMIT do
            inbox.answered[table.remove(inbox.order, 1)] = nil
        end
    end
    inbox.answered[invite.id] = invite.n
end

local Session = {}
Session.__index = Session

function GroupTest.Host(info, head)
    return setmetatable({role = "host", id = info.id, info = info, host = info.host, head = head, sequence = 1,
        joined = {}, declined = {}, left = {}}, Session)
end

function GroupTest.Member(invite, same)
    return setmetatable({role = "member", id = invite.id, info = invite.params, host = invite.params.host,
        head = invite.head, same = same == true}, Session)
end

-- Host side: a member's reply. Returns a line to report, or nil when it was not for this test.
function Session:Reply(sender, message)
    if self.role ~= "host" or message.id ~= self.id or sender == self.host or not listed(self.info, sender) then
        return nil
    end
    if message.kind == "gjoin" then
        -- A joined member confirms again when the host re-invites, in case the first join was lost.
        local known = self.joined[sender]
        self.joined[sender], self.declined[sender], self.left[sender] = {same = message.same}, nil, nil
        if known and known.same == message.same then return nil end
        return sender .. " joined the group test" .. (message.same and "."
            or "; their addon builds a different test copy, so it downloads yours (slower).")
    elseif message.kind == "gno" then
        self.declined[sender] = true
        return sender .. " said no thanks to the group test."
    elseif message.kind == "gleave" then
        if not self.joined[sender] then return nil end
        self.joined[sender], self.left[sender] = nil, true
        return sender .. " left the group test."
    end
end

-- Host side: the characters that joined, sorted, with whether they built the same test copy.
function Session:Joined()
    local list = {}
    for name, info in pairs(self.joined) do list[#list + 1] = {name = name, same = info.same} end
    table.sort(list, function(a, b) return a.name < b.name end)
    return list
end

-- Host side: roster characters by answer, for the panel.
function Session:Answers()
    local joined, declined, waiting = {}, {}, {}
    for _, name in ipairs(self.info.roster) do
        if name ~= self.host then
            if self.joined[name] then joined[#joined + 1] = name .. (self.joined[name].same and "" or " (downloading)")
            elseif self.declined[name] then declined[#declined + 1] = name
            elseif self.left[name] then declined[#declined + 1] = name .. " (left)"
            else waiting[#waiting + 1] = name end
        end
    end
    return joined, declined, waiting
end

addon.GroupTest = GroupTest
