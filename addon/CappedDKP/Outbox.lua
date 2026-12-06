-- SPDX-License-Identifier: Apache-2.0
-- Original code. Logout outbox for the upload companion (tools/capped_dkp_companion.py). WoW writes
-- SavedVariables only at logout or /reload, and the companion has no Lua, so the character rows the rules
-- project are copied into CappedDKP_Export at PLAYER_LOGOUT beside the journal they came from. The companion
-- uses them only when the event count and last entry match the saved journal, and CI replays the journal
-- independently. Read-only: it never changes the journal.
local _, addon = ...
local Outbox = {FORMAT = "CappedDKP-outbox", VERSION = 1}

local function unavailable(reason)
    return {format = Outbox.FORMAT, version = Outbox.VERSION, unavailable = tostring(reason)}
end

function Outbox.Build(ledger, liveDatabase, clock)
    if not ledger then return unavailable("The journal was not loaded this session") end
    if ledger.practice then
        return unavailable("Test mode was active at logout; leave test mode, then /reload")
    end
    if ledger.guildLock then
        return unavailable("Guild identity is not confirmed; guild-specific export is disabled")
    end
    if type(liveDatabase) ~= "table" or ledger.database ~= liveDatabase then
        return unavailable("The loaded journal is not the saved database")
    end
    local ok, rows = pcall(ledger.Characters, ledger, "json")
    if not ok then return unavailable("Character rows could not be computed: " .. tostring(rows)) end
    local events = liveDatabase.events
    local last = events[#events]
    local timed, savedAt = pcall(clock)
    local guildKey = ledger.guildKey
    return {
        format = Outbox.FORMAT, version = Outbox.VERSION,
        guild = guildKey,
        guildName = addon.Guilds and addon.Guilds.Name(guildKey) or nil,
        savedAt = timed and type(savedAt) == "number" and savedAt or nil,
        events = #events, lastEventTime = last and last.time or 0, lastEventKind = last and last.kind or "",
        characters = rows
    }
end

addon.Outbox = Outbox
