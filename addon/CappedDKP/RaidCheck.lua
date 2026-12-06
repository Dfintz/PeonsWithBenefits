-- SPDX-License-Identifier: Apache-2.0
-- Original code. Raid check rules: the consumables each role should carry for a 3-4 hour raid, the text format
-- officers edit them in, how one player's bags and buffs are judged against them, and the strict group messages
-- that carry the question and the answers. Advice only: nothing here reads or writes the DKP journal, and the
-- guild's rules no longer count consumables.
-- Item IDs, effect durations and buff spells were looked up on Wowhead's WoW: Forever database (patch 1.60.1) on
-- 2026-12-03. They are facts about the game, not code, and are unverified in the Forever client.
local _, addon = ...
local Check = addon.Check
local RaidCheck = {}

RaidCheck.PREFIX = "CDKPRC1"
RaidCheck.ROLES = {"Tank", "Healer", "Caster", "Melee", "Hunter"}
RaidCheck.CATEGORIES = {"Flask", "Food", "Elixirs", "Potions"}
-- Every food on the guild's list adds this buff next to its Well Fed stat buff; other foods only say Well Fed.
RaidCheck.WELL_FED = {spell = 1243969, name = "Well Fed"}
RaidCheck.LIMITS = {text = 8000, lines = 120, items = 8, unique = 60, count = 999, hours = 12, bag = 10000}

-- id, name, kind, minutes the effect lasts (potions: none worth counting), buff spell (flasks and elixirs)
local CATALOG = {
    {13446, "Major Healing Potion", "potion"},
    {13444, "Major Mana Potion", "potion"},
    {250943, "Major Frenzy Potion", "potion"},
    {13442, "Mighty Rage Potion", "potion"},
    {13455, "Greater Stoneshield Potion", "potion"},
    {250949, "Major Mender's Potion", "potion"},
    {250072, "Swiftstrike Steak", "food", 15},
    {250068, "Savory Turtle Stew", "food", 15},
    {249870, "Sage's Tea", "food", 15},
    {250070, "Bear Bruscitti", "food", 15},
    {13935, "Baked Salmon", "food", 15},
    {274273, "Flask of Natural Accuracy", "flask", 120, 1293740},
    {274274, "Flask of Natural Aggression", "flask", 120, 1293741},
    {274275, "Flask of Natural Precision", "flask", 120, 1293742},
    {274276, "Flask of Natural Swiftness", "flask", 120, 1293743},
    {13510, "Flask of the Titans", "flask", 120, 17626},
    {13511, "Flask of Distilled Wisdom", "flask", 120, 17627},
    {13512, "Flask of Supreme Power", "flask", 120, 17628},
    {13513, "Flask of Chromatic Resistance", "flask", 120, 17629},
    {250328, "Elixir of Cunning", "elixir", 30, 1250918},
    {250351, "Elixir of the Grizzly", "elixir", 30, 1250986},
    {13454, "Greater Arcane Elixir", "elixir", 60, 17539},
    {9264, "Elixir of Shadow Power", "elixir", 30, 11474},
    {250350, "Elixir of Ferocity", "elixir", 30, 1250985},
    {13445, "Elixir of Greater Defense", "elixir", 60, 11348},
    {250329, "Elixir of the Phalanx", "elixir", 30, 1250920},
    {13453, "Elixir of Brute Force", "elixir", 60, 17537},
    {13452, "Elixir of the Mongoose", "elixir", 30, 17538},
    {250337, "Elixir of the Owl", "elixir", 30, 1250940},
    {20004, "Major Troll's Blood Elixir", "elixir", 60, 24361},
    {250333, "Greater Cleric's Elixir", "elixir", 30, 1250926},
    {250341, "Greater Mageblood Elixir", "elixir", 30, 1250948},
}

