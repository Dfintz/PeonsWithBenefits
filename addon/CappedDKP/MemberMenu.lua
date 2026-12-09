-- SPDX-License-Identifier: Apache-2.0
-- Original role-aware shortcuts; all mutations still go through reviewed journal forms.
local _,addon=...
local Menu={}
local serial=0
-- Set after the game's right-click menu fails once; this session then keeps the addon's own menu.
local nativeBroken=false
local function nativeAvailable()
    return not nativeBroken and type(MenuUtil)=="table" and type(MenuUtil.CreateContextMenu)=="function"
end
function Menu.NativeState()
    if nativeBroken then return "addon (the game menu failed)" end
    return nativeAvailable() and "game" or "addon"
end
local entries={
    {label="View details",action="details"},
    {label="View history",action="history",registered=true,overview=true},
    {label="Add as player",command="account",role="lootmasters",registered=false},
    {label="Add as alt",command="alt",role="lootmasters",registered=false},
    {label="Make main",command="membership",role="lootmasters",registered=true,membership=true},
    {label="Change spec",command="spec",role="lootmasters",registered=true},
    {label="Edit Discord ID",command="discord",role="lootmasters",registered=true},
    {label="Adjust DKP",command="adjust",role="lootmasters",registered=true},
    {label="Verify guild rank",command="verifyrank",role="officers",registered=true,confirmed=true},
    {label="Settle pending DKP",command="settlecredit",role="officers",registered=true,confirmed=true},
    {label="Set category",command="category",either={"leader","officers"},registered=true},
    {label="Link another character",command="alt",role="lootmasters",registered=true},
    {label="Add to team",command="teammember",either={"leader","officers"},registered=true,teams=true},
    {label="Remove from team",command="teammember",either={"leader","officers"},registered=true,onTeam=true}
}
-- Guild-wide People administration: roles, rank mapping and teams. Each opens its reviewed form or the roster.
local adminEntries={
    {label="Rank roles",page="roles",role="leader",membership=true},
    {label="Roles by hand",command="roles",role="leader"},
    {label="Rank: Full/Trial",command="rankmap",either={"leader","officers"},membership=true},
    {label="Sync roles now",command="guildrefresh",role="lootmasters",membership=true},
    {label="Create or edit team",command="team",role="leader"},
    {label="Retire team",command="teamretire",role="leader",teams=true}
}
local function allowed(entry,ledger,status)
    if not ledger then return false end
    if (entry.command or entry.page) and not status.canWrite then return false end
    if not ledger.state.config and (entry.page or entry.either or entry.membership) then return false end
    if entry.role and not pcall(addon.Rules.RequireRole,ledger.state,ledger.actor,entry.role) then return false end
    if entry.either then
        local held=false
        for _,name in ipairs(entry.either) do
            if pcall(addon.Rules.RequireRole,ledger.state,ledger.actor,name) then held=true; break end
        end
        if not held then return false end
    end
    if entry.teams and not addon.Teams.Any(ledger.state) then return false end
    if entry.overview and not pcall(addon.Rules.RequireOverview,ledger.state,ledger.actor) then return false end
    if entry.confirmed and not addon.Policy.Active(ledger.state) then return false end
    if entry.membership and not (ledger.state.config and ledger.state.config.membershipPolicy) then return false end
    return true
