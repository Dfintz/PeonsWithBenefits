-- SPDX-License-Identifier: Apache-2.0
local _, addon = ...
CappedDKP = addon
addon.Models = {}
addon.EventIssues = {}
-- In-game results reported by the guild on WoW: Forever 1.60.1 (interface 16001). Update only from native tests.
addon.NativeTested = "User-verified on Forever 1.60.1 (0.1.32/0.1.33): practice, read-only roster, solid windows and empty DKP list. "
    .. "0.1.34-0.1.53 workflows still need in-game testing."
-- Peons with Benefits' public page: raiders without guild records on their PC look up their DKP there.
addon.GUILD_PAGE = "https://dfintz.github.io/PeonsWithBenefits/"
local eventIssueKeys = {}

function addon.Check(condition, message)
    if not condition then error(message, 0) end
end

function addon.Copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, child in pairs(value) do result[key] = addon.Copy(child) end
    return result
end

function addon.Text(value, label)
    addon.Check(type(value) == "string" and value:match("%S") and not value:find("[\r\n|]"),
        (label or "Value") .. " must be nonempty text without pipes or newlines")
    return value
end

function addon.Integer(value, label, minimum)
    addon.Check(type(value) == "number" and value == value and value < math.huge
        and value == math.floor(value) and (not minimum or value >= minimum),
        (label or "Value") .. " must be an integer" .. (minimum and " >= " .. minimum or ""))
    return value
end

