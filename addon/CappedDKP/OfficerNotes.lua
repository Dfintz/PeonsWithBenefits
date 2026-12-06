-- SPDX-License-Identifier: Apache-2.0
-- Original code. Opt-in short references in guild officer notes: "cdkp:SLUG" points at the public page row
-- "#p-SLUG" written by tools/capped_dkp_publish.py. A reference only: it never holds a balance and is never
-- read back as ledger data. Preview first; writes need the preview's confirmation code, an officer role,
-- the game's officer-note permissions and a fresh roster, are capped per run, and are not journaled.
-- Officer notes are visible to every guild rank allowed to view them. UNVERIFIED on Forever (see COMPATIBILITY.md).
local _, addon = ...
local OfficerNotes = {LIMIT = 31, PREFIX = "cdkp:", RUN_LIMIT = 10, NAME_LIMIT = 120}

local TOKEN = "[cC][dD][kK][pP]:[%w%-]*"

-- tools/capped_dkp_publish.py clean() for ASCII text: control characters become spaces, whitespace
-- collapses, 17+ digit runs become [id], BattleTag-like text (\w{3,32}#[0-9]{3,8}) becomes [tag].
local function isWord(char) return char:match("^[%w_]$") ~= nil end

local function replaceTags(text)
    local out, at, length = {}, 1, #text
    while at <= length do
        local finish
        if isWord(text:sub(at, at)) then
            local stop = at
            while stop <= length and isWord(text:sub(stop, stop)) do stop = stop + 1 end
            local word = stop - at
            if word >= 3 and word <= 32 and text:sub(stop, stop) == "#" then
                local digit = stop + 1
                while digit <= length and digit - stop - 1 < 8 and text:sub(digit, digit):match("%d") do
                    digit = digit + 1
                end
                if digit - stop - 1 >= 3 then finish = digit end
            end
        end
        if finish then out[#out + 1] = "[tag]"; at = finish
        else out[#out + 1] = text:sub(at, at); at = at + 1 end
    end
    return table.concat(out)
end

function OfficerNotes.Clean(text)
    text = text:gsub("[%c\127]", " "):gsub(" +", " "):gsub("^ ", ""):gsub(" $", "")
    text = replaceTags((text:gsub(string.rep("%d", 17) .. "%d*", "[id]")))
    if #text <= OfficerNotes.NAME_LIMIT then return text end
    return text:sub(1, OfficerNotes.NAME_LIMIT - 3):gsub(" +$", "") .. "..."
end

function OfficerNotes.Fold(text)
    return (text:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

-- NFKD can turn these code points into ASCII letters or digits (accented Latin, letterlike and enclosed
-- forms, fullwidth, ligatures, math alphanumerics); other scripts (CJK, Cyrillic, Greek...) never do.
local FOLDING = {{0x00A0, 0x02FF}, {0x1D00, 0x1DBF}, {0x1E00, 0x1EFF}, {0x2000, 0x33FF}, {0xFB00, 0xFB4F},
    {0xFE30, 0xFE6F}, {0xFF00, 0xFFEF}, {0x1D400, 0x1D7FF}, {0x1F100, 0x1F1FF}}

local function mayFold(name)
    for sequence in name:gmatch("[\192-\247][\128-\191]*") do
        local lead = sequence:byte(1)
        local point = lead >= 240 and lead - 240 or lead >= 224 and lead - 224 or lead - 192
        for index = 2, #sequence do point = point * 64 + sequence:byte(index) - 128 end
        for _, range in ipairs(FOLDING) do
            if point >= range[1] and point <= range[2] then return true end
        end
    end
    return false
end

-- A non-ASCII name folds (NFKD) to text that keeps its ASCII letters and digits in order; only folding
-- characters can add more. So it can share a readable link only with a name whose letters equal its
-- ASCII letters, or (with folding characters) contain them as a subsequence.
local function skeleton(name)
    if name:find("#", 1, true) or name:find(string.rep("%d", 17)) then return {letters = "", loose = true} end
    return {letters = (name:lower():gsub("[^a-z0-9]", "")), loose = mayFold(name)}
end

local function subsequence(short, long)
    local at = 1
    for index = 1, #short do
        at = long:find(short:sub(index, index), at, true)
        if not at then return false end
        at = at + 1
    end
    return true
end

-- Account -> {slug = text} or {reason = text}, matching publish.anchor_ids over active accounts.
function OfficerNotes.Slugs(rows)
    local accounts, order = {}, {}
    for _, row in ipairs(rows) do
        if not accounts[row.account] then
            accounts[row.account] = {name = row.account, departed = row.departed == true}
            order[#order + 1] = accounts[row.account]
        end
    end
    local result, known, skeletons, counts = {}, {}, {}, {}
    for _, account in ipairs(order) do
        local name = account.name
        if account.departed then
            result[name] = {reason = "departed account; not on the public page"}
        elseif type(name) ~= "string" or name:find("[\128-\255]") then
            skeletons[#skeletons + 1] = type(name) == "string" and skeleton(name) or {letters = "", loose = true}
            result[name] = {reason = "non-ASCII account name; its page link cannot be computed in game"}
        else
            account.shown = OfficerNotes.Clean(name)
            account.base = OfficerNotes.Fold(account.shown)
            known[#known + 1] = account
            counts[account.base] = (counts[account.base] or 0) + 1
        end
    end
    table.sort(known, function(a, b)
        local left, right = a.shown:lower(), b.shown:lower()
        if left ~= right then return left < right end
        return a.shown < b.shown
    end)
    local seen = {}
    for _, account in ipairs(known) do
        local text
        if account.base ~= "" and counts[account.base] == 1 then
            text = account.base
            local letters = text:gsub("%-", "")
            for _, other in ipairs(skeletons) do
                if other.loose and subsequence(other.letters, letters) or other.letters == letters then
                    result[account.name] = {reason = "may share its page link with a non-ASCII account name"}
                    break
                end
            end
        else
            text = (account.base ~= "" and account.base .. "-" or "") .. addon.SHA256(account.shown):sub(1, 8)
        end
        local candidate, number = text, 1
        while seen[candidate] do
            number = number + 1
            candidate = text .. "-" .. number
        end
        seen[candidate] = true
        result[account.name] = result[account.name] or {slug = candidate}
    end
    return result
end

-- The proposed note keeps every other character of the existing note: one reference is replaced in place,
-- otherwise one is appended. Returns proposed, reason (when skipped).
function OfficerNotes.Propose(current, slug)
    local token = OfficerNotes.PREFIX .. slug
    local _, count = current:gsub(TOKEN, "")
    if count > 1 then return nil, "several cdkp: references; edit this note by hand" end
    local proposed
    if count == 1 then proposed = current:gsub(TOKEN, token, 1)
    elseif current == "" then proposed = token
    else proposed = current .. (current:match("%s$") and "" or " ") .. token end
    if #proposed > OfficerNotes.LIMIT then
        return nil, "would exceed " .. OfficerNotes.LIMIT .. " characters; shorten the note by hand"
    end
    return proposed
end

function OfficerNotes.Plan(rows, members)
    local slugs = OfficerNotes.Slugs(rows)
    local accountOf = {}
    for _, row in ipairs(rows) do accountOf[row.character] = row.account end
    local plan = {updates = {}, unchanged = {}, skipped = {}, notInLedger = 0}
    for _, member in ipairs(members) do
        local account = accountOf[member.name]
        if not account then
            plan.notInLedger = plan.notInLedger + 1
        else
            local entry = {index = member.index, character = member.name, account = account, current = member.note}
            local slug = slugs[account]
            if slug.slug then
                entry.proposed, entry.reason = OfficerNotes.Propose(member.note, slug.slug)
            else
                entry.reason = slug.reason
            end
            local list = entry.reason and plan.skipped or entry.proposed == member.note and plan.unchanged
                or plan.updates
            list[#list + 1] = entry
        end
    end
    local lines = {}
    for _, entry in ipairs(plan.updates) do
        lines[#lines + 1] = table.concat({entry.index, entry.character, entry.current, entry.proposed}, "\t")
    end
    plan.code = addon.SHA256("officer-notes-v1\n" .. table.concat(lines, "\n")):sub(1, 8)
    return plan
end

local function visible(text) return text == "" and "(empty)" or '"' .. text .. '"' end

local function gather(ledger, client)
    addon.Check(ledger, "The ledger is unavailable")
    addon.Check(not ledger.practice, "Officer notes are off in TEST MODE; leave it with testmode|off first")
    local access = client.OfficerNoteAccess()
    addon.Check(access.canView,
        "This character cannot view officer notes" .. (access.issue and " (" .. access.issue .. ")" or ""))
    local snapshot = client.OfficerNotes()
    addon.Check(not snapshot.failed, "Guild roster unavailable: " .. tostring(snapshot.failed))
    return access, snapshot, OfficerNotes.Plan(ledger:CharacterRows(), snapshot.members)
end

function OfficerNotes.Preview(ledger, client)
    client = client or addon.Client
    local access, snapshot, plan = gather(ledger, client)
    local lines = {
        "Officer-note references (preview; nothing written). A note holds cdkp:NAME only, never a balance;",
        "it points at the public page row #p-NAME. Officer notes are visible to every rank that can view them.",
        "Forever API and the " .. OfficerNotes.LIMIT .. "-character limit are UNVERIFIED; check one note in game first.",
        ""
    }
    for _, entry in ipairs(plan.updates) do
        lines[#lines + 1] = "UPDATE " .. entry.character .. ": " .. visible(entry.current) .. " -> "
            .. visible(entry.proposed)
    end
    for _, entry in ipairs(plan.unchanged) do lines[#lines + 1] = "ok     " .. entry.character .. ": " .. visible(entry.current) end
    for _, entry in ipairs(plan.skipped) do lines[#lines + 1] = "SKIP   " .. entry.character .. ": " .. entry.reason end
    lines[#lines + 1] = ""
    lines[#lines + 1] = #plan.updates .. " to update, " .. #plan.unchanged .. " already current, " .. #plan.skipped
        .. " skipped, " .. plan.notInLedger .. " guild members not in the ledger"
        .. (snapshot.unreadable > 0 and ", " .. snapshot.unreadable .. " roster rows unreadable" or "") .. "."
    if #plan.updates > 0 then
        local blockers = {}
        if not access.canEdit then blockers[#blockers + 1] = "this character cannot edit officer notes" end
        if not snapshot.fresh then blockers[#blockers + 1] = "roster not fresh; wait a few seconds and preview again" end
        if #blockers > 0 then
            lines[#lines + 1] = "Apply blocked: " .. table.concat(blockers, "; ") .. "."
        else
            lines[#lines + 1] = "To write up to " .. OfficerNotes.RUN_LIMIT .. " of them: /cdkp notes|apply|" .. plan.code
        end
    end
    return table.concat(lines, "\n")
end

function OfficerNotes.Apply(ledger, code, canWrite, client)
    client = client or addon.Client
    addon.Check(type(code) == "string" and code:match("^%x+$") and #code == 8,
        "Syntax: notes|apply|CODE (the code shown by /cdkp notes)")
    addon.Check(canWrite ~= false, "Officer-note writes are disabled until the client checks pass; see diagnostics")
    addon.Check(ledger and (pcall(addon.Rules.RequireRole, ledger.state, ledger.actor, "officers")
        or pcall(addon.Rules.RequireRole, ledger.state, ledger.actor, "leader")),
        "Only a recorded officer or the guild leader writes officer-note references")
    local access, snapshot, plan = gather(ledger, client)
    addon.Check(access.canEdit, "This character cannot edit officer notes")
    addon.Check(snapshot.fresh, "Roster not fresh; wait a few seconds, preview again and use the new code")
    addon.Check(plan.code == code:lower(), "The notes changed since that preview; run /cdkp notes again")
    addon.Check(#plan.updates > 0, "Nothing to update")
    local written, changed, failed = {}, {}, {}
    for position = 1, math.min(#plan.updates, OfficerNotes.RUN_LIMIT) do
        local entry = plan.updates[position]
        local now = client.OfficerNoteAt(entry.index, snapshot.realm)
        if not now or now.name ~= entry.character or now.note ~= entry.current then
            changed[#changed + 1] = entry.character
        else
            local ok, reason = client.SetOfficerNote(entry.index, entry.proposed)
            if ok then written[#written + 1] = entry.character
            else failed[#failed + 1] = entry.character .. " (" .. tostring(reason) .. ")" end
        end
    end
    local lines = {"Requested " .. #written .. " officer-note writes (guild-visible; not journaled): "
        .. (#written > 0 and table.concat(written, ", ") or "none") .. "."}
    if #changed > 0 then lines[#lines + 1] = "Not written, note or row changed since the preview: " .. table.concat(changed, ", ") end
    if #failed > 0 then lines[#lines + 1] = "Write failed: " .. table.concat(failed, "; ") end
    local remaining = #plan.updates - #written - #changed - #failed
    if remaining > 0 then lines[#lines + 1] = remaining .. " more after this run's limit of " .. OfficerNotes.RUN_LIMIT .. "." end
    lines[#lines + 1] = "The game confirms nothing here; run /cdkp notes after the roster refreshes to check the result."
    return table.concat(lines, "\n")
end

function OfficerNotes.Command(ledger, parts, canWrite, client)
    if #parts == 0 then return OfficerNotes.Preview(ledger, client) end
    addon.Check(parts[1] == "apply" and #parts == 2, "Syntax: notes (preview) or notes|apply|CODE")
    return OfficerNotes.Apply(ledger, parts[2], canWrite, client)
end

addon.OfficerNotes = OfficerNotes