end
local function adminItems(ledger,status,openForm,run)
    local list={}
    for _,entry in ipairs(adminEntries) do
        if allowed(entry,ledger,status) and ((entry.command and openForm) or (entry.page and run)) then
            list[#list+1]=entry
        end
    end
    return list
end
-- True when this character may change guild-wide roles, rank mapping or teams from People.
function Menu.HasAdmin(ledger,status)
    return #adminItems(ledger,status,true,true)>0
end
function Menu.New(parent,ledger,status,report,openForm,openHistory,showDetails,run)
    local self={}
    serial=serial+1
    local name="CappedDKPMemberMenu"..serial
    local panel=CreateFrame("Frame",name,parent,"BackdropTemplate")
    if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]=name end
    panel:Hide(); panel:SetWidth(240); panel:EnableMouse(true); panel:SetClampedToScreen(true)
    panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile="Interface\\Tooltips\\UI-Tooltip-Border",edgeSize=16,insets={left=4,right=4,top=4,bottom=4}})
    addon.SolidWindow(panel,"FULLSCREEN_DIALOG")
    local title=panel:CreateFontString(nil,"OVERLAY",addon.Font("Normal"))
    title:SetPoint("TOPLEFT",12,-12); title:SetWidth(216); title:SetJustifyH("LEFT")
    title:SetMaxLines(1)
    local buttons={}
    local native={}
    local function safe(callback)
        local ok,why=pcall(callback)
        if not ok then report("Member menu ERROR: "..tostring(why)) end
    end
    -- Only a menu whose release was observed is closed here: the game reuses menu frames, so an
    -- untracked handle could belong to someone else's menu by now.
    local function closeNative()
        local menu=native.menu
        native.menu,native.token=nil,nil
        if menu and type(menu.Close)=="function" then pcall(menu.Close,menu) end
    end
    local function openNative(owner,character,items)
        local token={}
        native.token=token
        local tracked,built,why=false,false,nil
        local ok,result=pcall(MenuUtil.CreateContextMenu,owner,function(_,root)
            -- The game swallows generator errors and may still open what was built, so record them.
            local fine,reason=pcall(function()
                root:CreateTitle((character:gsub("|","||")))
                if type(root.AddMenuReleasedCallback)=="function" then
                    root:AddMenuReleasedCallback(function()
                        if native.token==token then native.menu,native.token=nil,nil end
                    end)
                    tracked=true
                end
                for _,item in ipairs(items) do
                    root:CreateButton(item.label,function()
                        safe(function()
                            addon.Check(parent:IsShown() and native.token==token,"Member menu is closed")
                            item.run()
                        end)
                    end)
                end
            end)
            built,why=fine,reason
        end)
        if ok and built and result then
            if native.token==token then native.menu=tracked and result or nil end
            return true
        end
        if native.token==token then native.token=nil end
        if ok and result and type(result.Close)=="function" then pcall(result.Close,result) end
        if not ok or not built then
            nativeBroken=true
            addon.NoteIssue("nativeMenu","The game's right-click menu failed, so PwB Loot uses its own menu: "
                ..tostring(ok and why or result))
        end
        return false
    end
    function self:Hide() panel:Hide(); closeNative() end
    -- The game's own menu when it works, otherwise the addon's button panel; both run the same items.
    local function present(anchor,heading,items)
        if nativeAvailable() then
            panel:Hide()
            if openNative(anchor or parent,heading,items) then return end
        end
        for used,item in ipairs(items) do
            local button=buttons[used]
            if not button then
                button=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
                button:SetSize(216,24); button:SetPoint("TOPLEFT",12,-36-(used-1)*28)
                button:SetScript("OnClick",function()
                    if not button.action then return end
                    safe(function()
                        addon.Check(parent:IsShown() and panel:IsShown(),"Member menu is closed")
                        button.action()
                    end)
                end)
                buttons[used]=button
            end
            button:SetText(item.label)
            button.action=item.run
            button:Show()
        end
        title:SetText(heading:gsub("|","||"))
        panel:SetHeight(#items*28+46)
        panel:ClearAllPoints(); panel:SetPoint("TOPLEFT",anchor or parent,"BOTTOMLEFT",0,0)
        panel:Show(); panel:Raise()
    end
    local function reset()
        closeNative()
        for _,button in ipairs(buttons) do button:Hide(); button.action=nil end
    end
    function self:Show(anchor,character)
        addon.Check(ledger and type(character)=="string","Select a member first")
        reset()
        local account=ledger.state.characters[character]
        local revision,database,actor=ledger.contextRevision,ledger.database,ledger.actor
        local count=#database.events
        local function guard(entry)
            addon.Check(ledger.contextRevision==revision and ledger.database==database and ledger.actor==actor
                and #database.events==count and ledger.state.characters[character]==account,
                "Member context changed; reopen the menu")
            addon.Check(allowed(entry,ledger,status),"Action no longer permitted; reopen the menu")
        end
        local teams=account and addon.Teams.OfAccount(ledger.state,account) or {}
        local items={}
        for _,entry in ipairs(entries) do
            if allowed(entry,ledger,status)
                and (entry.registered==nil or entry.registered==(account~=nil))
                and (not entry.onTeam or #teams>0)
                and (entry.action~="history" or openHistory)
                and (not entry.command or openForm) then
                local action=entry
                items[#items+1]={label=action.label,run=function()
                    guard(action)
                    panel:Hide()
                    if action.action=="details" then showDetails(character)
                    elseif action.action=="history" then openHistory(account)
                    else
                        local prefill
                        if action.command=="alt" and account then prefill={character}
                        elseif action.command=="account" or action.command=="alt" then prefill={nil,character}
                        elseif action.command=="membership" then prefill={character,character}
                        elseif action.onTeam then prefill={#teams==1 and teams[1] or nil,character,"remove"}
                        elseif action.command=="teammember" then prefill={nil,character,"add"}
                        else prefill={character} end
                        openForm(action.command,prefill,function() guard(action) end)
                    end
                end}
            end
        end
        present(anchor,character,items)
    end
    -- Guild-wide roles, rank mapping and teams, offered from People instead of a separate settings page.
    function self:ShowAdmin(anchor)
        addon.Check(ledger,"Records unavailable")
        reset()
        local revision,database,actor=ledger.contextRevision,ledger.database,ledger.actor
        local count=#database.events
        local function guard(entry)
            addon.Check(ledger.contextRevision==revision and ledger.database==database and ledger.actor==actor
                and #database.events==count,"Records changed; reopen Roles & teams")
            addon.Check(allowed(entry,ledger,status),"Action no longer permitted; reopen Roles & teams")
        end
        local items={}
        for _,entry in ipairs(adminItems(ledger,status,openForm,run)) do
            local action=entry
            items[#items+1]={label=action.label,run=function()
                guard(action)
                panel:Hide()
                if action.page then run("roster|"..action.page)
                else openForm(action.command,nil,function() guard(action) end) end
            end}
        end
        addon.Check(#items>0,"Roles & teams need the guild leader or an officer role")
        present(anchor,"Roles & teams",items)
    end
    panel:SetScript("OnHide",function()
        for _,button in ipairs(buttons) do button.action=nil end
    end)
    self.panel,self.buttons=panel,buttons
    return self
end
addon.MemberMenu=Menu