-- Records a client problem once for /pwb diagnostics.
function addon.NoteIssue(key, message)
    if eventIssueKeys[key] then return end
    eventIssueKeys[key] = true
    addon.EventIssues[#addon.EventIssues + 1] = message
end

function addon.SafeRegisterEvent(frame, event, feature)
    local ok, reason = pcall(function()
        addon.Check(frame and type(frame.RegisterEvent) == "function", "Frame event API is unavailable")
        frame:RegisterEvent(event)
    end)
    if ok then return true end
    addon.NoteIssue(tostring(feature) .. ":" .. tostring(event),
        tostring(feature) .. " event " .. tostring(event) .. " unavailable: " .. tostring(reason))
    return false
end

-- Which of the game's own UI pieces this session uses; each falls back to the addon's own UI.
addon.NativeUI = {options = "not listed", frames = "classic"}

-- Opaque fill above the backdrop's translucent centre and under its border art, so text behind never shows.
local SOLID = {0.06, 0.06, 0.08, 1}
function addon.SolidWindow(frame, strata)
    if not frame or frame.solidFill then return frame end
    if strata and type(frame.SetFrameStrata) == "function" then frame:SetFrameStrata(strata) end
    if type(frame.SetToplevel) == "function" then frame:SetToplevel(true) end
    local inset = 8
    if type(frame.GetBackdrop) == "function" then
        local ok, info = pcall(frame.GetBackdrop, frame)
        if ok and type(info) == "table" and type(info.insets) == "table" and type(info.insets.left) == "number" then
            inset = info.insets.left
        end
    end
    local fill = frame:CreateTexture(nil, "BACKGROUND", nil, -7)
    fill:SetPoint("TOPLEFT", inset, -inset)
    fill:SetPoint("BOTTOMRIGHT", -inset, inset)
    if type(fill.SetColorTexture) == "function" then
        fill:SetColorTexture(SOLID[1], SOLID[2], SOLID[3], SOLID[4])
    else
        fill:SetTexture("Interface\\Buttons\\WHITE8X8")
        if type(fill.SetVertexColor) == "function" then fill:SetVertexColor(SOLID[1], SOLID[2], SOLID[3], SOLID[4]) end
    end
    frame.solidFill = fill
    frame.solidInset = inset
    return frame
end

-- Optional WoW: Forever metal border drawn with the game's own NineSlice layouts
-- (NineSliceUtil, Blizzard_SharedXML). Off by default and untested in game; any failure keeps
-- the addon's classic border.
local METAL_LAYOUTS = {"ButtonFrameTemplateNoPortrait", "GenericMetal"}
local styledWindows = {}
local metalBroken = false
local function metalLayout()
    local util = NineSliceUtil
    if metalBroken or type(util) ~= "table" or type(util.ApplyLayoutByName) ~= "function"
        or type(util.GetLayout) ~= "function" then return nil end
    for _, name in ipairs(METAL_LAYOUTS) do
        local ok, layout = pcall(util.GetLayout, name)
        if ok and type(layout) == "table" then return name end
    end
end
function addon.MetalFramesAvailable()
    return metalLayout() ~= nil
end

local function styleWindow(frame, layout)
    -- A window that never had the metal border keeps its classic look untouched.
    if not layout and not frame.metalBorder then return end
    if layout and not frame.metalBorder then
        local border = CreateFrame("Frame", nil, frame)
        border:SetAllPoints(frame)
        -- Same level as the window, so its buttons and lists stay above the metal art.
        if type(border.SetFrameLevel) == "function" and type(frame.GetFrameLevel) == "function" then
            border:SetFrameLevel(frame:GetFrameLevel())
        end
        frame.metalBorder = border
        NineSliceUtil.ApplyLayoutByName(border, layout)
    end
    if frame.metalBorder then
        if layout then frame.metalBorder:Show() else frame.metalBorder:Hide() end
    end
    if type(frame.SetBackdropBorderColor) == "function" then
        frame:SetBackdropBorderColor(1, 1, 1, layout and 0 or 1)
    end
    local fill = frame.solidFill
    if fill and type(fill.ClearAllPoints) == "function" then
        local inset = layout and 0 or frame.solidInset or 8
        fill:ClearAllPoints()
        fill:SetPoint("TOPLEFT", inset, -inset)
        fill:SetPoint("BOTTOMRIGHT", -inset, inset)
    end
end

local function applyStyle(frames)
    local prefs = addon.Preferences
    local layout = prefs and prefs.MetalFramesEnabled and prefs.MetalFramesEnabled() and metalLayout() or nil
    local ok, reason = pcall(function()
        for _, frame in ipairs(frames) do styleWindow(frame, layout) end
    end)
    if not ok then
        metalBroken = true
        addon.NoteIssue("metalFrames",
            "The game's metal window frame failed, so PwB Loot keeps its own border: " .. tostring(reason))
        for _, frame in ipairs(styledWindows) do pcall(styleWindow, frame, nil) end
        layout = nil
    end
    addon.NativeUI.frames = layout and "metal" or metalBroken and "classic (the game frame art failed)" or "classic"
    return ok, not ok and tostring(reason) or nil
end

-- Restyles every registered window after the frame setting changes.
function addon.ApplyFrameStyle()
    return applyStyle(styledWindows)
end

function addon.StyledWindow(frame)
    if not frame or frame.styledWindow then return frame end
    frame.styledWindow = true
    styledWindows[#styledWindows + 1] = frame
    applyStyle({frame})
    return frame
end

-- Keep the template's wheel, thumb and arrow handlers; reserve its own gutter inside the clipped viewport.
function addon.ScrollArea(parent)
    local scroll=CreateFrame("ScrollFrame",nil,parent,"UIPanelScrollFrameTemplate")
    scroll.scrollBarHideable=true
    if scroll.SetClipsChildren then scroll:SetClipsChildren(true) end
    local bar=scroll.ScrollBar
    if bar then
        bar:ClearAllPoints()
        bar:SetPoint("TOPRIGHT",scroll,"TOPRIGHT",0,-16)
        bar:SetPoint("BOTTOMRIGHT",scroll,"BOTTOMRIGHT",0,16)
        local track=bar:CreateTexture(nil,"BACKGROUND")
        track:SetWidth(4); track:SetPoint("TOP",bar,"TOP"); track:SetPoint("BOTTOM",bar,"BOTTOM")
        track:SetColorTexture(0.46,0.43,0.37,0.85)
        local function update(_,_,range)
            if (range or scroll:GetVerticalScrollRange())>0 then bar:Show() else bar:Hide() end
        end
        bar:Hide()
        scroll:HookScript("OnScrollRangeChanged",update)
        scroll:HookScript("OnShow",update)
    end
    return scroll
end

-- Only one major window is open at a time; forms and menus stack above it.
local majorWindows = {}
function addon.MajorWindow(frame)
    majorWindows[#majorWindows + 1] = frame
    return addon.StyledWindow(addon.SolidWindow(frame, "FULLSCREEN"))
end

function addon.FocusWindow(frame)
    for _, other in ipairs(majorWindows) do
        if other ~= frame and other:IsShown() then other:Hide() end
    end
    if not frame:IsShown() then frame:Show() end
    if type(frame.Raise) == "function" then frame:Raise() end
end

function addon.HideMajorWindows()
    for _, other in ipairs(majorWindows) do if other:IsShown() then other:Hide() end end
end

-- Darkens everything behind open forms so their text stands out. Clicks still pass through,
-- so targeting a player for a form keeps working.
local dimmer
local dimmed = {}
local function updateDimmer()
    if not dimmer then return end
    for _, frame in ipairs(dimmed) do
        if frame:IsShown() then dimmer:Show(); return end
    end
    dimmer:Hide()
end
function addon.Dimmed(frame)
    if not dimmer then
        dimmer = CreateFrame("Frame", nil, UIParent)
        dimmer:SetAllPoints(UIParent)
        dimmer:SetFrameStrata("FULLSCREEN")
        if type(dimmer.SetFrameLevel) == "function" then dimmer:SetFrameLevel(9000) end
        local shade = dimmer:CreateTexture(nil, "BACKGROUND")
        shade:SetAllPoints(dimmer)
        if type(shade.SetColorTexture) == "function" then shade:SetColorTexture(0, 0, 0, 0.55) end
        dimmer:Hide()
    end
    dimmed[#dimmed + 1] = frame
    for _, event in ipairs({"OnShow", "OnHide"}) do
        if type(frame.HookScript) == "function" then frame:HookScript(event, updateDimmer)
        else
            local previous = frame:GetScript(event)
            frame:SetScript(event, function(...)
                if previous then previous(...) end
                updateDimmer()
            end)
        end
    end
    return frame
end

-- Readable local time for display only; journal values stay server-time integers.
function addon.FormatTime(seconds, pattern)
    local formatDate = type(date) == "function" and date or (type(os) == "table" and os.date)
    if type(seconds) ~= "number" or seconds ~= seconds or not formatDate then return tostring(seconds) end
    local ok, text = pcall(formatDate, pattern or "%a %d %b %H:%M", seconds)
    return ok and type(text) == "string" and text or tostring(seconds)
end

-- A button that cannot succeed right now is disabled and says why on hover, instead of failing into chat.
-- reason nil enables it. The hover text works while disabled where the client supports it.
local function showGateReason(button)
    local reason = button.gateReason
    if not reason or type(GameTooltip) ~= "table" or type(GameTooltip.SetOwner) ~= "function"
        or type(GameTooltip.SetText) ~= "function" then return end
    GameTooltip:SetOwner(button, "ANCHOR_RIGHT")
    GameTooltip:SetText(reason, 1, 0.82, 0, 1, true)
    GameTooltip:Show()
end
local function hideGateReason(button)
    if button.gateReason and type(GameTooltip) == "table" and type(GameTooltip.Hide) == "function" then
        GameTooltip:Hide()
    end
end
function addon.Gate(button, reason)
    if not button then return end
    button.gateReason = reason
    button:SetEnabled(reason == nil)
    if button.gated then return end
    button.gated = true
    if type(button.SetMotionScriptsWhileDisabled) == "function" then button:SetMotionScriptsWhileDisabled(true) end
    for event, handler in pairs({OnEnter = showGateReason, OnLeave = hideGateReason}) do
        if type(button.HookScript) == "function" then button:HookScript(event, handler)
        else
            local previous = button:GetScript(event)
            button:SetScript(event, function(self, ...)
                if previous then previous(self, ...) end
                handler(self)
            end)
        end
    end
end

-- The selected tab stays bright with its highlight locked and white text; only a tab that cannot open looks disabled.
function addon.MarkTab(button, selected, reason)
    if not button then return end
    addon.Gate(button, not selected and reason or nil)
    button.selectedTab = selected and true or nil
    if type(button.SetNormalFontObject) == "function" then
        button:SetNormalFontObject(selected and "GameFontHighlight" or "GameFontNormal")
    end
    if selected then
        if type(button.LockHighlight) == "function" then button:LockHighlight() end
    elseif type(button.UnlockHighlight) == "function" then button:UnlockHighlight() end
end

-- Extra space between wrapped lines of long text blocks; skipped where the client lacks it.
function addon.Spaced(font, pixels)
    if font and type(font.SetSpacing) == "function" then font:SetSpacing(pixels or 3) end
    return font
end

-- Bigger copies of the game's own fonts (same typeface, outline, colour and shadow) for every window's text.
-- Buttons keep the game's templates. Without font objects (tests, unusual clients) the templates are used as they are.
local FONT_SIZES = {Normal = 14, Highlight = 14, Disable = 14, NormalLarge = 18, HighlightLarge = 18}
local madeFonts = {}
if type(CreateFont) == "function" then
    for kind, size in pairs(FONT_SIZES) do
        local base, name = _G["GameFont" .. kind], "CappedDKPFont" .. kind
        local ok = type(base) == "table" and type(base.GetFont) == "function" and pcall(function()
            local path, _, flags = base:GetFont()
            addon.Check(type(path) == "string" and path ~= "", "The game font has no file")
            local font = _G[name] or CreateFont(name)
            if type(font.CopyFontObject) == "function" then font:CopyFontObject(base) end
            font:SetFont(path, size, flags or "")
        end)
        if ok then madeFonts[kind] = name end
    end
end
-- The font name to give CreateFontString: kind is Normal (gold), Highlight (white), Disable (grey), NormalLarge or
-- HighlightLarge.
function addon.Font(kind)
    return madeFonts[kind] or ("GameFont" .. kind)
end
-- The font object itself, for SetFontObject on edit boxes; nil where the client has none.
function addon.FontObject(kind)
    return _G[addon.Font(kind)]
end

-- List rows: each row is its own shaded band (every other one a little lighter) with a thin line under it and a
-- glow under the mouse. The selected row lights up with a green tick at its left edge (SelectRow), and a row can be
-- marked gold (MarkRow), as Raid night marks the winner. TICK_INSET keeps the first column's text clear of the tick;
-- tickX moves the tick for a row that draws something else at its left edge.
addon.TICK_INSET = 24
local TICK = "Interface\\RAIDFRAME\\ReadyCheck-Ready"
local function rowFill(row, layer, sublevel, r, g, b, a)
    local texture = row:CreateTexture(nil, layer, nil, sublevel)
    texture:SetAllPoints(row)
    if type(texture.SetColorTexture) == "function" then
        texture:SetColorTexture(r, g, b, a)
    else
        texture:SetTexture("Interface\\Buttons\\WHITE8X8")
        if type(texture.SetVertexColor) == "function" then texture:SetVertexColor(r, g, b, a) end
    end
    return texture
end
function addon.StyleRow(row, index, tickX)
    if not row or row.tick then return row end
    row.band = rowFill(row, "BACKGROUND", 1, 1, 1, 1, index % 2 == 0 and 0.07 or 0.03)
    local line = rowFill(row, "BACKGROUND", 2, 1, 1, 1, 0.1)
    line:ClearAllPoints()
    line:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 0, 0)
    line:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", 0, 0)
    line:SetHeight(1)
    row.mark = rowFill(row, "BORDER", 1, 1, 0.82, 0, 0.16)
    row.lit = rowFill(row, "BORDER", 2, 0.2, 0.9, 0.3, 0.22)
    row.mark:Hide(); row.lit:Hide()
    row.tick = row:CreateTexture(nil, "OVERLAY")
    row.tick:SetSize(18, 18)
    row.tick:SetPoint("LEFT", row, "LEFT", tickX or 3, 0)
    row.tick:SetTexture(TICK)
    row.tick:Hide()
    if type(row.SetHighlightTexture) == "function" then
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    end
    return row
end
function addon.SelectRow(row, selected)
    if not (row and row.tick) then return end
    row.selected = selected and true or nil
    if selected then row.lit:Show(); row.tick:Show() else row.lit:Hide(); row.tick:Hide() end
end
function addon.MarkRow(row, marked)
    if not (row and row.mark) then return end
    row.marked = marked and true or nil
    if marked then row.mark:Show() else row.mark:Hide() end
end

-- Class colour for a name the client reported this session; plain white when the class is unknown.
function addon.PaintName(font, character)
    if not font or type(font.SetTextColor) ~= "function" then return end
    local r, g, b
    if addon.Client and addon.Client.ClassColor then r, g, b = addon.Client.ClassColor(character) end
    if r then font:SetTextColor(r, g, b) else font:SetTextColor(1, 1, 1) end
end

-- A practice ledger never reads the live guild or group, so it only shows its fictional classes.
function addon.LearnClasses(ledger)
    if ledger and not ledger.practice and addon.Client and addon.Client.LearnClasses then
        pcall(addon.Client.LearnClasses)
    end
end
