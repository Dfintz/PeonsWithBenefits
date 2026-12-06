-- SPDX-License-Identifier: Apache-2.0
-- Original code. WoW SavedVariables are account-wide, so each readable guild club id owns a separate
-- journal, sync state, and guild-specific UI state. A guild switch takes effect only after /reload.
local _, addon = ...
local Guilds = {}
local UI_KEYS = {"snapshotCheck", "encounterCandidates", "wipes", "raidCheck"}
local KEY_PATTERN = "^club:[1-9]%d*$"
local registry, attached
local damaged, asideConflict, reloadNeeded = false, false, false
local currentKey, currentWhy, currentStatus, currentLock
local prompt, promptMode, promptShown = nil, nil, {}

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

local function liveEmpty(database)
    local db = database
    if db == nil then return true end
    if type(db) ~= "table" then return false end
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

local function currentSummary()
    local database = rawDatabase()
    local events = type(database) == "table" and type(database.events) == "table" and database.events or nil
    local state = attached and attached.state
    local readable = state ~= nil and events ~= nil
    local leader = readable and state.config and state.config.leader or nil
    local last = events and events[#events]
    local member
    if leader then member = addon.Client.GuildMember(leader) end
    return {
        readable = readable,
        events = events and #events or 0,
        last = last and type(last.time) == "number" and last.time or nil,
        leader = leader,
        leaderStatus = not leader and "unavailable" or member == true and "yes"
            or member == false and "no" or "roster not read yet"
    }
end

local function summaryText(summary, key)
    local guildName = addon.Client.GuildLabel()
        or registry and registry.names[key] or "name unavailable"
    local lines = {"Guild: " .. guildName}
    if not summary or summary.readable == false then
        lines[#lines + 1] = "Journal could not be read (preserved unchanged)."
        if summary then lines[#lines + 1] = "Entries: " .. tostring(summary.events) end
        return table.concat(lines, "\n")
    end
    lines[#lines + 1] = "Journal leader: " .. tostring(summary.leader or "not recorded")
    lines[#lines + 1] = "Entries: " .. tostring(summary.events)
    local last = "none"
    if type(summary.last) == "number" then
        local ok, formatted = pcall(addon.FormatTime, summary.last)
        last = ok and tostring(formatted) or tostring(summary.last)
    end
    lines[#lines + 1] = "Last entry: " .. last
    lines[#lines + 1] = "Leader in guild roster: " .. tostring(summary.leaderStatus or "unavailable")
    return table.concat(lines, "\n")
end

local function reporter(message)
    if type(Guilds.report) == "function" then Guilds.report(message) end
end

local function hidePrompt()
    promptMode = nil
    if prompt then prompt:Hide() end
end

local function makePrompt()
    if prompt then return end
    prompt = CreateFrame("Frame", "CappedDKPGuildPrompt", UIParent, "BackdropTemplate")
    prompt:Hide()
    prompt:SetSize(470, 220)
    prompt:SetPoint("CENTER", 0, 160)
    prompt:SetClampedToScreen(true)
    prompt:EnableMouse(true)
    prompt:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", edgeSize = 32})
    addon.SolidWindow(prompt, "FULLSCREEN_DIALOG")
    if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPGuildPrompt" end
    local close = CreateFrame("Button", nil, prompt, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -5, -5)
    local title = prompt:CreateFontString(nil, "OVERLAY", addon.Font("NormalLarge"))
    title:SetPoint("TOPLEFT", 24, -22)
    title:SetText("PwB Loot guild records")
    local body = prompt:CreateFontString(nil, "OVERLAY", addon.Font("Highlight"))
    body:SetPoint("TOPLEFT", 24, -54)
    body:SetWidth(420)
    body:SetJustifyH("LEFT")
    body:SetWordWrap(true)
    local function addButton(label, x, callback)
        local button = CreateFrame("Button", nil, prompt, "UIPanelButtonTemplate")
        button:SetSize(150, 28)
        button:SetPoint("BOTTOMLEFT", x, 22)
        button:SetText(label)
        button:SetScript("OnClick", callback)
        return button
    end
    prompt.body = body
    prompt.claim = addButton("Claim for this guild", 20, function()
        local ok, message
        if promptMode == "claim-aside" then ok, message = Guilds.ClaimAside()
        else ok, message = Guilds.Claim() end
        if message then reporter(message) end
        if ok then hidePrompt() end
    end)
    prompt.refuse = addButton("Not this guild", 165, function()
        local ok, message
        if promptMode == "claim-aside" then ok, message = Guilds.RefuseAside()
        else ok, message = Guilds.SetAside() end
        if message then reporter(message) end
        if ok then hidePrompt() end
    end)
    prompt.later = addButton("Decide later", 310, hidePrompt)
end

local function showPrompt(mode)
    makePrompt()
    promptMode = mode
    local key = currentKey
    local saved = mode == "claim-aside" and registry.unclaimed or nil
    local summary = saved and saved.summary or currentSummary()
    local lines = {mode == "claim-aside"
        and "An earlier journal is safely set aside. Claim it for this guild only if it belongs here."
        or "This journal has no confirmed guild owner. Choose before recording or syncing guild data."}
    lines[#lines + 1] = summaryText(summary, saved and registry.aside and registry.aside.key or key)
    if mode == "claim-aside" then lines[#lines + 1] = "Claiming it requires /reload." end
    prompt.body:SetText(table.concat(lines, "\n\n"))
    prompt:Show()
end

function Guilds.Login(actor)
    damaged, asideConflict, reloadNeeded = false, false, false
    currentKey, currentWhy, currentStatus, currentLock = nil, nil, nil, nil
    promptShown = {}
    if not ensureRegistry() then return false end
    if registry.aside then
        if registry.unclaimed then
            asideConflict = true
            return false
        end
        local unclaimed = takeLive()
        unclaimed.refused = {[registry.aside.key] = true}
        local clockOK, keptAt = pcall(addon.Client.Clock)
        unclaimed.keptAt = clockOK and keptAt or nil
        unclaimed.summary = registry.aside.summary
        registry.unclaimed = unclaimed
        registry.aside = nil
    end
    local key, why = addon.Client.GuildKey()
    local target = key or (validText(actor, 160) and registry.characters[actor] or nil)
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
    if registry.claimAside == registry.active then
        if registry.unclaimed and liveEmpty(CappedDKP_DB) then
            putLive(registry.unclaimed)
            registry.unclaimed = nil
        end
        registry.claimAside = nil
    end
    if key then remember(key, actor) end
    currentKey, currentWhy = key, why
    return true
end

function Guilds.Attach(ledger)
    attached = ledger
    Guilds.Refresh(true)
end

function Guilds.Refresh(silent)
    if damaged or not registry then
        currentStatus = "damaged"
        currentLock = "Guild records damaged; restore a SavedVariables backup."
    else
        local key, why = addon.Client.GuildKey()
        local actor = attached and attached.actor
        if key then remember(key, actor) end
        currentKey, currentWhy = key, why
        if asideConflict then
            currentStatus = "aside-conflict"
            currentLock = "Another journal is already set aside; both journals are preserved. Export a backup before continuing."
        elseif reloadNeeded then
            currentStatus = "reload"
            currentLock = "Type /reload to finish the guild records change."
        elseif not key then
            currentStatus = why or "pending"
            currentLock = why == "none" and "Not in a guild: guild records are read-only."
                or why == "unavailable" and "Guild identity is unavailable; guild records are read-only."
                or why == "unreadable" and "Guild identity could not be read; guild records are read-only."
                or "Waiting for the game to confirm your guild; records are read-only until then."
        elseif registry.active == nil and liveEmpty(rawDatabase()) then
            registry.active = key
            currentStatus, currentLock = "owned", nil
        elseif registry.active == nil then
            currentStatus = "unowned"
            currentLock = "Guild records are unclaimed; open /cdkp guild to review before recording."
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
    if not damaged and currentStatus == "unowned" and not promptShown.unowned then
        promptShown.unowned = true
        showPrompt("unowned")
    elseif not damaged and currentStatus == "owned" and registry.unclaimed
        and not registry.unclaimed.refused[currentKey] and not promptShown.claimAside then
        promptShown.claimAside = true
        showPrompt("claim-aside")
    end
    local changed = currentStatus ~= Guilds.lastNotifiedStatus or currentLock ~= Guilds.lastNotifiedLock
    Guilds.lastNotifiedStatus, Guilds.lastNotifiedLock = currentStatus, currentLock
    if changed and not silent and type(Guilds.onChange) == "function" then Guilds.onChange() end
    return currentStatus, currentLock
end

function Guilds.Claim()
    if damaged or currentStatus ~= "unowned" or not currentKey or not registry then
        return false, currentLock or "There is no unclaimed journal to assign."
    end
    registry.active = currentKey
    remember(currentKey, attached and attached.actor)
    reloadNeeded = false
    Guilds.Refresh()
    return true, "Journal assigned to " .. (addon.Client.GuildLabel() or "this guild") .. "."
end

function Guilds.SetAside()
    if damaged or currentStatus ~= "unowned" or not currentKey or not registry then
        return false, currentLock or "There is no unclaimed journal to set aside."
    end
    if registry.unclaimed then
        return false, "Another journal is already set aside; current records are unchanged."
    end
    registry.aside = {key = currentKey, summary = currentSummary()}
    reloadNeeded = true
    Guilds.Refresh()
    return true, "Journal preserved aside. Type /reload to start an empty guild ledger."
end

function Guilds.ClaimAside()
    if damaged or currentStatus ~= "owned" or not registry or not registry.unclaimed
        or not currentKey or liveEmpty(rawDatabase()) == false then
        return false, "The set-aside journal cannot be loaded here; current records are unchanged."
    end
    registry.claimAside = currentKey
    reloadNeeded = true
    Guilds.Refresh()
    return true, "Set-aside journal preserved. Type /reload to load it for this guild."
end

function Guilds.RefuseAside()
    if damaged or currentStatus ~= "owned" or not registry or not registry.unclaimed or not currentKey then
        return false, "There is no set-aside journal to decline."
    end
    registry.unclaimed.refused[currentKey] = true
    promptShown.claimAside = true
    Guilds.Refresh()
    return true, "Set-aside journal remains untouched."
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
    if currentStatus == "unowned" then
        showPrompt("unowned")
        return true
    end
    if currentStatus == "owned" and registry.unclaimed and currentKey
        and not registry.unclaimed.refused[currentKey] then
        showPrompt("claim-aside")
        return true
    end
    return currentLock or ("Guild records: " .. Guilds.Describe())
end

addon.Client.OnRosterUpdate(Guilds.Refresh)
addon.Guilds = Guilds
