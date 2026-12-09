-- SPDX-License-Identifier: Apache-2.0
-- Original roster review UI. Reads are display-only; registrations require a reviewed journal action.
local _, addon = ...
local RosterUI = {}

local roleOrder = {"officers", "lootmasters", "raidleaders"}
local roleNames = {officers = "Officers", lootmasters = "Loot Masters", raidleaders = "Raid leaders"}
-- Every row of a page fits the list without scrolling inside it.
local pageSize = 11
-- One reviewed batch: about a raid roster plus a few spare, still one reviewable page of lines.
local maxProposal = 40
local specsByClass = {
    warrior = {"Arms", "Fury", "Protection"},
    paladin = {"Holy", "Protection", "Retribution"},
    hunter = {"Beast Mastery", "Marksmanship", "Survival"},
    rogue = {"Assassination", "Combat", "Subtlety"},
    priest = {"Discipline", "Holy", "Shadow"},
    shaman = {"Elemental", "Enhancement", "Restoration"},
    mage = {"Arcane", "Fire", "Frost"},
    warlock = {"Affliction", "Demonology", "Destruction"},
    druid = {"Balance", "Feral", "Restoration"},
    deathknight = {"Blood", "Frost", "Unholy"},
    monk = {"Brewmaster", "Mistweaver", "Windwalker"},
    demonhunter = {"Havoc", "Vengeance"},
    evoker = {"Devastation", "Preservation", "Augmentation"}
}

-- What can stop a chosen member from being recorded: a short flag for the review list and a sentence for the member pane.
local problemFlag = {
    gone = "NOT IN THE GUILD LIST", class = "CLASS UNREADABLE", spec = "NEEDS SPEC",
    exists = "ACCOUNT EXISTS - USE ADD AS ALT", account = "NEEDS ACCOUNT ID", unknown = "UNKNOWN ACCOUNT ID"
}
-- What the member is missing, in the words of the "Fix first" line of the review.
local problemNeeds = {
    gone = "guild list", class = "class", spec = "spec", exists = "account ID", account = "account ID", unknown = "account ID"
}
local maxFixList = 8
-- Lines of the review the scroll area shows without scrolling.
local reviewLines = 15
local problemHelp = {
    gone = "This member is no longer in the guild list.",
    class = "The class can't be read, so no spec can be chosen. Nothing is guessed.",
    spec = "Choose the spec this character plays.",
    exists = "This account ID already exists. A returning player is added as an alt of the original account.",
    account = "Type the existing account ID this alt joins.",
    unknown = "That account ID doesn't exist or has left. Type an active account ID exactly."
}

local function isChosen(decision)
    return decision ~= nil and (decision.action == "new" or decision.action == "alt")
end

local function hasRole(ledger, name)
    return ledger ~= nil and pcall(addon.Rules.RequireRole, ledger.state, ledger.actor, name)
end

local function copyMap(source)
    local result = {}
    for key, value in pairs(source or {}) do result[key] = value end
    return result
end

function RosterUI.Read(ledger)
    if ledger and ledger.rosterProvider then return ledger.rosterProvider() end
    return addon.Client.GuildRoster()
end

function RosterUI.Specs(className)
    if type(className) ~= "string" then return nil end
    local key = className:lower():gsub("[%s%p]", "")
    return specsByClass[key]
end

function RosterUI.Usable(roster)
    return type(roster) == "table" and roster.fresh == true and not roster.issue
        and type(roster.members) == "table" and #roster.members > 0
        and type(roster.ranks) == "table" and #roster.ranks > 0
end

