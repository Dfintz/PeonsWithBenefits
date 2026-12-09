-- SPDX-License-Identifier: Apache-2.0
-- Original code. WoW SavedVariables are account-wide, so each readable guild club id owns a separate
-- journal, sync state, and guild-specific UI state. A guild switch takes effect only after /reload.
local _, addon = ...
local Guilds = {}
local UI_KEYS = {"snapshotCheck", "encounterCandidates", "wipes", "raidCheck"}
local KEY_PATTERN = "^club:[1-9]%d*$"
local registry, attached
local damaged = false
local currentKey, currentWhy, currentStatus, currentLock
local reloadPending = false

local function validKey(value)
    return type(value) == "string" and #value <= 25 and value:match(KEY_PATTERN) ~= nil
end

local function validText(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and not value:find("[%c|]")
end

local function validSummary(value)
    return type(value) == "table" and type(value.events) == "number"
        and value.events >= 0 and value.events == math.floor(value.events)
        and (value.last == nil or type(value.last) == "number")
        and (value.leader == nil or validText(value.leader, 160))
        and (value.leaderStatus == nil or value.leaderStatus == "yes" or value.leaderStatus == "no"
            or value.leaderStatus == "roster not read yet" or value.leaderStatus == "unavailable")
        and (value.readable == nil or type(value.readable) == "boolean")
end

local function validSet(value)
    if type(value) ~= "table" then return false end
    if value.db ~= nil and type(value.db) ~= "table" then return false end
    if value.sync ~= nil and type(value.sync) ~= "table" then return false end
    if value.ui ~= nil then
        if type(value.ui) ~= "table" then return false end
        for key, entry in pairs(value.ui) do
            if key ~= "snapshotCheck" and key ~= "encounterCandidates" and key ~= "wipes" and key ~= "raidCheck" then
                return false
            end
            if entry ~= nil and type(entry) ~= "table" then return false end
        end
    end
    return true
end

local function validRegistry(value)
    if type(value) ~= "table" or value.version ~= 1
        or (value.active ~= nil and not validKey(value.active))
        or type(value.names) ~= "table" or type(value.characters) ~= "table"
        or type(value.parked) ~= "table" then return false end
    for key, name in pairs(value.names) do
        if not validKey(key) or not validText(name, 64) then return false end
    end
    for character, key in pairs(value.characters) do
        if not validText(character, 160) or not validKey(key) then return false end
    end
    for key, set in pairs(value.parked) do
        if not validKey(key) or not validSet(set) then return false end
    end
    if value.unclaimed ~= nil then
        if not validSet(value.unclaimed) or type(value.unclaimed.refused) ~= "table"
            or not validSummary(value.unclaimed.summary)
            or (value.unclaimed.keptAt ~= nil and type(value.unclaimed.keptAt) ~= "number") then return false end
        for key, refused in pairs(value.unclaimed.refused) do
            if not validKey(key) or refused ~= true then return false end
        end
    end
    if value.aside ~= nil then
        if type(value.aside) ~= "table" or not validKey(value.aside.key)
            or not validSummary(value.aside.summary) then return false end
    end
    if value.claimAside ~= nil and not validKey(value.claimAside) then return false end
    return true
end

local function emptyRegistry()
    return {version = 1, names = {}, characters = {}, parked = {}}
end

local function ensureRegistry()
    if CappedDKP_Guilds == nil then CappedDKP_Guilds = emptyRegistry() end
    if not validRegistry(CappedDKP_Guilds) then
        damaged = true
        return false
    end
    registry = CappedDKP_Guilds
    return true
end

local function uiTable()
    if CappedDKP_UI == nil then CappedDKP_UI = {version = 1, windows = {}} end
    if type(CappedDKP_UI) ~= "table" or CappedDKP_UI.version ~= 1
        or type(CappedDKP_UI.windows) ~= "table" then return nil end
    return CappedDKP_UI
end

local function takeLive()
    local set = {db = CappedDKP_DB, sync = CappedDKP_Sync, ui = {}}
    local preferences = uiTable()
    if preferences then
        for _, key in ipairs(UI_KEYS) do
            set.ui[key] = preferences[key]
            preferences[key] = nil
        end
    end
    CappedDKP_DB, CappedDKP_Sync, CappedDKP_Export = nil, nil, nil
    return set
end

local function putLive(set)
    CappedDKP_DB = set and set.db or nil
    CappedDKP_Sync = set and set.sync or nil
    CappedDKP_Export = nil
    local preferences = uiTable()
    if preferences then
        for _, key in ipairs(UI_KEYS) do
            preferences[key] = set and set.ui and set.ui[key] or nil
        end
    end
end

local function rawDatabase()
    if attached and attached.practice and attached.liveContext then
        return attached.liveContext.database
    end

    return attached and attached.database or CappedDKP_DB
end

local function oldJournal(db)
    return type(db)=="table" and (db.version==1 or db.version==2)
end

local function olderGuildRecords(key)
    local parked=registry and key and registry.parked[key]
    return oldJournal(CappedDKP_DB) or oldJournal(parked and parked.db)
        or registry and (registry.unclaimed or registry.aside or registry.claimAside)
end

local function liveEmpty(database)
    local db = database
    if db == nil then return true end
    if type(db) ~= "table" then return false end
    if db.version~=addon.Ledger.VERSION and db.version~=addon.Ledger.PACKED_VERSION then return false end
    if type(db.events) == "table" then return next(db.events) == nil end
    if addon.Storage and type(addon.Storage.Unpack) == "function" then
        local ok, unpacked = pcall(addon.Storage.Unpack, db)
        if ok and type(unpacked) == "table" and type(unpacked.events) == "table" then
            return next(unpacked.events) == nil
        end
    end
    return false
end

local function remember(key, actor)
    if not registry or not validKey(key) then return end
    if validText(actor, 160) then registry.characters[actor] = key end
    local label = addon.Client.GuildLabel()
    if validText(label, 64) then registry.names[key] = label end
end

function Guilds.Login(actor)
    damaged,attached,registry=false,nil,nil
    currentKey, currentWhy, currentStatus, currentLock = nil, nil, nil, nil
    if not ensureRegistry() then return false end
    local key, why = addon.Client.GuildKey()
    local target = key or (validText(actor, 160) and registry.characters[actor] or nil)
    if registry.unclaimed or registry.aside or registry.claimAside then return false end
    -- A member may restore their empty journal and saved recorder without the
    -- registry. Recover its own guild first, even when logging into another.
    if not registry.active and not next(registry.parked) and liveEmpty(CappedDKP_DB) then
        local sync=CappedDKP_Sync
        local member=type(sync)=="table" and sync.memberView
        if type(member)=="table" and validKey(member.guildKey) and addon.MemberView:HasJoined(member.guildKey) then
            registry.active=member.guildKey
        end
    end
    local parked = target and registry.parked[target]
    -- A retired active copy cannot start a new journal. A known other guild's
    -- saved copy can still be restored and checked under its own format.
    if oldJournal(CappedDKP_DB) and not (registry.active and target ~= registry.active and parked and parked.db) then
        return false
    end
    if target and target ~= registry.active then
        if registry.active then
            registry.parked[registry.active] = takeLive()
            putLive(registry.parked[target])
            registry.parked[target] = nil
            registry.active = target
        elseif liveEmpty(CappedDKP_DB) then
            putLive(registry.parked[target])
            registry.parked[target] = nil
            registry.active = target
        end
    end
    if key then remember(key, actor) end
    currentKey, currentWhy = key, why
    return not olderGuildRecords(target)
end

function Guilds.Attach(ledger)
    attached = ledger
    if ledger then
        ledger.genesisGuard=function(data)
            local key=addon.Client.GuildKey()
            addon.Check(key and key==ledger.guildKey and key==data.guildKey and addon.Client.IsGuildMaster()==true
                and data.leader==ledger.actor,"Only the verified Guild Master may create this guild's ledger")
            addon.Check(not addon.MemberView:HasJoined(key),
                "You already joined this guild's ledger. Refresh the member view; do not create a second ledger.")
        end
    end
    Guilds.Refresh(true)
end

function Guilds.Refresh(silent)
    if olderGuildRecords(addon.Client.GuildKey()) or oldJournal(rawDatabase()) then
        currentStatus,currentLock="unsupported","Older guild journal: update the addon. Existing records are preserved; a new ledger cannot be created here."
    elseif damaged or not registry then
        currentStatus = "damaged"
        currentLock = "Guild records damaged; restore a SavedVariables backup."
    else
        local key, why = addon.Client.GuildKey()
        local actor = attached and attached.actor
        if key then remember(key, actor) end
        currentKey, currentWhy = key, why
        if not key then
            currentStatus = why or "pending"
            currentLock = why == "none" and "Not in a guild: guild records are read-only."
                or why == "unavailable" and "Guild identity is unavailable; guild records are read-only."
                or why == "unreadable" and "Guild identity could not be read; guild records are read-only."
                or "Waiting for the game to confirm your guild; records are read-only until then."
        elseif registry.active == nil and liveEmpty(rawDatabase()) then
            registry.active = key
            currentStatus, currentLock = "owned", nil
        elseif registry.active == nil then
            local config=attached and not attached.practice and attached.state.config
            if config and config.guildKey==key then
                registry.active=key
                currentStatus,currentLock="owned",nil
            elseif config then
                currentStatus,currentLock="foreign","The journal belongs to another guild. No records will be changed."
            else
                currentStatus,currentLock="unavailable","Cannot verify the guild that owns this journal. Preserve it; do not create a replacement."
            end
        elseif attached and not attached.practice and attached.state.config and attached.state.config.guildKey~=key then
            currentStatus,currentLock="foreign","The journal belongs to another guild. No records will be changed."
        elseif registry.active == key then
            currentStatus, currentLock = "owned", nil
        else
            local activeName = registry.names[registry.active] or "another guild"
            local currentName = addon.Client.GuildLabel() or "this guild"
            currentStatus = "foreign"
            currentLock = "This character is in " .. currentName .. "; the records loaded are " .. activeName
                .. "'s. Type /reload to switch."
        end
    end
    if attached then
        attached.guildKey = not damaged and registry and registry.active or nil
        attached.guildLock = currentLock
    end
    local changed = currentStatus ~= Guilds.lastNotifiedStatus or currentLock ~= Guilds.lastNotifiedLock
    Guilds.lastNotifiedStatus, Guilds.lastNotifiedLock = currentStatus, currentLock
    if changed and not silent and type(Guilds.onChange) == "function" then Guilds.onChange() end
    return currentStatus, currentLock
end

function Guilds.Status()
    return currentStatus
end

function Guilds.Describe()
    local name = registry and registry.active and registry.names[registry.active]
    return tostring(currentStatus or "unavailable") .. (name and " - " .. name or "")
end

function Guilds.Name(key)
    return registry and registry.names[key] or nil
end

function Guilds.Show()
    Guilds.Refresh()
    return currentLock or ("Guild records: " .. Guilds.Describe())
end

-- The Guild Master may discard an empty journal this version can't read, but only on this guild's own copy: no other
-- guild's records waiting to be claimed or set aside, and not while Test mode is on. Otherwise false and what is
-- missing, so a refused clear can name it.
function Guilds.ClearableOldJournal()
    if reloadPending then return false, "the journal was already cleared; type /reload to finish" end
    if damaged or not registry then return false, "the guild list on this PC can't be read" end
    if not addon.Storage.EmptyUnsupported(CappedDKP_DB) then
        return false, "the journal on this PC isn't an empty one from another version"
    end
    if registry.unclaimed or registry.aside or registry.claimAside then
        return false, "another guild's records on this PC are waiting to be claimed or set aside (see Guild records)"
    end
    if attached and attached.practice then return false, "Test mode is on" end
    local key, why = addon.Client.GuildKey()
    if not key then
        return false, why == "none" and "you aren't in a guild"
            or ("the game hasn't reported your guild yet (" .. tostring(why) .. ")")
    end
    if registry.active ~= nil and registry.active ~= key then
        return false, "the records on this PC belong to another guild"
    end
    if registry.parked[key] ~= nil then return false, "this guild's records are set aside on this PC" end
    local master = addon.Client.IsGuildMaster()
    if master == nil then return false, "your guild rank hasn't loaded yet; open the guild roster, then try again" end
    if master ~= true then return false, "you aren't the Guild Master" end
    return true
end

-- Replaces only CappedDKP_DB. The guild registry, sync state and UI settings are left exactly as they are. The game
-- saves the cleared journal at the next /reload or logout; Forever blocks an addon from reloading the interface itself.
function Guilds.ClearOldJournal()
    local ok, why = Guilds.ClearableOldJournal()
    addon.Check(ok, "Can't clear the journal: " .. tostring(why) .. "; nothing was changed")
    CappedDKP_DB = {version = addon.Ledger.VERSION, events = {}}
    reloadPending = true
end

-- True after this session cleared the journal: nothing reads it until the player types /reload.
function Guilds.ReloadPending()
    return reloadPending
end

-- Button label and wording: an empty unreadable journal is usually older, but a downgrade leaves a newer one.
function Guilds.ClearJournalWords()
    local version = type(CappedDKP_DB) == "table" and CappedDKP_DB.version
    local newer = type(version) == "number" and version > addon.Ledger.VERSION
    return newer and "Clear empty journal" or "Clear old journal", newer and "a newer" or "an older"
end

addon.Client.OnRosterUpdate(Guilds.Refresh)
addon.Guilds = Guilds
