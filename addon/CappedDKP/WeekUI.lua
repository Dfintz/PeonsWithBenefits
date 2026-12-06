-- SPDX-License-Identifier: Apache-2.0
-- Original calendar for starting the raid week. Shows readable local dates; records server-time integers.
local _,addon=...
local W={}
local WEEK=7*24*60*60
local HOUR=60*60
local DAYS={"Mo","Tu","We","Th","Fr","Sa","Su"}

local function formatDate() return type(date)=="function" and date or (type(os)=="table" and os.date) end
local function makeTime() return type(time)=="function" and time or (type(os)=="table" and os.time) end
local function parts(seconds) return formatDate()("*t",seconds) end
local function at(year,month,day,hour,minute)
    return makeTime()({year=year,month=month,day=day,hour=hour or 12,min=minute or 0,sec=0})
end
local function readable(seconds) return addon.FormatTime(seconds,"%a %d %b %Y, %H:%M") end

-- The week the game's reset timer reports, or the week after the recorded one; nil when unknown.
local function suggestion(ledger)
    local ok,week=pcall(addon.Client.SuggestWeek,ledger and ledger.state)
    return ok and week or nil
end

function W.New(ledger,status,report,submit)
    local self={}
    local panel,title,monthLabel,startText,endText,checkText,errorText,evidence,region,regionLabel,recordButton
    local dayButtons={}
    local start,shownYear,shownMonth,suggested,guard
    local function v2() return ledger and addon.Policy.Active(ledger.state) end
    local function refresh()
        local finish=start+WEEK
        startText:SetText("Week starts: "..readable(start))
        endText:SetText("Week ends:   "..readable(finish).."  (exactly 7 days later)")
        local ok,now=pcall(addon.Client.Clock)
        local matches=suggested and suggested.start==start
        if suggested then
            checkText:SetText(matches and "|cff40ff40Matches the game's weekly reset timer.|r"
                or ("The game's reset timer says the week starts "..readable(suggested.start)..". Use Reset timer to go back to it."))
        else
            checkText:SetText("The game's reset timer is unavailable. Pick the reset date and time your officers agreed.")
        end
        if matches and (evidence:GetText()=="" or evidence:GetText()==self.autoEvidence) then
            self.autoEvidence="Game weekly reset timer"; evidence:SetText(self.autoEvidence)
        elseif not matches and evidence:GetText()==self.autoEvidence then
            self.autoEvidence=nil; evidence:SetText("")
        end
        local problem
        local s=ledger.state
        local running=ok and s.week and type(s.week.finish)=="number" and now>=s.week.start and now<s.week.finish
        if not ok then problem="The server clock is unreadable; try again in a moment."
        elseif running then problem="The current week runs until "..readable(s.week.finish)..". Start the next one after that."
        elseif now<start then problem="This week hasn't started yet. Pick a reset on or before today."
        elseif now>=finish then problem="This week is already over. Pick the most recent reset."
        end
        errorText:SetText(problem and ("|cffff6060"..problem.."|r") or "")
        recordButton:SetEnabled(problem==nil)
        self.resetButton:SetEnabled(suggested~=nil)
        local selected=parts(start)
        monthLabel:SetText(formatDate()("%B %Y",at(shownYear,shownMonth,1)))
        local first=parts(at(shownYear,shownMonth,1))
        local offset=(first.wday+5)%7
        local days=parts(at(shownYear,shownMonth+1,0)).day
        for index,b in ipairs(dayButtons) do
            local day=index-offset
            if day>=1 and day<=days then
                b.day=day
                local chosen=selected.year==shownYear and selected.month==shownMonth and selected.day==day
                b:SetText(chosen and ("["..day.."]") or tostring(day))
                if chosen and b.LockHighlight then b:LockHighlight() elseif b.UnlockHighlight then b:UnlockHighlight() end
                b:Show()
            else
                b.day=nil; b:Hide()
            end
        end
        local showRegion=v2()
        for _,frame in ipairs({regionLabel,region,unpack(self.regionChips)}) do
            if showRegion then frame:Show() else frame:Hide() end
        end
    end
    local function pick(seconds)
        start=seconds
        local t=parts(start)
        shownYear,shownMonth=t.year,t.month
        refresh()
    end
    local function shiftMonth(delta)
        local t=parts(at(shownYear,shownMonth+delta,1))
        shownYear,shownMonth=t.year,t.month
        refresh()
    end
    local function create()
        panel=CreateFrame("Frame","CappedDKPWeekPicker",UIParent,"BackdropTemplate")
        panel:SetSize(560,600); panel:SetPoint("CENTER"); panel:SetClampedToScreen(true)
        panel:EnableMouse(true); panel:SetMovable(true); panel:RegisterForDrag("LeftButton")
        panel:SetScript("OnDragStart",panel.StartMoving); panel:SetScript("OnDragStop",panel.StopMovingOrSizing)
        panel:SetBackdrop({bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
            edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",tile=true,tileSize=32,edgeSize=32})
        addon.SolidWindow(panel,"FULLSCREEN_DIALOG")
        addon.Dimmed(panel)
        if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPWeekPicker" end
        local close=CreateFrame("Button",nil,panel,"UIPanelCloseButton"); close:SetPoint("TOPRIGHT",-5,-5)
        local function font(template,x,y,width)
            local f=panel:CreateFontString(nil,"OVERLAY",template)
            f:SetPoint("TOPLEFT",x,y); f:SetWidth(width); f:SetJustifyH("LEFT")
            return f
        end
        local function button(label,x,y,width,callback)
            local b=CreateFrame("Button",nil,panel,"UIPanelButtonTemplate")
            b:SetSize(width,26); b:SetPoint("TOPLEFT",x,y); b:SetText(label)
            b:SetScript("OnClick",function()
                local ok,why=pcall(callback)
                if not ok then errorText:SetText("|cffff6060"..tostring(why).."|r") end
            end)
            return b
        end
        title=font(addon.Font("NormalLarge"),25,-25,500)
        font(addon.Font("Highlight"),25,-52,510):SetText("Click the day the raid week started, then check the time.")
        button("<",25,-82,40,function() shiftMonth(-1) end)
        monthLabel=font(addon.Font("NormalLarge"),75,-87,200)
        button(">",285,-82,40,function() shiftMonth(1) end)
        self.resetButton=button("Reset timer",340,-82,195,function()
            addon.Check(suggested,"The game's reset timer isn't available here")
            pick(suggested.start)
        end)
        for column,name in ipairs(DAYS) do
            local label=font(addon.Font("Normal"),25+(column-1)*72,-120,66)
            label:SetJustifyH("CENTER"); label:SetText(name)
        end
        for index=1,42 do
            local row,column=math.floor((index-1)/7),(index-1)%7
            local b=button("",25+column*72,-140-row*32,66,function() end)
            b:SetScript("OnClick",function(self)
                if not self.day then return end
                local t=parts(start)
                pick(at(shownYear,shownMonth,self.day,t.hour,t.min))
            end)
            dayButtons[index]=b
        end
        font(addon.Font("Highlight"),25,-342,80):SetText("Time")
        button("1 hour earlier",110,-337,140,function() pick(start-HOUR) end)
        button("1 hour later",260,-337,140,function() pick(start+HOUR) end)
        startText=font(addon.Font("HighlightLarge"),25,-375,510)
        endText=font(addon.Font("Highlight"),25,-400,510)
        checkText=font(addon.Font("Highlight"),25,-422,510)
        font(addon.Font("Normal"),25,-458,120):SetText("Checked with")
        evidence=CreateFrame("EditBox",nil,panel,"InputBoxTemplate")
        evidence:SetSize(240,25); evidence:SetPoint("TOPLEFT",150,-452); evidence:SetAutoFocus(false)
        evidence:SetMaxLetters(200); evidence:SetScript("OnEscapePressed",function() panel:Hide() end)
        button("Officers agreed",400,-452,135,function() evidence:SetText("Reset date agreed by officers") end)
        regionLabel=font(addon.Font("Normal"),25,-492,120); regionLabel:SetText("Reset region")
        region=CreateFrame("EditBox",nil,panel,"InputBoxTemplate")
        region:SetSize(150,25); region:SetPoint("TOPLEFT",150,-486); region:SetAutoFocus(false)
        region:SetMaxLetters(40)
        self.regionChips={}
        for i,name in ipairs({"EU","US"}) do
            local chip=button(name,315+(i-1)*60,-486,55,function() region:SetText(name) end)
            self.regionChips[i]=chip
        end
        errorText=font(addon.Font("Normal"),160,-540,370)
        recordButton=button("Record week",25,-535,125,function()
            local ok,now=pcall(addon.Client.Clock)
            addon.Check(ok,"The server clock is unreadable; try again in a moment")
            addon.Check(now>=start and now<start+WEEK,"The week must include today")
            if guard then guard() end
            local text=evidence:GetText():match("^%s*(.-)%s*$")
            addon.Check(text~="","Say how the date was checked (for example: Game weekly reset timer)")
            local command="week|"..start.."|"..(start+WEEK).."|"..text
            if v2() then
                local where=region:GetText():match("^%s*(.-)%s*$")
                addon.Check(where~="","Pick the reset region")
                command=command.."|"..where
            end
            addon.Check(not command:find("[\r\n]") and select(2,command:gsub("|",""))==(v2() and 4 or 3),
                "Remove | characters from the text fields")
            local recorded,why=submit(command)
            addon.Check(recorded,why or "Week not recorded")
            panel:Hide()
        end)
        panel:Hide()
    end
    function self:Show(check)
        addon.Check(ledger,"Local ledger unavailable")
        addon.Check(status.canWrite,"Writes disabled; check diagnostics")
        if not panel then create() end
        guard=check
        suggested=suggestion(ledger)
        local s=ledger.state
        local initial=suggested and suggested.start
        if not initial and s.week and s.week.finish then initial=s.week.finish end
        if not initial then
            local ok,now=pcall(addon.Client.Clock)
            local t=parts(ok and now or 0)
            initial=at(t.year,t.month,t.day,0,0)
        end
        self.autoEvidence=nil
        evidence:SetText("")
        region:SetText(suggested and suggested.region or (s.week and s.week.region) or "")
        title:SetText((ledger.practice and "TEST MODE | " or "").."Start new week")
        errorText:SetText("")
        pick(initial)
        panel:Show()
        if type(panel.Raise)=="function" then panel:Raise() end
    end
    function self:Hide() if panel then panel:Hide() end end
    function self:Pick(seconds) pick(seconds) end
    function self:Days() return dayButtons end
    self.Frame=function() return panel end
    return self
end
addon.WeekUI=W