-- Guild ranks in rank order, each with its members' full names sorted. Display only; nothing is inferred.
function RosterUI.RankMembers(roster)
    local result, byName = {}, {}
    for _, rank in ipairs(type(roster) == "table" and roster.ranks or {}) do
        if type(rank.name) == "string" and not byName[rank.name] then
            byName[rank.name] = {name = rank.name, members = {}}
            result[#result + 1] = byName[rank.name]
        end
    end
    for _, member in ipairs(type(roster) == "table" and roster.members or {}) do
        local entry = type(member.name) == "string" and byName[member.rank]
        if entry then entry.members[#entry.members + 1] = member.name end
    end
    for _, entry in ipairs(result) do table.sort(entry.members) end
    return result
end

function RosterUI.NamesForRanks(roster, chosen)
    local names, seen = {}, {}
    for _, entry in ipairs(RosterUI.RankMembers(roster)) do
        if chosen[entry.name] then
            for _, name in ipairs(entry.members) do
                if not seen[name] then names[#names + 1] = name; seen[name] = true end
            end
        end
    end
    table.sort(names)
    return names
end

function RosterUI.ShortNames(names, limit)
    local parts = {}
    for index, name in ipairs(names) do
        if index > limit then
            parts[#parts + 1] = "+" .. (#names - limit) .. " more"
            break
        end
        parts[#parts + 1] = name:match("^(.*)%-[^%-]+$") or name
    end
    return table.concat(parts, ", ")
end

function RosterUI.Signature(roster)
    local members = {}
    for _, member in ipairs(type(roster) == "table" and roster.members or {}) do
        local name, rank, class = tostring(member.name or ""), tostring(member.rank or ""), tostring(member.class or "")
        members[#members + 1] = #name .. ":" .. name .. #rank .. ":" .. rank .. #class .. ":" .. class
    end
    table.sort(members)
    return table.concat(members, "|")
end

function RosterUI.Unregistered(ledger, roster)
    local list = {}
    local characters = ledger and ledger.state and ledger.state.characters or {}
    for _, member in ipairs(type(roster) == "table" and roster.members or {}) do
        if type(member.name) == "string" and not characters[member.name] then
            list[#list + 1] = member
        end
    end
    return list
end

function RosterUI.BuildProposal(ledger, roster, decisions, checker, reason)
    addon.Check(RosterUI.Usable(roster), "Bulk registration needs a fresh, complete, non-empty roster read")
    addon.Check(ledger and ledger.state.config, "Set up the guild before registering roster members")
    addon.Rules.RequireRole(ledger.state, ledger.actor, "lootmasters")
    addon.Text(reason, "Roster review note")
    addon.Check(#reason <= 240, "Roster review note is too long")
    local active = addon.Policy.Active(ledger.state)
    if active then addon.Text(checker, "Independent second officer") end
    local observed = {}
    for _, member in ipairs(roster.members) do observed[member.name] = member end
    local proposal = {}
    for character, choice in pairs(decisions or {}) do
        local action = choice.action or "skip"
        if action ~= "skip" then
            addon.Check(action == "new" or action == "alt", "Choose Add as player, Add as alt or Skip")
            local member = observed[character]
            addon.Check(member, "Selected character is no longer in the roster")
            addon.Check(not ledger.state.characters[character], "Selected character is already registered")
            local specs = RosterUI.Specs(member.class)
            addon.Check(specs, "Class is unavailable or unrecognized; do not guess a spec")
            local allowed = false
            for _, value in ipairs(specs) do if value == choice.spec then allowed = true end end
            addon.Check(allowed, "Choose a spec from the selected character's class")
            local account
            if action == "new" then
                account = character
                addon.Check(not ledger.state.accounts[account], "Returning players must be added as an alt of the original account")
            else
                addon.Text(choice.account, "Existing shared account")
                local target = ledger.state.accounts[choice.account]
                addon.Check(target and not target.departed, "Add as alt must name an active existing account ID")
                account = choice.account
            end
            local entry = {
                character = character, action = action, account = account, spec = choice.spec,
                reason = reason .. "; roster read at " .. tostring(roster.readAt or "unknown time")
            }
            if active then entry.checker = checker
            elseif type(checker) == "string" and checker:match("%S") and checker ~= "-" then
                entry.checker = checker
            end
            proposal[#proposal + 1] = entry
        end
    end
    table.sort(proposal, function(a, b) return a.character < b.character end)
    addon.Check(#proposal > 0, "Choose Add as player or Add as alt for at least one member; Skip is the default")
    addon.Check(#proposal <= maxProposal, "Review at most " .. maxProposal .. " members at a time")
    return proposal
end

function RosterUI.Preflight(ledger, proposal, roster, time)
    addon.Check(RosterUI.Usable(roster), "Roster read is no longer fresh and complete")
    addon.Integer(time, "Batch server time", 0)
    local snapshot = {ranks = {}, fresh = roster.fresh, issue = roster.issue, readAt = roster.readAt}
    for _, member in ipairs(roster.members) do snapshot.ranks[member.name] = member.rank end
    local state = addon.Copy(ledger.state)
    for index, data in ipairs(proposal) do
        local entry = {
            version = addon.Ledger.EVENT_VERSION, id = #ledger.database.events + index, kind = "rosteradd",
            actor = ledger.actor, time = time, data = addon.Copy(data)
        }
        entry.data.storage = "compact-v1"
        entry.data.membershipSnapshot = addon.Copy(snapshot)
        if addon.Policy.Active(state) then entry.data.pendingOrder = "hold-v2" end
        addon.Rules.Apply(state, entry)
    end
    return state, snapshot
end

local function names(list)
    if not list or #list == 0 then return "nobody" end
    return table.concat(list, ", ")
end

local function changes(before, after)
    local had, has, parts = {}, {}, {}
    for _, name in ipairs(before or {}) do had[name] = true end
    for _, name in ipairs(after or {}) do
        has[name] = true
        if not had[name] then parts[#parts + 1] = "+" .. name end
    end
    for _, name in ipairs(before or {}) do
        if not has[name] then parts[#parts + 1] = "-" .. name end
    end
    return parts
end

local function setupHint(ledger)
    if not ledger then return "Journal unavailable. Check Diagnostics; do not start a replacement." end
    if ledger.guildLock then return ledger.guildLock end
    if addon.MemberView:HasJoined(addon.Client.GuildKey()) then
        return "You already joined a recorder. Open Member view with /pwb sync members."
    end
    if addon.Client.IsGuildMaster() ~= true then
        return "Only the in-game Guild Master sets up the guild. Open Member view with /pwb sync members."
    end
    return "Set up guild: review ranks, choose a loot method, assign roles by character name, then publish.", true
end

function RosterUI.Report(ledger, roster)
    local lines = {}
    if ledger and ledger.practice then lines[#lines + 1] = "TEST MODE - fictional roster. Your real guild is not read." end
    if type(roster) ~= "table" then roster = {members = {}, ranks = {}, issue = "roster unavailable"} end
    local members, ranks = roster.members or {}, roster.ranks or {}
    if roster.issue then
        lines[#lines + 1] = "Roster read incomplete: " .. tostring(roster.issue) .. ". Roles stay as they are."
    elseif not roster.fresh then
        lines[#lines + 1] = "Roster not fresh yet. Open the Guild tab or wait a moment. Roles stay as they are."
    end
    lines[#lines + 1] = "Guild: " .. #members .. " members, " .. #ranks .. " ranks"
        .. ((roster.fresh and not roster.issue) and " (fresh read)" or "")
    local s = ledger and ledger.state
    local config = s and s.config
    local roleRanks = config and config.roleRanks or {}
    local rankRoles, counts, seenRank = {}, {}, {}
    for _, role in ipairs(roleOrder) do
        for _, rank in ipairs(roleRanks[role] or {}) do
            rankRoles[rank] = rankRoles[rank] or {}
            table.insert(rankRoles[rank], roleNames[role])
        end
    end
    for _, member in ipairs(members) do counts[member.rank] = (counts[member.rank] or 0) + 1 end
    if #ranks > 0 then
        -- One wrapped line keeps every rank visible in the short summary area.
        local parts = {}
        for _, rank in ipairs(ranks) do
            seenRank[rank.name] = true
            local mapped = rankRoles[rank.name]
            parts[#parts + 1] = rank.name .. " (" .. (counts[rank.name] or 0) .. ")"
                .. (mapped and (" -> " .. table.concat(mapped, ", ")) or "")
        end
        lines[#lines + 1] = (next(rankRoles) and "Guild ranks (members) -> role: " or "Guild ranks (members): ")
            .. table.concat(parts, "; ")
    end
    lines[#lines + 1] = ""
    if not config then
        lines[#lines + 1] = setupHint(ledger)
        return table.concat(lines, "\n")
    end
    if not config.membershipPolicy then
        lines[#lines + 1] = "Rank sync needs the membership policy. The guild leader adopts it first."
    elseif next(roleRanks) == nil then
        lines[#lines + 1] = "Rank-to-role: not set. The guild leader chooses which exact ranks are Officers,"
        lines[#lines + 1] = "Loot Masters and Raid leaders. Nothing is guessed from rank names."
    else
        local parts, missing = {}, {}
        for _, role in ipairs(roleOrder) do
            local list = roleRanks[role]
            parts[#parts + 1] = roleNames[role] .. " = " .. (list and table.concat(list, ", ") or "not synced")
            if list and #ranks > 0 and not roster.issue then
                for _, rank in ipairs(list) do
                    if not seenRank[rank] then missing[#missing + 1] = "  Rank \"" .. rank .. "\" is not in this read." end
                end
            end
        end
        -- One line, so the whole mapping is visible above the tabs without scrolling.
        lines[#lines + 1] = "Rank-to-role (approved by the guild leader): " .. table.concat(parts, "; ")
        for _, line in ipairs(missing) do lines[#lines + 1] = line end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Roles now"
    lines[#lines + 1] = "  Guild leader: " .. tostring(config.leader)
    local synced = config.syncedRoles or {}
    for _, role in ipairs(roleOrder) do
        local line = "  " .. roleNames[role] .. ": " .. names(config[role]) .. " (by hand)"
        if synced[role] and #synced[role] > 0 then line = line .. "; " .. names(synced[role]) .. " (from rank)" end
        lines[#lines + 1] = line
    end
    if config.roleSyncIssue then lines[#lines + 1] = "  Sync paused: " .. config.roleSyncIssue end
    if config.membershipPolicy and next(roleRanks) ~= nil then
        local preview, why = addon.Rules.RoleSyncPreview(s, {
            ranks = (function()
                local result = {}
                for _, member in ipairs(members) do result[member.name] = member.rank end
                return result
            end)(),
            fresh = roster.fresh, issue = roster.issue
        })
        if not preview then
            lines[#lines + 1] = "  Next sync: no change (" .. tostring(why) .. ")."
        else
            local parts = {}
            for _, role in ipairs(roleOrder) do
                local delta = changes(synced[role], preview[role])
                if #delta > 0 then parts[#parts + 1] = roleNames[role] .. " " .. table.concat(delta, " ") end
            end
            lines[#lines + 1] = "  Next sync: " .. (#parts > 0 and table.concat(parts, "; ") or "no changes")
                .. ". It happens with the next recorded entry."
        end
    end
    local unregistered = RosterUI.Unregistered(ledger, roster)
    if #unregistered > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = "Not in the ledger (" .. #unregistered .. ")"
        lines[#lines + 1] = "  A Loot Master can add a player or add an alt. Everyone else stays off the DKP list."
        lines[#lines + 1] = "  Accounts, alts and specs are never guessed."
        for index, member in ipairs(unregistered) do
            if index > 25 then
                lines[#lines + 1] = "  ... and " .. (#unregistered - 25) .. " more; use the searchable list"
                break
            end
            lines[#lines + 1] = "  " .. member.name .. " (" .. tostring(member.rank) .. ")"
        end
    end
    return table.concat(lines, "\n")
end

function RosterUI.New(ledger, status, report, openForm, openHistory)
    local self = {}
    local panel, title, summaryScroll, summaryText, search, rankFilter, pageLabel
    local memberScroll, memberChild, detail, detailName, detailInfo
    local skipButton, playerButton, altButton, problemLine, summaryLabel, clearButton
    local specButton, accountInput, accountHint, setUpButton, syncButton, membersTab, rolesTab
    local addByNameButton, menuButton, reviewButton, singleAddButton, singleAltButton
    local roleView, roleSelect, roleSave, typeRanks, roleRows, roleChild, memberRows
    local proposalScroll, proposalContent, proposalText, checkerInput, reasonInput, confirmButton, backButton
    local summaryContent, reasonLabel, checkerLabel, hint, panelTitle, gateConfirm
    local view = "members"
    -- The guild list as last read, by character name, and whether that read is fresh and complete.
    local memberIndex, rosterUsable, proposalProblems = {}, false, 0
    local roster = {members = {}, ranks = {}, issue = "Roster has not been read"}
    local signature, selectedCharacter, rankFilterIndex, page = "", nil, 1, 1
    local decisions, roleDraft = {}, {}
    local memberMenu
    local currentRole, proposalContext, committing, refreshingAccount = roleOrder[1], nil, false, false
    local function setShown(widget, shown)
        if shown then widget:Show() else widget:Hide() end
    end
    local function safe(callback)
        local ok, reason = pcall(callback)
        if not ok then report("Roster ERROR: " .. tostring(reason)) end
    end
    -- Positive y is measured up from the parent's bottom edge; zero or negative y down from its top edge.
    local function place(widget, x, y)
        if y > 0 then widget:SetPoint("BOTTOMLEFT", x, y) else widget:SetPoint("TOPLEFT", x, y) end
    end
    local function label(parent, x, y, width, value, font)
        local text = parent:CreateFontString(nil, "OVERLAY", font or addon.Font("Highlight"))
        place(text, x, y); text:SetWidth(width); text:SetJustifyH("LEFT")
        if value then text:SetText(value) end
        return text
    end
    local function button(parent, text, x, y, width, height, callback)
        local result = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
        result:SetSize(width, height or 24); place(result, x, y); result:SetText(text)
        result:SetScript("OnClick", function() safe(callback) end)
        return result
    end
    local function edit(parent, x, y, width)
        local result = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
        result:SetSize(width, 24); place(result, x, y); result:SetAutoFocus(false)
        result:SetMaxLetters(240)
        result:SetScript("OnEscapePressed", function() result:ClearFocus() end)
        return result
    end
    -- The label always names the member's current choice; every member starts as Skip.
    local function actionText(decision)
        local action = decision and decision.action
        if action == "new" then return "Add as player" end
        if action == "alt" then return "Add as alt" end
        return "Skip"
    end
    local function getDecision(character)
        local decision = decisions[character]
        if not decision then decision = {action = "skip"}; decisions[character] = decision end
        return decision
    end
    -- Skip forgets the spec and account; switching between player and alt keeps the spec.
    local function setChoice(character, action)
        local decision = getDecision(character)
        if action == "skip" then
            decision.action, decision.account, decision.spec = "skip", nil, nil
        else
            decision.action = action
            if action == "new" then decision.account = nil end
        end
    end
    -- Everything that would stop this chosen member being recorded, as codes for problemFlag/problemHelp.
    -- `index` is the guild list by name; a member missing from an unreadable list is not called gone.
    local function choiceProblems(character, decision, index, isUsable)
        local found = {}
        local member = index[character]
        if not member then
            if isUsable then found[1] = "gone" end
            return found
        end
        local choices = RosterUI.Specs(member.class)
        if not choices then
            found[#found + 1] = "class"
        else
            local valid = false
            for _, value in ipairs(choices) do if value == decision.spec then valid = true; break end end
            if not valid then found[#found + 1] = "spec" end
        end
        local accounts = ledger and ledger.state.accounts or {}
        if decision.action == "new" then
            if accounts[character] then found[#found + 1] = "exists" end
        else
            local account = decision.account
            if type(account) ~= "string" or not account:find("%S") then
                found[#found + 1] = "account"
            elseif not accounts[account] or accounts[account].departed then
                found[#found + 1] = "unknown"
            end
        end
        return found
    end
    -- Counts over every chosen member, not only the visible page: what the summary and Review button show.
    local function tally()
        local result = {total = 0, players = 0, alts = 0, flagged = 0, needSpec = 0, needAccount = 0, other = 0}
        for character, decision in pairs(decisions) do
            if isChosen(decision) then
                result.total = result.total + 1
                if decision.action == "new" then result.players = result.players + 1
                else result.alts = result.alts + 1 end
                local found = choiceProblems(character, decision, memberIndex, rosterUsable)
                if #found > 0 then
                    result.flagged = result.flagged + 1
                    local spec, account, other = false, false, false
                    for _, code in ipairs(found) do
                        if code == "spec" then spec = true
                        elseif code == "account" or code == "unknown" then account = true
                        else other = true end
                    end
                    if spec then result.needSpec = result.needSpec + 1 end
                    if account then result.needAccount = result.needAccount + 1 end
                    if other then result.other = result.other + 1 end
                end
            end
        end
        return result
    end
    local function summaryLine(counts)
        if counts.total == 0 then return "Nothing chosen yet. Every member starts as Skip and is not added." end
        local parts = {}
        if counts.players > 0 then parts[#parts + 1] = counts.players .. " as player" end
        if counts.alts > 0 then parts[#parts + 1] = counts.alts .. " as alt" end
        local text = "Chosen: " .. table.concat(parts, ", ") .. "."
        local problems = {}
        if counts.needSpec > 0 then
            problems[#problems + 1] = counts.needSpec == 1 and "1 needs a spec" or (counts.needSpec .. " need a spec")
        end
        if counts.needAccount > 0 then
            problems[#problems + 1] = counts.needAccount == 1 and "1 needs an account ID"
                or (counts.needAccount .. " need an account ID")
        end
        if counts.other > 0 then
            problems[#problems + 1] = counts.other == 1 and "1 has another problem"
                or (counts.other .. " have other problems")
        end
        if #problems > 0 then text = text .. " " .. table.concat(problems, ", ") .. "." end
        text = text .. " Press Review " .. counts.total .. " to add to check them; nothing is written until you confirm."
        if counts.total > maxProposal then
            text = text .. " At most " .. maxProposal .. " can be reviewed at once; set some back to Skip."
        end
        return text
    end
    local function currentSelected()
        for _, member in ipairs(roster.members or {}) do
            if member.name == selectedCharacter then return member end
        end
    end
    local function filteredMembers()
        local query = search and search:GetText():lower() or ""
        local ranks = roster.ranks or {}
        local chosenRank = rankFilterIndex > 1 and ranks[rankFilterIndex - 1] and ranks[rankFilterIndex - 1].name or nil
        local result = {}
        for _, member in ipairs(roster.members or {}) do
            local searchable = (member.name .. " " .. tostring(member.rank) .. " " .. tostring(member.class or "")):lower()
            if (not chosenRank or member.rank == chosenRank) and (query == "" or searchable:find(query, 1, true)) then
                result[#result + 1] = member
            end
        end
        return result
    end
    local function editReason(role)
        if ledger and ledger.guildLock and not ledger.practice then return ledger.guildLock end
        if not status.canWrite then return "Recording is off on this PC." end
        if not hasRole(ledger,role) then
            return role=="leader" and "Only the guild leader changes rank roles."
                or "A Loot Master adds players or links alts."
        end
    end
    -- The one-sentence reason a chosen member can't be recorded yet, under the choice controls.
    local function paintProblem(member, decision)
        local text
        if isChosen(decision) and not (ledger and ledger.state.characters[member.name]) then
            local parts = {}
            for _, code in ipairs(choiceProblems(member.name, decision, memberIndex, rosterUsable)) do
                parts[#parts + 1] = problemHelp[code]
            end
            if #parts > 0 then text = table.concat(parts, " ") end
        end
        if text then problemLine:SetText("|cffff6060" .. text .. "|r"); problemLine:Show() else problemLine:Hide() end
    end
    local function refreshDetails()
        local member = currentSelected()
        local function hideChoice()
            skipButton:Hide(); playerButton:Hide(); altButton:Hide(); specButton:Hide()
            accountInput:Hide(); accountHint:Hide(); problemLine:Hide()
        end
        if not member then
            detailName:SetText("Select a guild member")
            detailInfo:SetText(editReason("lootmasters")
                or "Every member starts as Skip and is not added. Pick a member, then choose Add as player or Add as alt only after checking the exact person.")
            hideChoice(); menuButton:Hide()
            return
        end
        local decision = getDecision(member.name)
        local registered = ledger and ledger.state.characters[member.name]
        detailName:SetText(member.name)
        if registered then
            detailInfo:SetText("Guild rank: " .. tostring(member.rank) .. " | Class: " .. tostring(member.class or "unavailable")
                .. "\nIn ledger: account " .. tostring(registered)
                .. "\nAlready registered. Actions (or right-click the row) lists what you can do.")
            hideChoice(); menuButton:Show()
            return
        end
        menuButton:Hide()
        local reason=editReason("lootmasters")
        if reason then
            detailInfo:SetText("Guild rank: " .. tostring(member.rank) .. " | Class: " .. tostring(member.class or "unavailable")
                .. "\nNot on the DKP list. " .. reason)
            hideChoice()
            return
        end
        detailInfo:SetText("Guild rank: " .. tostring(member.rank) .. " | Class: " .. tostring(member.class or "unavailable")
            .. (decision.action == "new" and ("\nAdd as player: new account ID " .. member.name)
                or decision.action == "alt" and "\nAdd as alt: joins the exact existing account ID you enter below."
                or "\nSkip: not added. Choose Add as player or Add as alt. Nothing is guessed."))
        local action = decision.action or "skip"
        addon.MarkTab(skipButton, action == "skip")
        addon.MarkTab(playerButton, action == "new")
        addon.MarkTab(altButton, action == "alt")
        skipButton:Show(); playerButton:Show(); altButton:Show()
        if action == "skip" then
            specButton:Hide(); accountInput:Hide(); accountHint:Hide()
        else
            if RosterUI.Specs(member.class) then
                specButton:SetText(decision.spec and ("Spec: " .. decision.spec .. " (next)") or "Choose class spec")
            else
                specButton:SetText("Class specs unavailable")
            end
            specButton:Show()
            if action == "alt" then
                refreshingAccount = true
                accountInput:SetText(decision.account or "")
                refreshingAccount = false
                accountInput:Show(); accountHint:SetText("Type an existing account ID exactly."); accountHint:Show()
            else
                accountInput:Hide(); accountHint:Hide()
            end
        end
        paintProblem(member, decision)
    end
    local function setRoleDraft()
        roleDraft = {}
        local config = ledger and ledger.state.config
        for _, role in ipairs(roleOrder) do
            roleDraft[role] = {}
            for _, rank in ipairs(config and config.roleRanks and config.roleRanks[role] or {}) do
                roleDraft[role][rank] = true
            end
        end
    end
    -- Rank roles is one view of this window; People > Roles & teams opens it directly.
    local function openRoles()
        addon.Check(ledger and ledger.state.config,
            "The Guild Master must publish the guild setup before mapping ranks to roles.")
        addon.Check(ledger.state.config.membershipPolicy, "Adopt the membership policy before mapping ranks")
        setRoleDraft(); view = "roles"
    end
    local function updateBottom()
        local config = ledger and ledger.state.config
        local reviewing = view == "proposal"
        local _, canSetUp
        if not config and not reviewing and status.canWrite then _, canSetUp = setupHint(ledger) end
        setShown(setUpButton, canSetUp)
        local mapped = config and config.roleRanks and next(config.roleRanks) ~= nil
        setShown(syncButton, mapped and hasRole(ledger, "lootmasters") and not reviewing)
        -- Someone who isn't in the guild list (or not yet visible in it) is added by typing the name.
        local editable = not editReason("lootmasters")
        setShown(addByNameButton, view == "members" and config ~= nil and editable)
        local selected = currentSelected()
        local canManualAdd = selected and not (ledger and ledger.state.characters[selected.name])
            and editable and config ~= nil
        setShown(singleAddButton, canManualAdd == true and view == "members")
        setShown(singleAltButton, canManualAdd == true and view == "members")
        local counts = tally()
        local members = view == "members"
        reviewButton:SetText("Review " .. counts.total .. " to add")
        setShown(reviewButton, members and config ~= nil and editable and rosterUsable and counts.total > 0)
        addon.Gate(reviewButton, counts.total > maxProposal
            and ("Review at most " .. maxProposal .. " members at a time; set some back to Skip.") or nil)
        setShown(clearButton, members and counts.total > 0)
        summaryLabel:SetText(summaryLine(counts))
        setShown(summaryLabel, members)
    end
    local function renderMemberRows()
        local list = filteredMembers()
        local pages = math.max(1, math.ceil(#list / pageSize))
        page = math.max(1, math.min(page, pages))
        pageLabel:SetText(page .. "/" .. pages .. ", " .. #list .. " shown")
        memberChild:SetHeight(pageSize * 32)
        local readOnly = editReason("lootmasters")
        local dim = addon.FontObject("Disable")
        for i = 1, pageSize do
            local row = memberRows[i]
            local member = list[(page - 1) * pageSize + i]
            if member then
                row.member = member
                addon.SelectRow(row, member.name == selectedCharacter)
                row.name:SetText(member.name)
                addon.PaintName(row.name, member.name)
                row.rank:SetText(tostring(member.rank))
                row.class:SetText(tostring(member.class or "Class unavailable"))
                local registered = ledger and ledger.state.characters[member.name]
                local decision = decisions[member.name]
                local chosen = not registered and isChosen(decision)
                local flagged = chosen and #choiceProblems(member.name, decision, memberIndex, rosterUsable) > 0
                -- Registered members show a status; everyone else shows their current choice on one button.
                row.status:SetText(registered and "Registered" or "")
                row.action:SetText(actionText(decision))
                addon.MarkTab(row.action, chosen)
                row.action.dimmed = (not chosen) or nil
                if not chosen and dim and type(row.action.SetNormalFontObject) == "function" then
                    row.action:SetNormalFontObject(dim)
                end
                setShown(row.action, not registered and not readOnly)
                setShown(row.flag, flagged == true)
                addon.MarkRow(row, chosen and not flagged)
                row:Show()
            else
                row.member = nil; addon.SelectRow(row, false); addon.MarkRow(row, false)
                row.flag:Hide(); row:Hide()
            end
        end
    end
    -- Typing an account ID repaints the rows, flags and totals without rebuilding the box being typed in.
    local function lightUpdate()
        renderMemberRows()
        updateBottom()
        local member = currentSelected()
        if member then paintProblem(member, getDecision(member.name)) end
    end
    local function renderRoleRows()
        local ranks = roster.ranks or {}
        local roleReason=editReason("leader")
        local reason=roleReason or (not RosterUI.Usable(roster) and "Refresh the complete guild roster first, or use Type rank names" or nil)
        addon.Gate(typeRanks,roleReason)
        addon.Gate(roleSave,reason)
        local membersOf = {}
        for _, entry in ipairs(RosterUI.RankMembers(roster)) do membersOf[entry.name] = entry.members end
        roleChild:SetHeight(math.max(300, #ranks * 34))
        roleSelect:SetText("Role: " .. roleNames[currentRole])
        for index = 1, 20 do
            local row = roleRows[index]
            local rank = ranks[index]
            if rank then
                local members = membersOf[rank.name] or {}
                row.rankName:SetText(rank.name .. " (" .. #members .. ")"
                    .. (#members > 0 and (": " .. RosterUI.ShortNames(members, 4)) or ""))
                local chosen = roleDraft[currentRole] and roleDraft[currentRole][rank.name] == true
                row.toggle:SetText(chosen and "Mapped" or "Not mapped")
                addon.MarkTab(row.toggle, chosen)
                addon.Gate(row.toggle,reason)
                row.rank = rank.name
                row:Show()
            else
                row.rank = nil; row:Hide()
            end
        end
    end
    panelTitle = function(value)
        title:SetText((ledger and ledger.practice and "TEST MODE | " or "") .. value)
    end
    -- The chosen members as review lines, in name order, with a red flag on each one that can't be recorded yet.
    local function renderProposal()
        local rows = {}
        for character, decision in pairs(decisions) do
            if isChosen(decision) then rows[#rows + 1] = {character = character, decision = decision} end
        end
        table.sort(rows, function(a, b) return a.character < b.character end)
        local players, alts, problems, fixes = {}, {}, 0, {}
        for _, entry in ipairs(rows) do
            local decision = entry.decision
            local member = memberIndex[entry.character]
            local text = "  " .. entry.character .. " - " .. (decision.spec or "(no spec)")
                .. " - rank " .. tostring(member and member.rank or "unreadable")
                .. " - " .. tostring(member and member.class or "class unreadable")
            if decision.action == "alt" and type(decision.account) == "string" and decision.account:find("%S") then
                text = text .. " - joins account " .. decision.account
            end
            local found = choiceProblems(entry.character, decision, memberIndex, rosterUsable)
            if #found > 0 then
                problems = problems + 1
                local flags, needs, seen = {}, {}, {}
                for _, code in ipairs(found) do
                    flags[#flags + 1] = problemFlag[code]
                    if not seen[problemNeeds[code]] then
                        seen[problemNeeds[code]] = true
                        needs[#needs + 1] = problemNeeds[code]
                    end
                end
                text = text .. "   |cffff6060" .. table.concat(flags, ", ") .. "|r"
                fixes[#fixes + 1] = entry.character .. " (" .. table.concat(needs, ", ") .. ")"
            end
            local list = decision.action == "new" and players or alts
            list[#list + 1] = text
        end
        local counts = {}
        if #players > 0 then counts[#counts + 1] = #players .. " as player" end
        if #alts > 0 then counts[#counts + 1] = #alts .. " as alt" end
        local lines = {"Review " .. #rows .. " to add: " .. table.concat(counts, ", ")
            .. ". Nothing is written until you confirm."}
        if problems > 0 then
            lines[#lines + 1] = "|cffff6060" .. problems .. (problems == 1 and " member needs" or " members need")
                .. " attention before you can confirm. Press Back, finish them, then review again.|r"
            -- The long list below is scrolled, so the members to fix are named here where they can't be missed.
            local shown = {}
            for index = 1, math.min(#fixes, maxFixList) do shown[index] = fixes[index] end
            local more = #fixes > maxFixList and (" and " .. (#fixes - maxFixList) .. " more") or ""
            lines[#lines + 1] = "|cffff6060Fix first: " .. table.concat(shown, ", ") .. more .. "|r"
        end
        local height = #rows + 1 + (problems > 0 and 2 or 0) + (#players > 0 and 2 or 0) + (#alts > 0 and 2 or 0)
        if height > reviewLines then
            lines[#lines + 1] = "Scroll down to read every line."
        end
        if #players > 0 then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "ADD AS PLAYER (" .. #players .. ")"
            for _, text in ipairs(players) do lines[#lines + 1] = text end
        end
        if #alts > 0 then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "ADD AS ALT (" .. #alts .. ")"
            for _, text in ipairs(alts) do lines[#lines + 1] = text end
        end
        proposalProblems = problems
        proposalText:SetText(table.concat(lines, "\n"))
        proposalContent:SetHeight(addon.Overview.TextHeight(proposalText:GetText(), 85, 20, 320))
    end
    gateConfirm = function()
        if not confirmButton then return end
        local reason
        if not (proposalContext and ledger and proposalContext.revision == ledger.contextRevision
            and proposalContext.events == #ledger.database.events) then
            reason = "The roster or ledger changed. Press Back and review again."
        elseif proposalProblems > 0 then
            reason = proposalProblems .. (proposalProblems == 1 and " member still needs" or " members still need")
                .. " attention (a spec, an account ID or the guild list). Press Back and finish them."
        elseif not reasonInput:GetText():find("%S") then
            reason = "Type a review note before confirming."
        elseif ledger and addon.Policy.Active(ledger.state) and not checkerInput:GetText():find("%S") then
            reason = "Type the independent second officer before confirming."
        end
        addon.Gate(confirmButton, reason)
    end
    local function showProposal()
        local counts = tally()
        addon.Check(counts.total > 0, "Choose Add as player or Add as alt for at least one member; Skip is the default")
        addon.Check(counts.total <= maxProposal, "Review at most " .. maxProposal .. " members at a time")
        proposalContext = {revision = ledger.contextRevision, events = #ledger.database.events, signature = signature}
        checkerInput:SetText("")
        reasonInput:SetText("")
        view = "proposal"
        self:Refresh()
        proposalScroll:SetVerticalScroll(0)
    end
    local function writeProposal()
        addon.Check(ledger and status.canWrite, "Writes are disabled; check Diagnostics")
        addon.Check(proposalContext and proposalContext.revision == ledger.contextRevision
            and proposalContext.events == #ledger.database.events,
            "Ledger changed while reviewing; reopen the roster proposal")
        local current = RosterUI.Read(ledger)
        addon.Check(RosterUI.Usable(current), "Roster read is incomplete or stale; no members were added")
        addon.Check(RosterUI.Signature(current) == proposalContext.signature,
            "Guild roster changed during review; refresh and review the proposal again")
        -- The review already flags these; this stops a direct click before anything is built or written.
        local index, flagged = {}, 0
        for _, member in ipairs(current.members) do index[member.name] = member end
        for character, decision in pairs(decisions) do
            if isChosen(decision) and #choiceProblems(character, decision, index, true) > 0 then flagged = flagged + 1 end
        end
        addon.Check(flagged == 0, flagged .. (flagged == 1 and " member still needs" or " members still need")
            .. " attention (a spec, an account ID or the guild list); press Back and finish them. Nothing was written.")
        local checker = checkerInput:GetText():match("^%s*(.-)%s*$")
        local reason = reasonInput:GetText():match("^%s*(.-)%s*$")
        local proposal = RosterUI.BuildProposal(ledger, current, decisions, checker, reason)
        local batchTime = ledger.clock()
        local _, snapshot = RosterUI.Preflight(ledger, proposal, current, batchTime)
        local oldProvider, oldClock = ledger.rankProvider, ledger.clock
        local firstEvent = #ledger.database.events
        committing = true
        local ok, failure = pcall(function()
            ledger.rankProvider = function() return addon.Copy(snapshot) end
            ledger.clock = function() return batchTime end
            for _, entry in ipairs(proposal) do ledger:Execute("rosteradd", entry) end
        end)
        ledger.rankProvider, ledger.clock = oldProvider, oldClock
        committing = false
        if not ok then
            local written = #ledger.database.events - firstEvent
            -- Entries are recorded in name order; forget exactly those so a retry can't add them twice.
            for i = 1, math.min(written, #proposal) do decisions[proposal[i].character] = nil end
            proposalContext = nil
            view = "members"
            self:Refresh()
            error("Roster batch stopped after " .. written .. " entries. Recorded entries can't be undone; check them before you try again. " .. tostring(failure), 0)
        end
        for character, decision in pairs(decisions) do
            if isChosen(decision) then decisions[character] = nil end
        end
        proposalContext = nil
        view = "members"
        proposalText:SetText("")
        report("Recorded " .. #proposal .. " roster member event(s). No balance or loot record was created.")
        self:Refresh()
    end
    function self:Refresh()
        if not panel then return end
        if memberMenu then memberMenu:Hide() end
        addon.LearnClasses(ledger)
        local ok, current = pcall(RosterUI.Read, ledger)
        if not ok or type(current) ~= "table" then
            current = {members = {}, ranks = {}, issue = tostring(current)}
        end
        local nextSignature = RosterUI.Signature(current)
        if signature ~= "" and nextSignature ~= signature then proposalContext = nil end
        signature, roster = nextSignature, current
        rosterUsable = RosterUI.Usable(roster)
        memberIndex = {}
        for _, member in ipairs(roster.members or {}) do
            if type(member.name) == "string" then memberIndex[member.name] = member end
        end
        -- Choices for members who are now registered (or, on a complete read, gone from the guild list) can't be recorded.
        local dropped = 0
        for character, decision in pairs(decisions) do
            if (ledger and ledger.state.characters[character]) or (rosterUsable and not memberIndex[character]) then
                if isChosen(decision) then dropped = dropped + 1 end
                decisions[character] = nil
            end
        end
        if dropped > 0 then
            report("Removed " .. dropped .. " chosen member(s) who are now registered or no longer in the guild list.")
        end
        if view == "proposal" and tally().total == 0 then view = "members"; proposalContext = nil end
        if not selectedCharacter then
            local unregistered = RosterUI.Unregistered(ledger, roster)
            if unregistered[1] then selectedCharacter = unregistered[1].name end
        end
        summaryText:SetText(RosterUI.Report(ledger, roster))
        summaryContent:SetHeight(addon.Overview.TextHeight(summaryText:GetText(), 85, 20, 84))
        panelTitle(view == "proposal" and "Review roster additions" or "Guild roster")
        local usable = rosterUsable
        local config = ledger and ledger.state.config
        addon.MarkTab(membersTab, view == "members")
        addon.MarkTab(rolesTab, view == "roles", not (config and config.membershipPolicy)
            and "Create the guild ledger first" or nil)
        if view == "members" then
            summaryScroll:Show(); memberScroll:Show(); detail:Show()
            roleView:Hide(); proposalScroll:Hide(); checkerInput:Hide(); reasonInput:Hide()
            checkerLabel:Hide(); reasonLabel:Hide()
            confirmButton:Hide(); backButton:Hide()
            search:Show(); rankFilter:Show(); pageLabel:Show()
            renderMemberRows()
            refreshDetails()
            updateBottom()
            hint:SetText((not ledger or not ledger.state.config)
                and setupHint(ledger)
                or editReason("lootmasters") and ("Read-only. "..editReason("lootmasters"))
                or "Click a row's button to choose Add as player or Add as alt. Skipped members are not added.")
        elseif view == "roles" then
            summaryScroll:Show(); memberScroll:Hide(); detail:Hide()
            roleView:Show(); proposalScroll:Hide(); checkerInput:Hide(); reasonInput:Hide()
            checkerLabel:Hide(); reasonLabel:Hide()
            confirmButton:Hide(); backButton:Hide()
            search:Hide(); rankFilter:Hide(); pageLabel:Hide()
            renderRoleRows()
            updateBottom()
            hint:SetText(editReason("leader") or usable and "Pick the ranks for one role, then save that role (the guild leader confirms it)."
                or "The guild roster isn't fresh and complete, so ranks can't be ticked here. Use Type rank names instead.")
        else
            summaryScroll:Hide(); memberScroll:Hide(); detail:Hide(); roleView:Hide()
            renderProposal()
            proposalScroll:Show(); checkerInput:Show(); reasonInput:Show()
            reasonLabel:Show()
            confirmButton:Show(); backButton:Show()
            search:Hide(); rankFilter:Hide(); pageLabel:Hide()
            local active = ledger and addon.Policy.Active(ledger.state)
            setShown(checkerInput, active == true)
            setShown(checkerLabel, active == true)
            hint:SetText(proposalProblems > 0
                and "Some members still need attention. Press Back, finish them, then review again."
                or active and "Enter an independent registered officer and a short review note, then confirm."
                or "Check each line, type a short review note, then confirm. Members left as Skip are not added.")
            updateBottom()
            gateConfirm()
        end
    end
    local function createShell()
        panel = CreateFrame("Frame", "CappedDKPRoster", UIParent, "BackdropTemplate")
        panel:SetSize(1000, 720); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
        panel:SetMovable(true); panel:EnableMouse(true)
        panel:RegisterForDrag("LeftButton"); panel:SetScript("OnDragStart", panel.StartMoving)
        panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
        panel:SetBackdrop({bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border", tile = true, tileSize = 32, edgeSize = 32})
        addon.MajorWindow(panel)
        addon.Preferences.Attach(panel,"roster",1000,720,report)
        memberMenu=addon.MemberMenu.New(panel,ledger,status,report,openForm,openHistory,function(character)
            selectedCharacter=character; self:Refresh()
        end)
        if type(UISpecialFrames) == "table" then UISpecialFrames[#UISpecialFrames + 1] = "CappedDKPRoster" end
        local close = CreateFrame("Button", nil, panel, "UIPanelCloseButton"); close:SetPoint("TOPRIGHT", -5, -5)
        title = label(panel, 25, -25, 800, "Guild roster", addon.Font("Normal"))
        summaryScroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
        -- Ends well above the tab row; 84 px holds whole lines at both 12 and 14 px line heights.
        summaryScroll:SetPoint("TOPLEFT", 25, -55); summaryScroll:SetSize(950, 84)
        summaryContent = CreateFrame("EditBox", nil, summaryScroll)
        summaryContent:SetMultiLine(true); summaryContent:SetAutoFocus(false)
        summaryContent:SetSize(920, 84); summaryContent:SetFontObject(addon.FontObject("Highlight"))
        summaryText = label(summaryContent, 0, 0, 920, "", addon.Font("Highlight"))
        summaryText:SetJustifyV("TOP")
        summaryScroll:SetScrollChild(summaryContent)
    end
    local function createMemberControls()
        membersTab = button(panel, "Guild members", 25, -162, 125, 24, function() view = "members"; self:Refresh() end)
        rolesTab = button(panel, "Rank roles", 160, -162, 110, 24, function() openRoles(); self:Refresh() end)
        search = edit(panel, 285, -162, 250)
        search:SetScript("OnTextChanged", function()
            page = 1
            if view == "members" then self:Refresh() end
        end)
        rankFilter = button(panel, "All ranks", 545, -162, 145, 24, function()
            rankFilterIndex = rankFilterIndex + 1
            if rankFilterIndex > #(roster.ranks or {}) + 1 then rankFilterIndex = 1 end
            local selected = rankFilterIndex > 1 and roster.ranks[rankFilterIndex - 1]
            rankFilter:SetText(selected and selected.name or "All ranks")
            page = 1; self:Refresh()
        end)
        button(panel, "Previous", 710, -162, 80, 24, function() page = math.max(1, page - 1); self:Refresh() end)
        button(panel, "Next", 795, -162, 70, 24, function() page = page + 1; self:Refresh() end)
        pageLabel = label(panel, 875, -167, 100, "", addon.Font("Highlight")); pageLabel:SetWordWrap(false)
        memberScroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
        memberScroll:SetPoint("TOPLEFT", 25, -197); memberScroll:SetSize(565, 363)
        memberChild = CreateFrame("Frame", nil, memberScroll); memberChild:SetSize(545, 330)
        memberScroll:SetScrollChild(memberChild)
        memberRows = {}
        for i = 1, pageSize do
            local row = CreateFrame("Button", nil, memberChild); row:SetSize(540, 32)
            row:SetPoint("TOPLEFT", 0, -(i - 1) * 32)
            addon.StyleRow(row, i)
            row:RegisterForClicks("LeftButtonUp","RightButtonUp")
            row:SetScript("OnClick",function(_,mouseButton) safe(function()
                if not row.member then return end
                selectedCharacter=row.member.name; self:Refresh()
                if mouseButton=="RightButton" then memberMenu:Show(row,selectedCharacter) end
            end) end)
            row.name = label(row, addon.TICK_INSET, -8, 170, ""); row.name:SetWordWrap(false)
            row.rank = label(row, 198, -8, 100, ""); row.rank:SetWordWrap(false)
            row.class = label(row, 300, -8, 92, ""); row.class:SetWordWrap(false)
            -- Registered members show a status here; everyone else shows their current choice on this button.
            row.status = label(row, 398, -8, 140, ""); row.status:SetWordWrap(false)
            row.action = button(row, "Skip", 398, -3, 140, 23, function()
                if not row.member or ledger.state.characters[row.member.name] then return end
                local current = getDecision(row.member.name).action
                setChoice(row.member.name, current == "new" and "alt" or current == "alt" and "skip" or "new")
                selectedCharacter = row.member.name
                self:Refresh()
            end)
            -- A chosen row that can't be recorded yet is tinted red; the member pane says why.
            row.flag = row:CreateTexture(nil, "BORDER", nil, 3)
            row.flag:SetAllPoints(row)
            row.flag:SetColorTexture(0.9, 0.2, 0.2, 0.2)
            row.flag:Hide()
            memberRows[i] = row
        end
        detail = CreateFrame("Frame", nil, panel); detail:SetSize(350, 363); detail:SetPoint("TOPLEFT", 610, -197)
        detailName = label(detail, 0, 0, 340, "", addon.Font("Normal"))
        detailInfo = label(detail, 0, -30, 340, "", addon.Font("Highlight"))
        detailInfo:SetJustifyV("TOP")
        -- One button per choice; the selected one is highlighted, so the row of buttons shows the state.
        local function choose(action)
            local member = currentSelected(); addon.Check(member, "Select a guild member first")
            addon.Check(not (ledger and ledger.state.characters[member.name]), "Already registered")
            setChoice(member.name, action)
            self:Refresh()
        end
        skipButton = button(detail, "Skip", 0, -122, 70, 24, function() choose("skip") end)
        playerButton = button(detail, "Add as player", 75, -122, 120, 24, function() choose("new") end)
        altButton = button(detail, "Add as alt", 200, -122, 105, 24, function() choose("alt") end)
        -- Registered members get the same role-aware Actions as People; it replaces the add buttons.
        menuButton = button(detail, "Actions", 0, -122, 100, 24, function()
            local member = currentSelected(); addon.Check(member, "Select a guild member first")
            memberMenu:Show(menuButton, member.name)
        end)
        specButton = button(detail, "Choose class spec", 0, -157, 180, 24, function()
            local member = currentSelected(); addon.Check(member, "Select a guild member first")
            local choices = RosterUI.Specs(member.class)
            addon.Check(choices, "Class is unavailable or unrecognized; do not guess a spec")
            local decision = getDecision(member.name)
            local index = 0
            for i, value in ipairs(choices) do if value == decision.spec then index = i; break end end
            decision.spec = choices[index % #choices + 1]
            self:Refresh()
        end)
        accountHint = label(detail, 0, -192, 340, "Type an existing account ID exactly.")
        accountInput = edit(detail, 0, -214, 320)
        accountInput:SetScript("OnTextChanged", function()
            if view == "members" and not refreshingAccount then
                local member = currentSelected()
                if member then
                    getDecision(member.name).account = accountInput:GetText()
                    safe(lightUpdate)
                end
            end
        end)
        problemLine = label(detail, 0, -245, 340, "")
        problemLine:SetJustifyV("TOP")
    end
    local function createRoleControls()
        roleView = CreateFrame("Frame", nil, panel); roleView:SetSize(950, 363); roleView:SetPoint("TOPLEFT", 25, -197)
        roleSelect = button(roleView, "Role: Officers", 0, 0, 210, 24, function()
            local current = 1
            for i, value in ipairs(roleOrder) do if value == currentRole then current = i; break end end
            currentRole = roleOrder[current % #roleOrder + 1]
            self:Refresh()
        end)
        local roleScroll = CreateFrame("ScrollFrame", nil, roleView, "UIPanelScrollFrameTemplate")
        roleScroll:SetPoint("TOPLEFT", 0, -35); roleScroll:SetSize(920, 320)
        roleChild = CreateFrame("Frame", nil, roleScroll); roleChild:SetSize(900, 300)
        roleScroll:SetScrollChild(roleChild)
        roleRows = {}
        for i = 1, 20 do
            local row = CreateFrame("Frame", nil, roleChild); row:SetSize(880, 32)
            row:SetPoint("TOPLEFT", 0, -(i - 1) * 32)
            row.rankName = label(row, 0, -7, 440, "")
            row.rankName:SetWordWrap(false)
            row.toggle = button(row, "Not mapped", 450, -2, 120, 23, function()
                addon.Check(RosterUI.Usable(roster), "Refresh the complete guild roster before mapping ranks")
                addon.Check(row.rank, "No guild rank on this row")
                roleDraft[currentRole][row.rank] = not roleDraft[currentRole][row.rank] or nil
                self:Refresh()
            end)
            roleRows[i] = row
        end
    end
    local function createProposalControls()
        proposalScroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
        proposalScroll:SetPoint("TOPLEFT", 25, -197); proposalScroll:SetSize(950, 363)
        proposalContent = CreateFrame("EditBox", nil, proposalScroll)
        proposalContent:SetMultiLine(true); proposalContent:SetAutoFocus(false)
        proposalContent:SetSize(920, 320); proposalContent:SetFontObject(addon.FontObject("Highlight"))
        proposalText = label(proposalContent, 0, 0, 920, "", addon.Font("Highlight"))
        proposalText:SetJustifyV("TOP")
        proposalScroll:SetScrollChild(proposalContent)
        checkerLabel = label(panel, 25, 145, 300, "Independent second officer")
        checkerInput = edit(panel, 25, 120, 300)
        reasonLabel = label(panel, 350, 145, 600, "Review note")
        reasonInput = edit(panel, 350, 120, 600)
        hint = label(panel, 25, 90, 950, "", addon.Font("Highlight"))
        -- Running total of the choices made so far (members view only).
        summaryLabel = label(panel, 25, 112, 950, "", addon.Font("Highlight"))
    end
    local function createActions()
        setUpButton = button(panel, "Set up guild", 25, 25, 120, 25, function() openForm("setup") end)
        addByNameButton = button(panel, "Add by name", 155, 25, 140, 25, function() openForm("account") end)
        syncButton = button(panel, "Sync roles now", 305, 25, 130, 25, function() openForm("guildrefresh") end)
        reviewButton = button(panel, "Review 0 to add", 585, 25, 155, 25, showProposal)
        clearButton = button(panel, "Clear choices", 750, 25, 120, 25, function()
            decisions = {}
            self:Refresh()
        end)
        clearButton:Hide()
        -- Single adds sit in the member pane, next to the person they record.
        singleAddButton = button(detail, "Add player now", 0, -300, 150, 25, function()
            local member = currentSelected(); addon.Check(member, "Select a guild member first")
            openForm("account", {nil, member.name})
        end)
        singleAltButton = button(detail, "Add alt now", 160, -300, 150, 25, function()
            local member = currentSelected(); addon.Check(member, "Select a guild member first")
            openForm("alt", {nil, member.name})
        end)
        -- Fallback when the roster read is stale or incomplete: the same leader-confirmed form, typed by hand.
        typeRanks=button(roleView, "Type rank names", 540, 0, 150, 24, function()
            addon.Check(hasRole(ledger, "leader"), "Required role: leader")
            openForm("rolemap", {currentRole})
        end)
        roleSave = button(roleView, "Save this role", 700, 0, 150, 24, function()
            addon.Check(RosterUI.Usable(roster), "Refresh the complete guild roster before mapping ranks")
            addon.Check(hasRole(ledger, "leader"), "Required role: leader")
            local selected = {}
            for _, rank in ipairs(roster.ranks or {}) do
                if roleDraft[currentRole] and roleDraft[currentRole][rank.name] then selected[#selected + 1] = rank.name end
            end
            openForm("rolemap", {currentRole, #selected > 0 and table.concat(selected, ",") or "-",
                "Leader reviewed these exact guild ranks"})
        end)
        backButton = button(panel, "Back", 25, 25, 100, 25, function()
            view = "members"; proposalContext = nil; proposalText:SetText("")
            self:Refresh()
        end)
        confirmButton = button(panel, "Confirm additions", 140, 25, 180, 25, function() safe(writeProposal) end)
        -- The Confirm button's reason follows what is typed in the review fields.
        local function typed() if view == "proposal" then gateConfirm() end end
        reasonInput:SetScript("OnTextChanged", typed)
        checkerInput:SetScript("OnTextChanged", typed)
        checkerLabel:Hide(); checkerInput:Hide(); reasonLabel:Hide(); reasonInput:Hide()
    end
    local function subscribeUpdates()
        if ledger and ledger.dispatcher then
            ledger.dispatcher:Subscribe(function()
                if panel:IsShown() and not committing then safe(function() self:Refresh() end) end
            end)
        end
        addon.Client.OnRosterUpdate(function()
            if panel:IsShown() and not committing then safe(function() self:Refresh() end) end
        end)
    end
    -- page: "roles" opens Rank roles, "members" the guild list; nil keeps the current view.
    function self:Show(page)
        if not panel then
            createShell()
            createMemberControls()
            createRoleControls()
            createProposalControls()
            createActions()
            subscribeUpdates()
        end
        if page == "roles" then openRoles()
        elseif page == "members" then view = "members"; proposalContext = nil
        elseif page ~= nil then error("Unknown guild roster page") end
        self:Refresh()
        addon.FocusWindow(panel)
    end
    function self:ResetContext()
        if panel then panel:Hide() end
        proposalContext = nil
    end
    return self
end

addon.RosterUI = RosterUI