-- The guild's list (Discord, 3 Dec 2026). Amounts: one potion per boss fight (all potions share one cooldown),
-- and enough flasks, food and elixirs for 3 hours at least and 4 hours in full.
RaidCheck.DEFAULT = table.concat({
    "# What each role should carry for a 3-4 hour raid. Edit, then press Save.",
    "# Each line is  Who: amount item or item ...",
    "#   Who: All, Tank, Healer, Caster, Melee or Hunter, several with commas. Classes in",
    "#     brackets narrow a line or a single item, e.g. Melee (Warrior).",
    "#   Amount: a number (5); per boss (one for each boss of the raid); hours the effect",
    "#     must last, e.g. 3-4h (red below 3 hours, yellow below 4); or optional (shown only).",
    "#   Items: exact names or item:ID. Items joined by \"or\" count together.",
    "# [Raid names] start a section for the lines below it; [All raids] means every raid.",
    "",
    "[All raids]",
    "All: 5 Major Healing Potion",
    "Tank: per boss Greater Stoneshield Potion or Mighty Rage Potion (Warrior)",
    "Healer: per boss Major Mana Potion or Major Mender's Potion",
    "Caster: per boss Major Mana Potion",
    "Melee: per boss Major Frenzy Potion or Mighty Rage Potion (Warrior)",
    "Hunter: per boss Major Mana Potion or Major Frenzy Potion",
    "",
    "Tank: 3-4h Savory Turtle Stew",
    "Healer: 3-4h Sage's Tea",
    "Caster: 3-4h Baked Salmon",
    "Melee: 3-4h Swiftstrike Steak or Bear Bruscitti",
    "Hunter: 3-4h Swiftstrike Steak",
    "",
    "# One elixir per stat: the elixirs on one line raise the same stat, so any of them will do.",
    "Tank: 3-4h Elixir of Greater Defense or Elixir of the Phalanx",
    "Tank: 3-4h Elixir of Brute Force",
    "Tank: 3-4h Major Troll's Blood Elixir",
    "Healer: 3-4h Elixir of the Owl",
    "Healer: 3-4h Greater Cleric's Elixir",
    "Healer: 3-4h Greater Mageblood Elixir",
    "Caster: 3-4h Greater Arcane Elixir",
    "Caster (Warlock, Priest): 3-4h Elixir of Shadow Power",
    "Caster: 3-4h Elixir of the Owl",
    "Melee: 3-4h Elixir of Ferocity or Elixir of the Mongoose or Elixir of the Grizzly (Warrior)",
    "Hunter: 3-4h Elixir of Cunning or Elixir of the Mongoose",
    "",
    "All: optional Flask of Chromatic Resistance",
    "",
    "[Barrow Deeps, Hyjal Summit]",
    "Tank: 3-4h Flask of Natural Precision",
    "Healer, Caster: 3-4h Flask of Natural Swiftness",
    "Melee: 3-4h Flask of Natural Accuracy or Flask of Natural Aggression or Flask of Natural Precision",
    "Hunter: 3-4h Flask of Natural Accuracy or Flask of Natural Aggression",
    "",
    "[Onyxia's Lair]",
    "Tank: 3-4h Flask of the Titans",
    "Healer: 3-4h Flask of Distilled Wisdom",
    "Caster: 3-4h Flask of Supreme Power",
}, "\n")

local KINDS = {flask = "Flask", food = "Food", elixir = "Elixirs", potion = "Potions"}
local ROLE_WORDS = {tank = "Tank", healer = "Healer", caster = "Caster", melee = "Melee", hunter = "Hunter"}
local CLASS_WORDS = {warrior = "WARRIOR", paladin = "PALADIN", hunter = "HUNTER", rogue = "ROGUE", priest = "PRIEST",
    shaman = "SHAMAN", mage = "MAGE", warlock = "WARLOCK", druid = "DRUID"}
local CLASS_NAMES = {}
for word, token in pairs(CLASS_WORDS) do CLASS_NAMES[token] = word:sub(1, 1):upper() .. word:sub(2) end
local ROLE_SET = {}
for _, role in ipairs(RaidCheck.ROLES) do ROLE_SET[role] = true end
local byId, byName = {}, {}
for _, row in ipairs(CATALOG) do
    local item = {id = row[1], name = row[2], kind = row[3], minutes = row[4], buff = row[5]}
    byId[item.id], byName[item.name:lower()] = item, item
end

