-- SPDX-License-Identifier: Apache-2.0
-- Original code. Raid night's loot intake: a read loot window is only staged, and nothing is
-- recorded until the Leader/Loot Master reviews it in the capture review.
local _,addon=...
local Check=addon.Check
local Capture={}

function Capture.New(ledger,status,report)
    local self={enabled=false,pending=nil}
    local frame=CreateFrame("Frame")
    local review,onChange
    local function notify()
        if not onChange then return end
        local ok,reason=pcall(onChange)
        if not ok then report("Loot capture refresh ERROR: "..tostring(reason)) end
    end
    local function invalidate() if review then review:Invalidate() end end
    local function live()
        Check(not addon.Practice.Offline(ledger),"TEST MODE: live loot capture is disabled; use Add drop with fictional items")
    end
    function self:Authorize(write)
        Check(ledger,"Local ledger unavailable")
        addon.Rules.RequireOverview(ledger.state,ledger.actor)
        if write then Check(status.canWrite,"Recording is off; see Diagnostics") end
    end
    function self:Staged() return self.pending~=nil and #self.pending>0 end
    function self:Count()
        local rows,copies=0,0
        for _,item in ipairs(self.pending or {}) do rows=rows+1; copies=copies+item.quantity end
        return rows,copies
    end
    function self:SetOnChange(callback) onChange=callback end
    function self:SetReview(value) review=value end
    function self:Toggle()
        self:Authorize(true); live()
        if not self.enabled then
            Check(not self:Staged(),"Review or discard the staged capture before enabling capture")
            if not addon.SafeRegisterEvent(frame,"LOOT_OPENED","automatic loot capture") then
                report("Automatic loot capture is unavailable; use Capture loot or Add drop.")
                return false
            end
            self.enabled=true
        else
            self.enabled=false
            frame:UnregisterEvent("LOOT_OPENED"); self.pending=nil; invalidate()
        end
        report("Loot capture "..(self.enabled and "on until you log out; items wait for your review (not tested in game)."
            or "disabled."))
        notify()
        return self.enabled
    end
    function self:Capture()
        self:Authorize(true); live()
        if self:Staged() then
            report("Review or discard the staged capture before capturing another loot window.")
            return false
        end
        self.pending=nil; invalidate()
        local ok,items=pcall(addon.Overview.Capture)
        if not ok then notify(); error(items,0) end
        self.pending=items
        notify()
        report("Loot window staged for review only. Confirm run/boss and remove duplicate observations before recording.")
        return true
    end
    function self:Discard()
        self.pending=nil; invalidate()
        notify()
    end
    function self:Commit(source,items,run,boss)
        self:Authorize(true)
        Check(source~=nil and self.pending==source,"Capture changed; reopen review before recording")
        ledger:Execute("drops",{run=run,boss=boss,source="loot-window",items=items,
            evidence="Leader/LM reviewed edited quantities, exact run/boss and manually checked duplicates"})
        self.pending=nil
        notify()
    end
    function self:Reset()
        self.enabled,self.pending=false,nil
        frame:UnregisterEvent("LOOT_OPENED")
        invalidate()
    end
    -- Opening a corpse only stages its items; the review never opens by itself.
    frame:SetScript("OnEvent",function(_,event)
        if event~="LOOT_OPENED" or not self.enabled then return end
        local ok,reason=pcall(self.Capture,self)
        if not ok then report("Loot capture ERROR: "..tostring(reason)) end
    end)
    return self
end

addon.LootCapture=Capture
