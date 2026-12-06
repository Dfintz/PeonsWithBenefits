-- SPDX-License-Identifier: Apache-2.0
-- Local presentation settings only; never part of the replayable DKP journal.
local _,addon=...
local P={}
local Check,Read=addon.Check,addon.Client.Read
local attached={}
local optional={account=true,battletag=true,discordLabel=true,presence=true}
local function number(value,low,high)
    return type(value)=="number" and value==value and value>=low and value<=high
end
local function sortKeys(key)
    if key=="standings" then return addon.Overview.standingsSortKeys end
    if key=="history" then return addon.History.sortKeys end
    return addon.Overview.sortKeys
end
local function validWindow(w,key)
    if type(w)~="table" or not number(w.size,0.65,1.25) or not number(w.x,-10000,10000)
        or not number(w.y,-10000,10000) or not sortKeys(key)[w.sort]
        or type(w.descending)~="boolean" or type(w.hidden)~="table" then return false end
    for key,value in pairs(w.hidden) do if not optional[key] or type(value)~="boolean" then return false end end
    return true
end
local function validMinimap(m)
    return type(m)=="table" and number(m.angle,0,360) and type(m.hide)=="boolean"
end
function P.Initialize(report)
    if CappedDKP_UI==nil then CappedDKP_UI={version=1,windows={}} end
    if type(CappedDKP_UI)~="table" or CappedDKP_UI.version~=1 or type(CappedDKP_UI.windows)~="table" then
        report("UI preferences invalid/unsupported; resetting presentation settings only. DKP history unchanged.")
        CappedDKP_UI={version=1,windows={}}
    end
    for key in pairs(CappedDKP_UI.windows) do
        if CappedDKP_UI.windows[key]~=nil and not validWindow(CappedDKP_UI.windows[key],key) then
            report("Invalid "..tostring(key).." layout reset; DKP history unchanged.")
            CappedDKP_UI.windows[key]=nil
        end
    end
    if CappedDKP_UI.minimap~=nil and not validMinimap(CappedDKP_UI.minimap) then
        report("Invalid minimap button setting reset; DKP history unchanged.")
        CappedDKP_UI.minimap=nil
    end
    if CappedDKP_UI.rollSuggestions~=nil and type(CappedDKP_UI.rollSuggestions)~="boolean" then
        report("Invalid roll suggestion setting reset to off; manual rolls remain available.")
        CappedDKP_UI.rollSuggestions=false
    end
    if CappedDKP_UI.debug~=nil and type(CappedDKP_UI.debug)~="boolean" then
        report("Invalid debug setting reset to off; warnings and errors remain visible.")
        CappedDKP_UI.debug=false
    end
    if CappedDKP_UI.metalFrames~=nil and type(CappedDKP_UI.metalFrames)~="boolean" then
        report("Invalid window frame setting reset to the classic border.")
        CappedDKP_UI.metalFrames=false
    end
    local check=CappedDKP_UI.raidCheck
    if check~=nil and type(check)~="table" then
        report("Invalid raid check settings reset; DKP history unchanged.")
        CappedDKP_UI.raidCheck=nil
    elseif check then
        if check.list~=nil and not (type(check.list)=="string" and addon.RaidCheck.Parse(check.list)) then
            report("Saved raid check list was invalid; the guild list is used again.")
            check.list=nil
        end
        if check.share~=nil and type(check.share)~="boolean" then check.share=nil end
        if check.raid~=nil and not (type(check.raid)=="string" and addon.Rules.RaidInfo(check.raid)) then check.raid=nil end
        if type(check.roles)~="table" then check.roles={} end
        for name,role in pairs(check.roles) do
            if type(name)~="string" or not addon.RaidCheck.IsRole(role) then check.roles[name]=nil end
        end
    end
end
function P.DebugEnabled()
    return CappedDKP_UI and CappedDKP_UI.debug==true
end
function P.SetDebug(enabled)
    Check(type(enabled)=="boolean","Debug setting must be on or off")
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    CappedDKP_UI.debug=enabled
end
function P.RollSuggestionsEnabled()
    return CappedDKP_UI and CappedDKP_UI.rollSuggestions==true
