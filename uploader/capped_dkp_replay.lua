-- SPDX-License-Identifier: Apache-2.0
-- Original offline verifier. Replays a generated journal through the addon rules (plain Lua 5.1, no WoW API)
-- and writes the resulting character rows as JSON. Usage:
--   Called by capped_dkp_ledger.py with the same ordered module list used for packaging.
local folder, journal, output = arg[1], arg[2], arg[3]
assert(folder and journal and output, "usage: lua capped_dkp_replay.lua ADDON_FOLDER JOURNAL.lua OUTPUT.json")

local addon = {}
assert(arg[4], "Missing addon replay modules")
for index = 4, #arg do
    assert(loadfile(folder .. "/" .. arg[index]))("CappedDKP", addon)
end

local database = assert(loadfile(journal))()
assert(addon.Ledger.VERSION == 3 and addon.Ledger.EVENT_VERSION == 2, "Unsupported replay rules; update the addon")
local ledger = addon.Ledger.New(database, "Verifier-Replay", function() return 0 end)
local rows = ledger:Characters("json")
local file = assert(io.open(output, "wb"))
file:write(rows)
file:close()