function RaidCheck.Item(id) return byId[id] end
function RaidCheck.ClassName(token) return CLASS_NAMES[token] end
function RaidCheck.IsRole(role) return ROLE_SET[role] == true end
function RaidCheck.Bosses(raid)
    local info = addon.Rules.RaidInfo(raid)
    return info and #info.bosses or 0
end

local function trim(text) return (text:gsub("^%s+", ""):gsub("%s+$", "")) end
local function words(text)
    local list = {}
    for part in (text .. ","):gmatch("([^,]*),") do list[#list + 1] = trim(part) end
    return list
end
-- "Name (Class, Class)" as the name and a class set, or nil, nil and why for a class it does not know.
local function classed(text)
    local base, inner = text:match("^(.-)%s*%(([^()]*)%)$")
    if not base then return trim(text) end
    local classes = {}
    for _, word in ipairs(words(inner)) do
        local token = CLASS_WORDS[word:lower()]
        if not token then return nil, nil, "unknown class '" .. word .. "'" end
        classes[token] = true
    end
    return trim(base), classes
end
local raidKeys
local function raidKey(name)
    if not raidKeys then
        raidKeys = {}
        for key, display in pairs(addon.Rules.RaidNames()) do raidKeys[key:lower()], raidKeys[display:lower()] = key, key end
    end
    return raidKeys[name:lower()]
end
local function alternatives(text)
    local parts, lower, start = {}, text:lower(), 1
    while true do
        local from, to = lower:find("%s+or%s+", start)
        if not from then parts[#parts + 1] = trim(text:sub(start)); return parts end
        parts[#parts + 1] = trim(text:sub(start, from - 1))
        start = to + 1
    end
end
local function number(value)
    if value == math.floor(value) then return string.format("%d", value) end
    return string.format("%.1f", value)
end
-- Hours, rounded down to the half hour so a display never claims more than the bags hold.
local function hours(value) return number(math.floor(value * 2 + 1e-9) / 2) .. "h" end
RaidCheck.Hours = hours
local function hourAmount(text)
    local low, high = text:match("^(%d+%.?%d*)%-(%d+%.?%d*)h$")
    if not low then
        low = text:match("^(%d+%.?%d*)h$")
        high = low
    end
    low, high = tonumber(low), tonumber(high)
    if not low or not high or low <= 0 or high < low or high > RaidCheck.LIMITS.hours then return nil end
    return {kind = "hours", min = low, full = high}
end

-- Every item the list asks about, once and sorted: one question covers every raid and role.
function RaidCheck.ItemIDs(list)
    local seen, ids = {}, {}
    for _, line in ipairs(list.lines) do
        for _, item in ipairs(line.items) do
            if not seen[item.id] then seen[item.id] = true; ids[#ids + 1] = item.id end
        end
    end
    table.sort(ids)
    return ids
end

-- The officers' list as checked lines, or nil and the first problem ("Line 12: ...").
function RaidCheck.Parse(text)
    local limits = RaidCheck.LIMITS
    if type(text) ~= "string" then return nil, "The list is not text" end
    if #text > limits.text then return nil, "The list is longer than " .. limits.text .. " characters" end
    if text:find("[%z\1-\8\11\12\14-\31|]") then return nil, "The list contains a | sign or a control character" end
    local list, raids, count = {lines = {}}, nil, 0
    for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
        count = count + 1
        local line = trim(raw)
        local function problem(why) return nil, "Line " .. count .. ": " .. why end
        local section = line:match("^%[(.*)%]$")
        if line == "" or line:sub(1, 1) == "#" then
            -- Blank lines and comments explain the list; they are never needs.
        elseif section then
            raids = nil
            if trim(section):lower() ~= "all raids" then
                raids = {}
                for _, name in ipairs(words(section)) do
                    local key = raidKey(name)
                    if not key then
                        return problem("unknown raid '" .. name .. "'; use Barrow Deeps, Hyjal Summit, Onyxia's Lair or All raids")
                    end
                    raids[key] = true
                end
            end
        else
            local who, rest = line:match("^([^:]+):%s*(.-)$")
            if not who or rest == "" then return problem("write it as  Who: amount item") end
            local whoText, classes, why = classed(who)
            if why then return problem(why) end
            local roles, everyone = {}, false
            for _, word in ipairs(words(whoText)) do
                local lower = word:lower()
                if lower == "all" then everyone = true
                elseif ROLE_WORDS[lower] then roles[ROLE_WORDS[lower]] = true
                else return problem("unknown role '" .. word .. "'; use All, Tank, Healer, Caster, Melee or Hunter") end
            end
            local need, itemsText
            local lower = rest:lower()
            if lower:match("^per boss%s") then need, itemsText = {kind = "boss"}, rest:sub(9)
            elseif lower:match("^optional%s") then need, itemsText = {kind = "optional"}, rest:sub(9)
            else
                local amount, remainder = rest:match("^(%S+)%s+(.+)$")
                if not amount then return problem("give an amount and at least one item") end
                if amount:match("^%d+$") then
                    local value = tonumber(amount)
                    if value < 1 or value > limits.count then return problem("numbers go from 1 to " .. limits.count) end
                    need = {kind = "count", count = value}
                else
                    need = hourAmount(amount:lower())
                    if not need then
                        return problem("unknown amount '" .. amount .. "'; use a number, per boss, hours such as 3-4h, or optional")
                    end
                end
                itemsText = remainder
            end
            local items, seen = {}, {}
            for _, part in ipairs(alternatives(trim(itemsText))) do
                local name, itemClasses, itemWhy = classed(part)
                if itemWhy then return problem(itemWhy) end
                if not name or name == "" then return problem("an item name is missing") end
                local id = tonumber(name:lower():match("^item:(%d+)$") or "")
                if id then
                    if id < 1 or id > 2147483647 then return problem("item IDs are whole numbers from 1") end
                else
                    local info = byName[name:lower()]
                    if not info then return problem("unknown item '" .. name .. "'; use a name from the guild list or item:ID") end
                    id = info.id
                end
                if seen[id] then return problem("an item appears twice") end
                seen[id] = true
                if need.kind == "hours" and not (byId[id] and byId[id].minutes) then
                    return problem("'" .. name .. "' has no known duration; give a number instead of hours")
                end
                items[#items + 1] = {id = id, classes = itemClasses}
            end
            if #items > limits.items then return problem("at most " .. limits.items .. " items per line") end
            list.lines[#list.lines + 1] = {number = count, raids = raids, roles = not everyone and roles or nil,
                classes = classes, need = need, items = items}
            if #list.lines > limits.lines then return nil, "The list has more than " .. limits.lines .. " needs" end
        end
    end
    if #RaidCheck.ItemIDs(list) > limits.unique then
        return nil, "The list asks about more than " .. limits.unique .. " different items"
    end
    return list
end

-- The lines that apply to one player in one raid, each with only the items that player's class may count.
function RaidCheck.Needs(list, raid, role, class)
    local result = {}
    for _, line in ipairs(list.lines) do
        if (not line.raids or line.raids[raid]) and (not line.roles or (role and line.roles[role]))
            and (not line.classes or (class and line.classes[class])) then
            local usable = {}
            for _, item in ipairs(line.items) do
                if not item.classes or (class and item.classes[class]) then usable[#usable + 1] = item end
            end
            if #usable > 0 then result[#result + 1] = {line = line, items = usable} end
        end
    end
    return result
end

local ORDER = {full = 1, unknown = 2, low = 3, short = 4}
local function worse(a, b)
    if not a then return b end
    if not b then return a end
    return ORDER[b] > ORDER[a] and b or a
end
RaidCheck.Worse = worse

-- member: role, class, counts ({[id] = n}; nil when the bags are unknown), asked ({[id] = true}: the items the
-- counts answer; others count as unknown), buffs ({[id] = true}; nil when unknown) and wellFed.
-- Each row holds its line, the usable items, category, have and hours (known counts), need or min and full,
-- status (full, low, short, unknown or info) and buff (nil when unknown or not a buff).
function RaidCheck.Judge(list, raid, bosses, member)
    local result = {rows = {}, categories = {}}
    for _, need in ipairs(RaidCheck.Needs(list, raid, member.role, member.class)) do
        local line, row = need.line, {line = need.line, items = need.items}
        local kind, known = nil, member.counts ~= nil
        for _, item in ipairs(need.items) do
            local info = byId[item.id]
            if info then kind = kind or info.kind end
            if member.asked and not member.asked[item.id] then known = false end
        end
        row.category = KINDS[kind] or "Other"
        if known then
            local have, total = 0, 0
            for _, item in ipairs(need.items) do
                local count, info = member.counts[item.id] or 0, byId[item.id]
                have = have + count
                if info and info.minutes then total = total + count * info.minutes / 60 end
            end
            row.have, row.hours = have, total
        end
        local amount = line.need
        if amount.kind == "hours" then
            row.min, row.full = amount.min, amount.full
            row.status = not row.hours and "unknown" or row.hours >= amount.full and "full"
                or row.hours >= amount.min and "low" or "short"
        elseif amount.kind == "optional" then
            row.status = "info"
        else
            row.need = amount.kind == "boss" and bosses or amount.count
            row.status = not row.have and "unknown" or row.have >= row.need and "full" or "short"
        end
        if kind == "food" then
            row.buff = member.wellFed
        elseif (kind == "flask" or kind == "elixir") and member.buffs then
            row.buff = false
            for _, item in ipairs(need.items) do
                if member.buffs[item.id] then row.buff = true end
            end
        end
        result.rows[#result.rows + 1] = row
        if row.status ~= "info" then
            local summary = result.categories[row.category] or {lines = 0, met = 0}
            result.categories[row.category] = summary
            summary.lines = summary.lines + 1
            if row.status == "full" then summary.met = summary.met + 1 end
            summary.status = worse(summary.status, row.status)
            if row.buff ~= nil then
                summary.buffable = (summary.buffable or 0) + 1
                if row.buff then summary.on = (summary.on or 0) + 1 end
            end
            result.status = worse(result.status, row.status)
        end
    end
    return result
end

-- What one category column shows for a judged player, and its status (nil: nothing asked of this role).
function RaidCheck.Cell(result, category)
    local summary = result.categories[category]
    if not summary then return "-", nil end
    local text
    if summary.status == "unknown" then
        text = "?"
    elseif summary.lines == 1 then
        for _, row in ipairs(result.rows) do
            if row.category == category and row.status ~= "info" then
                text = row.need and (row.have .. "/" .. row.need) or (hours(row.hours) .. "/" .. hours(row.full))
            end
        end
    else
        text = summary.met .. "/" .. summary.lines .. " ok"
    end
    if summary.buffable then
        local on = summary.on or 0
        text = text .. (on == 0 and ", off" or summary.buffable == 1 and ", on" or (", " .. on .. " on"))
    end
    return text, summary.status
end

local VERDICTS = {full = "OK", low = "LOW", short = "SHORT", unknown = "UNKNOWN", info = "FOR INFO"}
-- One readable line per need for the details box; nameOf(id) names an item.
function RaidCheck.Describe(row, nameOf)
    local names = {}
    for _, item in ipairs(row.items) do names[#names + 1] = nameOf(item.id) end
    local need = row.line.need
    local have
    if row.have == nil then have = "bags unknown"
    elseif need.kind == "hours" then have = row.have .. " in bags = " .. hours(row.hours)
    else have = row.have .. " in bags" end
    local wanted
    if need.kind == "hours" then
        wanted = need.min == need.full and ("needs " .. hours(need.full))
            or ("needs " .. number(need.min) .. "-" .. hours(need.full))
    elseif need.kind == "boss" then wanted = "needs " .. row.need .. " (one per boss)"
    elseif need.kind == "count" then wanted = "needs " .. row.need
    else wanted = "optional" end
    local text = row.category .. ": " .. table.concat(names, " or ") .. " - " .. have .. "; " .. wanted .. ". "
        .. VERDICTS[row.status]
    if row.buff ~= nil then text = text .. ". Buff " .. (row.buff and "on" or "off") end
    return text
end

local DAMAGE = {HUNTER = "Hunter", ROGUE = "Melee", WARRIOR = "Melee", PALADIN = "Melee", MAGE = "Caster",
    WARLOCK = "Caster", PRIEST = "Caster"}
local GUESS = {WARRIOR = "Melee", ROGUE = "Melee", HUNTER = "Hunter", MAGE = "Caster", WARLOCK = "Caster",
    PRIEST = "Healer", PALADIN = "Healer", DRUID = "Healer", SHAMAN = "Healer"}
local GAME = {TANK = "Tank", HEALER = "Healer"}
-- The role a player is judged as, and where it came from. info: override (a role picked in the window),
-- assigned (the group role the game sets), specRole and stat (the player's spec, from their addon), class token.
-- Damage dealers split by class; a Druid's or Shaman's spec decides between caster and melee.
function RaidCheck.Role(info)
    if ROLE_SET[info.override] then return info.override, "set by you" end
    local game, source = info.assigned, "game role"
    if not (GAME[game] or game == "DAMAGER") then game, source = info.specRole, "spec" end
    if GAME[game] then return GAME[game], source end
    if game == "DAMAGER" then
        local role = DAMAGE[info.class]
        if role then return role, source end
        if info.stat == "int" then return "Caster", source .. " and spec" end
        if info.stat == "agi" or info.stat == "str" then return "Melee", source .. " and spec" end
        if info.class == "DRUID" then return "Melee", "guess" end
        if info.class == "SHAMAN" then return "Caster", "guess" end
    end
    local guess = GUESS[info.class]
    if guess then return guess, "guess" end
    return nil, "unknown"
end

-- The asked-about items whose buff is on, and whether the player is Well Fed. auras: {spellId, name} each;
-- spellOf(id) names the buff of an item the guild list does not know.
function RaidCheck.BuffState(auras, items, spellOf)
    local spells, names = {}, {}
    for _, aura in ipairs(auras) do
        if type(aura.spellId) == "number" then spells[aura.spellId] = true end
        if type(aura.name) == "string" then names[aura.name] = true end
    end
    local on = {}
    for _, id in ipairs(items) do
        local info = byId[id]
        local spell = info and info.buff or (not info and spellOf and spellOf(id))
        if spell and spells[spell] then on[id] = true end
    end
    return on, spells[RaidCheck.WELL_FED.spell] == true or names[RaidCheck.WELL_FED.name] == true
end

-- -1, 0 or 1 for dotted version numbers; missing parts count as 0.
function RaidCheck.CompareVersions(a, b)
    local function parts(value)
        local list = {}
        for digits in tostring(value):gmatch("%d+") do list[#list + 1] = tonumber(digits) end
        return list
    end
    local x, y = parts(a), parts(b)
    for index = 1, math.max(#x, #y) do
        local p, q = x[index] or 0, y[index] or 0
        if p ~= q then return p < q and -1 or 1 end
    end
    return 0
end

local MAX_ID = 2147483647
local SPEC_ROLES = {TANK = true, HEALER = true, DAMAGER = true}
local STATS = {str = true, agi = true, int = true}
-- Every field a question or an answer may carry; anything else makes the message invalid.
local FIELDS = {
    rcq = {t = true, v = true, id = true, i = true},
    rcr = {t = true, v = true, id = true, a = true, s = true, e = true, c = true, n = true, b = true, f = true,
        r = true, p = true},
}
local function isId(value) return type(value) == "string" and #value <= 40 and value:match("^%d+%-%d+$") ~= nil end
local function whole(value, low, high)
    return type(value) == "number" and value == math.floor(value) and value >= low and value <= high
end
-- A JSON list of whole numbers as a set, or nil when it is anything else.
local function idList(value, limit)
    if type(value) ~= "table" then return nil end
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    if count ~= #value or count > limit then return nil end
    local set = {}
    for index = 1, count do
        if not whole(value[index], 1, MAX_ID) or set[value[index]] then return nil end
        set[value[index]] = true
    end
    return set
end

function RaidCheck.Request(id, items)
    Check(isId(id), "A raid check needs its id")
    Check(type(items) == "table" and #items <= RaidCheck.LIMITS.unique, "A raid check asks about at most 60 items")
    for _, item in ipairs(items) do Check(whole(item, 1, MAX_ID), "Raid check items are item IDs") end
    return addon.Wire.Pack("rcq", {id = id, i = #items > 0 and items or nil})
end

-- report: version, shared, unreadable, counts {[id] = n}, uncounted {[id] = true}, buffs {[id] = true}, wellFed,
-- role, stat. Bag counts travel only when the player shares them, and only for consumables: other asked-about items
-- are named as not counted. Buffs and the spec are public in the game anyway.
function RaidCheck.Reply(id, report)
    Check(isId(id), "A raid check answer needs the check's id")
    local message = {id = id, a = report.version, s = report.shared == true}
    if message.s and report.unreadable then
        message.e = true
    elseif message.s then
        local counts = {}
        for item, count in pairs(report.counts or {}) do
            if count > 0 then counts[tostring(item)] = math.min(count, RaidCheck.LIMITS.bag) end
        end
        if next(counts) then message.c = counts end
        local skipped = {}
        for item in pairs(report.uncounted or {}) do skipped[#skipped + 1] = item end
        table.sort(skipped)
        if #skipped > 0 then message.n = skipped end
    end
    if report.buffs then
        local buffs = {}
        for item in pairs(report.buffs) do buffs[#buffs + 1] = item end
        table.sort(buffs)
        message.b = buffs
    end
    if type(report.wellFed) == "boolean" then message.f = report.wellFed end
    if SPEC_ROLES[report.role] then message.r = report.role end
    if STATS[report.stat] then message.p = report.stat end
    return addon.Wire.Pack("rcr", message)
end

-- A received question or answer, cleaned, or nil and why. Never raises.
function RaidCheck.Read(text)
    local message, why = addon.Wire.Unpack(text)
    if not message then return nil, why or "malformed" end
    local fields = FIELDS[message.t]
    if not fields then return nil, "unknown message" end
    for key in pairs(message) do
        if not fields[key] then return nil, "unexpected field" end
    end
    if not isId(message.id) then return nil, "check id" end
    if message.t == "rcq" then
        local items = {}
        if message.i ~= nil then
            if not idList(message.i, RaidCheck.LIMITS.unique) then return nil, "items" end
            for index = 1, #message.i do items[index] = message.i[index] end
        end
        return {kind = "request", id = message.id, items = items}
    end
    local version = message.a
    if type(version) ~= "string" or #version < 1 or #version > 24 or version:find("[^%w%.%-]") then
        return nil, "version"
    end
    if type(message.s) ~= "boolean" then return nil, "sharing" end
    local reply = {kind = "reply", id = message.id, version = version, shared = message.s}
    if message.e ~= nil and (message.e ~= true or not message.s or message.c ~= nil) then return nil, "bags" end
    reply.unreadable = message.e
    if message.c ~= nil then
        if not message.s or type(message.c) ~= "table" then return nil, "counts" end
        reply.counts = {}
        for key, count in pairs(message.c) do
            local item = type(key) == "string" and key:match("^[1-9]%d*$") and tonumber(key)
            if not item or item > MAX_ID or not whole(count, 1, RaidCheck.LIMITS.bag) then return nil, "counts" end
            reply.counts[item] = count
        end
    elseif message.s and not reply.unreadable then
        reply.counts = {}
    end
    if message.n ~= nil then
        if not reply.counts then return nil, "not counted" end
        reply.uncounted = idList(message.n, RaidCheck.LIMITS.unique)
        if not reply.uncounted then return nil, "not counted" end
        for item in pairs(reply.uncounted) do
            if reply.counts[item] then return nil, "not counted" end
        end
    end
    if message.b ~= nil then
        reply.buffs = idList(message.b, RaidCheck.LIMITS.unique)
        if not reply.buffs then return nil, "buffs" end
    end
    if message.f ~= nil and type(message.f) ~= "boolean" then return nil, "food" end
    if message.r ~= nil and not SPEC_ROLES[message.r] then return nil, "role" end
    if message.p ~= nil and not STATS[message.p] then return nil, "stat" end
    reply.wellFed, reply.role, reply.stat = message.f, message.r, message.p
    return reply
end

addon.RaidCheck = RaidCheck