end
function P.SetRollSuggestions(enabled)
    Check(type(enabled)=="boolean","Roll suggestion setting must be on or off")
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    CappedDKP_UI.rollSuggestions=enabled
end
-- Optional game-style metal window frames; off unless the player turns them on.
function P.MetalFramesEnabled()
    return CappedDKP_UI and CappedDKP_UI.metalFrames==true
end
function P.SetMetalFrames(enabled)
    Check(type(enabled)=="boolean","Window frame setting must be on or off")
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    CappedDKP_UI.metalFrames=enabled
end
-- Raid check: list (nil: the guild list), share (nil: on), roles picked in the window, last chosen raid.
function P.RaidCheck()
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    if type(CappedDKP_UI.raidCheck)~="table" then CappedDKP_UI.raidCheck={} end
    if type(CappedDKP_UI.raidCheck.roles)~="table" then CappedDKP_UI.raidCheck.roles={} end
    return CappedDKP_UI.raidCheck
end
function P.ShareConsumables()
    local check=CappedDKP_UI and CappedDKP_UI.raidCheck
    return not (type(check)=="table" and check.share==false)
end
function P.SetShareConsumables(enabled)
    Check(type(enabled)=="boolean","Sharing setting must be on or off")
    P.RaidCheck().share=enabled
end
function P.Minimap()
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    if not CappedDKP_UI.minimap then CappedDKP_UI.minimap={angle=210,hide=false} end
    return CappedDKP_UI.minimap
end
local function defaultSort(key)
    if key=="history" then return "id",true end
    if key=="standings" then return "balance",true end
    return "character",false
end
function P.Window(key)
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    if not CappedDKP_UI.windows[key] then
        local sort,descending=defaultSort(key)
        CappedDKP_UI.windows[key]={size=1,x=0,y=0,sort=sort,descending=descending,hidden={}}
    end
    return CappedDKP_UI.windows[key]
end
local function dimensions()
    local w,why=Read("UIParent.GetWidth",UIParent.GetWidth,UIParent); Check(w,why)
    local h,reason=Read("UIParent.GetHeight",UIParent.GetHeight,UIParent); Check(h,reason)
    Check(number(w[1],41,100000) and number(h[1],41,100000),"Readable screen dimensions required")
    return w[1],h[1]
end
function P.Apply(panel,width,height,prefs)
    prefs=panel.layoutPrefs or prefs
    local w,h=dimensions()
    local scale=math.min(prefs.size,(w-40)/width,(h-40)/height)
    panel:SetScale(scale)
    local maxX,maxY=math.max(0,(w-width*scale)/2),math.max(0,(h-height*scale)/2)
    panel:ClearAllPoints()
    panel:SetPoint("CENTER",UIParent,"CENTER",
        math.max(-maxX,math.min(maxX,prefs.x))/scale,math.max(-maxY,math.min(maxY,prefs.y))/scale)
