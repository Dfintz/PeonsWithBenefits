-- SPDX-License-Identifier: Apache-2.0
-- Original offline verifier. Replays a generated journal through the addon rules (plain Lua 5.1, no WoW API)
-- and writes the resulting character rows as JSON. Usage:
--   lua capped_dkp_replay.lua ADDON_FOLDER JOURNAL.lua OUTPUT.json
local folder, journal, output = arg[1], arg[2], arg[3]
assert(folder and journal and output, "usage: lua capped_dkp_replay.lua ADDON_FOLDER JOURNAL.lua OUTPUT.json")

local addon = {}
local modules = {
    "Bootstrap.lua", "Models/PointInfo.lua", "Models/Loot.lua", "Dispatcher.lua",
    "Rules.lua", "Rolls.lua", "Teams.lua", "Policy.lua", "Auction.lua", "Rulesets.lua", "Ledger.lua",
}
for _, name in ipairs(modules) do
    assert(loadfile(folder .. "/" .. name))("CappedDKP", addon)
end

local database = assert(loadfile(journal))()
local ledger = addon.Ledger.New(database, "Verifier-Replay", function() return 0 end)
local rows = ledger:Characters("json")
local file = assert(io.open(output, "wb"))
file:write(rows)
file:close()