end
function P.Attach(panel,key,width,height,report,onReset)
    if panel.layoutPrefs then return panel.layoutPrefs end
    local prefs=P.Window(key)
    panel.layoutPrefs=prefs
    local function safe(callback)
        local ok,reason=pcall(callback)
        if not ok then report("Layout ERROR: "..tostring(reason)) end
        return ok
    end
    panel:SetScript("OnDragStop",function()
        panel:StopMovingOrSizing()
        safe(function()
            local c,why=Read("Frame.GetCenter",panel.GetCenter,panel); Check(c,why)
            local p,reason=Read("UIParent.GetCenter",UIParent.GetCenter,UIParent); Check(p,reason)
            local scale,scaleReason=Read("Frame.GetScale",panel.GetScale,panel); Check(scale,scaleReason)
            Check(number(c[1],-100000,100000) and number(c[2],-100000,100000)
                and number(p[1],0,100000) and number(p[2],0,100000)
                and number(scale[1],0.001,2),"Readable frame coordinates required to save position")
            local x,y=c[1]*scale[1]-p[1],c[2]*scale[1]-p[2]
            Check(number(x,-10000,10000) and number(y,-10000,10000),"Position outside saved-layout bounds")
            prefs.x,prefs.y=x,y
            P.Apply(panel,width,height,prefs)
        end)
    end)
    local grip=CreateFrame("Button",nil,panel)
    grip:SetSize(24,24); grip:SetPoint("BOTTOMRIGHT",-6,6)
    grip:RegisterForDrag("LeftButton")
    for i=1,3 do
        local art=grip:CreateTexture(nil,"OVERLAY")
        art:SetSize(i*5,2); art:SetPoint("BOTTOMRIGHT",-2,2+(i-1)*5)
        art:SetColorTexture(0.8,0.7,0.4,1)
    end
    local drag
    local function cursor()
        local position,why=Read("GetCursorPosition",GetCursorPosition); Check(position,why)
        local scale,reason=Read("UIParent.GetEffectiveScale",UIParent.GetEffectiveScale,UIParent); Check(scale,reason)
        Check(number(position[1],0,100000) and number(position[2],0,100000)
            and number(scale[1],0.001,10),"Readable cursor position required to resize")
        return position[1]/scale[1],position[2]/scale[1]
    end
    grip:SetScript("OnDragStart",function()
        safe(function()
            local x,y=cursor()
            local center,why=Read("Frame.GetCenter",panel.GetCenter,panel); Check(center,why)
            local scale,reason=Read("Frame.GetScale",panel.GetScale,panel); Check(scale,reason)
            Check(number(center[1],-100000,100000) and number(center[2],-100000,100000)
                and number(scale[1],0.001,2),"Readable frame coordinates required to resize")
            local w,h=dimensions()
            drag={x=x,y=y,size=scale[1],left=center[1]*scale[1]-width*scale[1]/2,
                top=center[2]*scale[1]+height*scale[1]/2,w=w,h=h}
        end)
    end)
    local function stop() drag=nil end
    grip:SetScript("OnDragStop",stop)
    grip:SetScript("OnMouseUp",stop)
    grip:SetScript("OnHide",stop)
    grip:SetScript("OnUpdate",function()
        if not drag then return end
        if not panel:IsShown() then stop(); return end
        if not safe(function()
            local x,y=cursor()
            -- Preserve the fixed content layout while anchoring the opposite corner.
            local delta=((x-drag.x)*width-(y-drag.y)*height)/(width*width+height*height)
            local limit=math.min(1.25,(drag.w-40)/width,(drag.h-40)/height)
            local size=math.max(math.min(0.65,limit),math.min(limit,drag.size+delta))
            local px=drag.left+width*size/2-drag.w/2
            local py=drag.top-height*size/2-drag.h/2
            Check(number(px,-10000,10000) and number(py,-10000,10000),"Resize outside saved-layout bounds")
            -- Tiny screens may fit below the stored minimum without corrupting the preference.
            prefs.size,prefs.x,prefs.y=math.max(0.65,size),px,py
            P.Apply(panel,width,height,prefs)
        end) then stop() end
    end)
    panel.resizeGrip=grip
    attached[#attached+1]={panel=panel,key=key,width=width,height=height,onReset=onReset}
    safe(function() P.Apply(panel,width,height,prefs) end)
    return prefs
end
function P.ResetLayouts()
    Check(CappedDKP_UI and CappedDKP_UI.windows,"UI preferences not initialized")
    for key,prefs in pairs(CappedDKP_UI.windows) do
        prefs.size,prefs.x,prefs.y=1,0,0
        prefs.sort,prefs.descending=defaultSort(key)
        prefs.hidden,prefs.sortChosen={},nil
    end
    for _,entry in ipairs(attached) do
        entry.panel.resizeGrip:GetScript("OnDragStop")()
        P.Apply(entry.panel,entry.width,entry.height,entry.panel.layoutPrefs)
        if entry.onReset and entry.panel:IsShown() then entry.onReset() end
    end
end
addon.Preferences=P
