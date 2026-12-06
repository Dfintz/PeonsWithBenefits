-- SPDX-License-Identifier: Apache-2.0
-- Original opt-in Forever transport and player popup. No chat parsing or remote score acceptance.
-- A group test uses its own prefix, so test popups never mix with live ones in either direction.
local _, addon = ...
local Network = {}
local PREFIX, TEST_PREFIX = "CDKP4", "CDKP4T"
local MESSAGE_LIMIT, CHUNK_SIZE, CHUNK_LIMIT = 240, 180, 32
local Check, Read = addon.Check, addon.Client.Read

local function safe(callback, report)
    local ok, message = pcall(callback)
    if not ok then report("Popup ERROR: " .. tostring(message)) end
    return ok
end

function Network.New(ledger, status, report)
    local self = {queue={}, enabled=false, chunks={}, sentState={}, nextChunk=0}
    local frame = CreateFrame("Frame")
    local popup, buttons, itemButton, icon, itemTitle, itemHint, infoButton, outcome, details
    local timerLabel, timerValue, timerBar, hint
    local bidBox, specButton, offSpecButton, bidLabel, bidButton, bidPassButton, bidSpec, auctionKey
    local bidNote, bidState, lastBid, rejectedNote, rejectedUntil, cleaning = nil, nil, "", nil, 0, false
    local bidBalance
    local itemID, requestedItem, tooltipOwned
    local warnings = {}
    -- Offline practice never communicates; a group test talks only on TEST_PREFIX.
    local function offline() return addon.Practice.Offline(ledger) end
    local function testing() return addon.Practice.Networked(ledger) end
    local function activePrefix() return testing() and TEST_PREFIX or PREFIX end
    local function warn(key, message)
        if not warnings[key] then warnings[key]=true; report(message) end
    end
    local function hideTooltip()
        if not tooltipOwned then return end
        tooltipOwned=false
        local tip=type(GameTooltip)=="table" and GameTooltip or {}
        local values, reason = Read("GameTooltip.Hide",tip.Hide,GameTooltip)
        if not values then warn("tooltip-hide",reason) end
    end
    local function tooltip()
        safe(function()
            Check(type(GameTooltip)=="table", "Item tooltip unavailable on this client")
            tooltipOwned=true
            local owner, ownerReason = Read("GameTooltip.SetOwner",GameTooltip.SetOwner,
                GameTooltip,itemButton,"ANCHOR_RIGHT")
            Check(owner,ownerReason)
            local values, reason = Read("GameTooltip.SetHyperlink",GameTooltip.SetHyperlink,
                GameTooltip,"item:"..itemID)
            Check(values,reason)
            local shown, shownReason = Read("GameTooltip.Show",GameTooltip.Show,GameTooltip)
            Check(shown,shownReason)
        end,function(message)
            hideTooltip()
            warn("tooltip-"..tostring(itemID),message.."; item #" .. itemID .. " remains visible")
        end)
    end
    local function groupMember(character)
        if character == status.actor then return true end
        local raid, raidReason = Read("UnitInRaid", UnitInRaid, character)
        if raid and type(raid[1])=="number" and raid[1]>=1 and raid[1]<=40 then return true end
        local party, partyReason = Read("UnitInParty", UnitInParty, character)
        if party and party[1] == true then return true end
        Check(raid and party, raidReason or partyReason)
        return false
    end
    -- The blind-auction notice goes to the whole group; everything else is a whisper.
    local function groupChannel()
        local raid = Read("IsInRaid", IsInRaid)
        if raid and raid[1] == true then return "RAID" end
        local group = Read("IsInGroup", IsInGroup)
        if group and group[1] == true then return "PARTY" end
        error("Not in a group: the auction popup can't be sent. Players whisper their bids instead.", 0)
    end
    local function unlocked()
        Check(type(C_ChatInfo)=="table", "C_ChatInfo is unavailable")
        for _, name in ipairs({"AreOutgoingAddonChatMessagesRestricted","InChatMessagingLockdown"}) do
            local values, reason = Read(name, C_ChatInfo[name])
            Check(values,reason)
            Check(values[1] == false, "Messaging restricted/unknown: " .. name .. "; use manual LM entry")
        end
    end
    local function retryResponse(packet, reason)
        if packet.kind ~= "R" or (packet.retryCount or 0) >= 1 then return false end
        local delivery = self.session and self.session.delivery
        if not delivery or delivery.status ~= "sending" then return false end
        local nowOK, now = pcall(addon.Client.Clock)
        if not nowOK or now >= delivery.expires then return false end
        packet.retryCount = (packet.retryCount or 0) + 1
        self.queue[#self.queue + 1] = packet
        report("Popup response temporarily blocked (" .. reason
            .. "); retrying once before the response deadline. The Loot Master has not confirmed it.")
        return true
    end
    local function transientResult(code)
        local results = type(Enum) == "table" and Enum.SendAddonMessageResult
        if type(results) ~= "table" then return false end
        for name, value in pairs(results) do
            if value == code and type(name) == "string" then
                local normalized = name:lower()
                if normalized:find("throttl", 1, true) or normalized:find("lockdown", 1, true) then
                    return true
                end
            end
        end
        return false
    end
    -- Council notices, answers and their replies may wait out a boss fight in the queue (up to HOLD seconds)
    -- instead of failing at once.
    local HELD, HOLD = {C=true, M=true, N=true}, 60
    -- Nil when addon messages may go out now, or the name of the game's restriction holding them.
    local function blockedBy()
        Check(type(C_ChatInfo) == "table", "C_ChatInfo is unavailable")
        for _, name in ipairs({"AreOutgoingAddonChatMessagesRestricted","InChatMessagingLockdown"}) do
            local values, reason = Read(name, C_ChatInfo[name])
            Check(values, reason)
            Check(type(values[1]) == "boolean", name .. " gave no clear answer")
            if values[1] then return name end
        end
        return nil
    end
    local function send(target, message)
        Check(not offline(), "TEST MODE: popup communication is disabled")
        Check(self.enabled, "Popup transport is disabled")
        Check(#message<=4096,"Popup message exceeds the safe reassembly limit")
        local kind = message:match("^4|(%u)|")
        if not HELD[kind] then unlocked() end
        -- Offers (O, X), the auction notice (B) and the council notice (C) describe current state: a newer one
        -- replaces an unsent older one of the same sort for the same target.
        local state=(kind=="O" or kind=="X") and "offer" or (kind=="B" or kind=="C") and kind or nil
        local stateKey=state and (tostring(target).."|"..state) or nil
        -- A newer DKP list replaces every unsent part of an older one.
        local list=kind=="D" and message:match("^(4|D|[^|]*|[^|]*|[^|]*)|") or nil
        if list then
            for i=#self.queue,1,-1 do
                if self.queue[i].list and self.queue[i].list~=list then table.remove(self.queue,i) end
            end
        end
        local position
        for i,packet in ipairs(self.queue) do
            if packet.target==target and packet.source==message then return end
            if state and packet.target==target and packet.state==state and not position then position=i end
        end
        if state and self.sentState[stateKey]==message then return end
        local packets={}
        if #message<=MESSAGE_LIMIT then
            packets[1]=message
        else
            self.nextChunk=self.nextChunk+1
            local token=tostring(addon.Client.Clock()).."-"..self.nextChunk
            local total=math.ceil(#message/CHUNK_SIZE)
            Check(total<=CHUNK_LIMIT,"Popup message needs too many transport chunks")
            for index=1,total do
                local fragment=message:sub((index-1)*CHUNK_SIZE+1,index*CHUNK_SIZE)
                packets[#packets+1]=table.concat({"CH",token,index,total,fragment},"|")
            end
        end
        local replaced=0
        if position then
            for _,packet in ipairs(self.queue) do
                if packet.target==target and packet.state==state then replaced=replaced+1 end
            end
        end
        Check(#self.queue-replaced+#packets<=160, "Popup send queue full; Publish again after it drains")
        if position then
            for i=#self.queue,1,-1 do
                if self.queue[i].target==target and self.queue[i].state==state then table.remove(self.queue,i) end
            end
        end
        for i,packet in ipairs(packets) do
            table.insert(self.queue,(position or (#self.queue+1))+ (position and i-1 or 0),
                {target=target,message=packet,source=message,state=state,stateKey=stateKey,list=list,
                    kind=kind,control=kind=="R" or kind=="A" or kind=="Q" or kind=="K" or kind=="M" or kind=="N",
                    single=#packets==1})
        end
    end
    local function reassemble(sender,message)
        if not message:match("^CH|") then
            Check(#message<=MESSAGE_LIMIT,"Oversized popup packet")
            return message
        end
        Check(#message<=MESSAGE_LIMIT,"Oversized popup chunk")
        local token,index,total,fragment=message:match("^CH|([^|]+)|(%d+)|(%d+)|(.*)$")
        Check(token and #token<=40 and token:match("^%d+%-%d+$"),"Malformed popup chunk header")
        index,total=tonumber(index),tonumber(total)
        Check(total and total>=2 and total<=CHUNK_LIMIT and index and index>=1 and index<=total,
            "Popup chunk index out of range")
        Check(#fragment<=CHUNK_SIZE and not fragment:find("%c"),"Malformed popup chunk data")
        local now=addon.Client.Clock()
        for key,pending in pairs(self.chunks) do
            if now>pending.expires then self.chunks[key]=nil end
        end
        local key=sender.."|"..token
        local pending=self.chunks[key]
        if not pending then
            local count=0
            for _ in pairs(self.chunks) do count=count+1 end
            Check(count<16,"Too many incomplete popup messages")
            pending={total=total,parts={},expires=now+30}
            self.chunks[key]=pending
        end
        if pending.total~=total or pending.parts[index] and pending.parts[index]~=fragment then
            self.chunks[key]=nil
            error("Conflicting popup chunk; discarded incomplete message, ask LM to Publish again",0)
        end
        if pending.parts[index] then
            Check(pending.parts[index]==fragment,"Conflicting duplicate popup chunk")
        else
            pending.parts[index]=fragment
            pending.count=(pending.count or 0)+1
        end
        if pending.count<total then return nil end
        local complete=table.concat(pending.parts)
        self.chunks[key]=nil
        Check(#complete<=4096,"Reassembled popup message exceeds safe limit")
        return complete
    end
    local function render(p)
        if not p then if popup then popup:Hide() end; return end
        if not popup then
            popup = CreateFrame("Frame", "CappedDKPPlayerPopup", UIParent, "BackdropTemplate")
            popup:SetSize(560, 390)
            popup:SetPoint("CENTER")
            popup:SetFrameStrata("DIALOG")
            popup:SetClampedToScreen(true)
            popup:SetMovable(true)
            popup:EnableMouse(true)
            popup:RegisterForDrag("LeftButton")
            popup:SetScript("OnDragStart",popup.StartMoving)
            popup:SetScript("OnDragStop",popup.StopMovingOrSizing)
            popup:SetBackdrop({
                bgFile="Interface\\DialogFrame\\UI-DialogBox-Background",
                edgeFile="Interface\\DialogFrame\\UI-DialogBox-Border",
                tile=true,tileSize=32,edgeSize=32
            })
            -- Timed invites must stay above any open ledger window.
            addon.SolidWindow(popup,"FULLSCREEN_DIALOG")
            local close = CreateFrame("Button",nil,popup,"UIPanelCloseButton")
            close:SetPoint("TOPRIGHT",-5,-5)
            popup:SetScript("OnHide",hideTooltip)
            local function label(font,x,y,width)
                local text = popup:CreateFontString(nil,"OVERLAY",font)
                text:SetPoint("TOPLEFT",x,y)
                text:SetWidth(width)
                text:SetJustifyH("LEFT")
                return text
            end
            itemButton = CreateFrame("Button",nil,popup)
            itemButton:SetSize(510,48)
            itemButton:SetPoint("TOPLEFT",25,-20)
            icon = itemButton:CreateTexture(nil,"ARTWORK")
            icon:SetSize(44,44)
            icon:SetPoint("TOPLEFT",0,-2)
            itemButton:SetScript("OnEnter",tooltip)
            itemButton:SetScript("OnLeave",hideTooltip)
            itemTitle=label(addon.Font("NormalLarge"),78,-24,440)
            itemTitle:SetMaxLines(1)
            itemHint=label(addon.Font("Highlight"),78,-50,440)
            outcome=label(addon.Font("NormalLarge"),25,-80,510)
            outcome:SetHeight(30)
            details=label(addon.Font("Highlight"),25,-116,510)
            addon.Spaced(details)
            timerLabel=label(addon.Font("Highlight"),25,-196,400)
            timerValue=label(addon.Font("NormalLarge"),445,-190,90)
            timerValue:SetFont("Fonts\\FRIZQT__.TTF",28,"OUTLINE")
            timerBar=CreateFrame("StatusBar",nil,popup)
            timerBar:SetSize(510,10)
            timerBar:SetPoint("TOPLEFT",25,-222)
            timerBar:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
            timerBar:SetMinMaxValues(0,1)
            -- A dark track shows the whole bar, so the draining fill still reads as centred.
            local track=timerBar:CreateTexture(nil,"BACKGROUND")
            track:SetAllPoints(timerBar)
            if type(track.SetColorTexture)=="function" then track:SetColorTexture(0,0,0,0.5)
            else track:SetTexture("Interface\\Buttons\\WHITE8X8")
                if type(track.SetVertexColor)=="function" then track:SetVertexColor(0,0,0,0.5) end
            end
            timerBar.track=track
            hint=label(addon.Font("Highlight"),25,-242,510)
            hint:SetHeight(48)
            addon.Spaced(hint)
            -- Technical status and the full rule text stay one hover away instead of filling the popup.
            infoButton = CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
            infoButton:SetSize(100,22)
            infoButton:SetPoint("BOTTOMRIGHT",-25,62)
            infoButton:SetText("Details")
            infoButton:SetScript("OnEnter",function()
                pcall(function()
                    GameTooltip:SetOwner(infoButton,"ANCHOR_RIGHT")
                    GameTooltip:SetText("Popup details")
                    for _,line in ipairs(popup.technical or {}) do GameTooltip:AddLine(line,1,1,1,true) end
                    GameTooltip:Show()
                end)
            end)
            infoButton:SetScript("OnLeave",function()
                if type(GameTooltip)=="table" then pcall(GameTooltip.Hide,GameTooltip) end
            end)
            popup.itemButton,popup.icon,popup.itemTitle,popup.itemHint=itemButton,icon,itemTitle,itemHint
            popup.outcome,popup.details,popup.timerLabel,popup.timerValue,popup.timerBar,popup.hint=
                outcome,details,timerLabel,timerValue,timerBar,hint
            popup.infoButton=infoButton
            buttons = {}
            for i, choice in ipairs({"need","greed","pass","roll"}) do
                local b = CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
                b:SetSize(115,28)
                b:SetPoint("BOTTOMLEFT",25+(i-1)*125,25)
                b:SetText(choice=="roll" and "Roll 1-100" or choice:sub(1,1):upper()..choice:sub(2))
                b:SetScript("OnClick",function()
                    safe(function()
                        if choice=="roll" then
                            if not self.session:Roll() then
                                report("You already rolled this round. Don't roll again; ask the Loot Master to enter your roll.")
                            end
                        else
                            self.session:Choose(choice)
                            report(self.session:DeliveryText().." No confirmation? Tell the Loot Master.")
                        end
                    end,report)
                end)
                buttons[choice] = b
            end
            -- Blind auction: type a bid, pick main or off spec, then Bid. Shown instead of Need/Greed.
            local function submit(spec)
                safe(function()
                    local amount
                    if spec ~= "pass" then
                        amount = tonumber((bidBox:GetText() or ""):match("^%s*(%d+)%s*$") or "")
                        Check(amount, "Type your bid as a whole number of DKP")
                    end
                    self.session:Bid(amount, spec)
                    bidBox:ClearFocus()
                end,report)
            end
            bidBox = CreateFrame("EditBox",nil,popup,"InputBoxTemplate")
            bidBox:SetSize(180,36)
            bidBox:SetPoint("TOP",popup,"TOP",0,-304)
            bidBox:SetFontObject(addon.FontObject("NormalLarge"))
            bidBox:SetJustifyH("CENTER")
            bidBox:SetAutoFocus(false)
            bidBox:SetMaxLetters(6)
            -- Digits only where the client supports it; the text check below covers paste and other clients.
            if type(bidBox.SetNumeric)=="function" then pcall(bidBox.SetNumeric,bidBox,true) end
            bidBox:SetScript("OnEnterPressed",function() submit(bidSpec) end)
            bidBox:SetScript("OnEscapePressed",function() bidBox:ClearFocus() end)
            local function centred(font,y)
                local text=label(font,0,y,510)
                text:ClearAllPoints(); text:SetPoint("TOP",popup,"TOP",0,y)
                text:SetJustifyH("CENTER")
                return text
            end
            bidLabel=centred(addon.Font("Normal"),-284)
            bidLabel:SetText("Your bid (DKP)")
            bidNote=centred(addon.Font("Highlight"),-344)
            local function specChoice(spec,x,title)
                local b=CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
                b:SetSize(150,30); b:SetPoint("TOP",popup,"TOP",x,-368); b:SetText(title)
                b:SetScript("OnClick",function() bidSpec=spec; self.session:Refresh() end)
                -- The chosen spec carries the same green tick as a selected list row.
                b.tick=b:CreateTexture(nil,"OVERLAY")
                b.tick:SetSize(18,18); b.tick:SetPoint("LEFT",b,"LEFT",8,0)
                b.tick:SetTexture("Interface\\RAIDFRAME\\ReadyCheck-Ready"); b.tick:Hide()
                return b
            end
            specButton=specChoice("ms",-85,"Main spec")
            offSpecButton=specChoice("os",85,"Off spec")
            bidButton = CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
            bidButton:SetSize(150,30)
            bidButton:SetPoint("BOTTOM",-85,22)
            bidButton:SetText("Send bid")
            bidButton:SetScript("OnClick",function() submit(bidSpec) end)
            bidPassButton = CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
            bidPassButton:SetSize(150,30)
            bidPassButton:SetPoint("BOTTOM",85,22)
            bidPassButton:SetText("Pass")
            bidPassButton:SetScript("OnClick",function() submit("pass") end)
            local function setBidText(text)
                cleaning=true
                local ok,reason=pcall(bidBox.SetText,bidBox,text)
                cleaning=false
                Check(ok,reason)
                lastBid=text
            end
            -- The line under the box says what the bidder may bid, and Send bid only works for such a bid.
            bidState=function(p)
                local now=addon.Client.Clock()
                local wallet=self.session:Wallet()
                local balance=wallet and wallet.balance
                local d=self.session.bid
                local sending=d and d.open==p.open and d.status=="sending"
                local open=p.state=="open" and now<p.expires and now<p.deadline
                local amount=tonumber((bidBox:GetText() or ""):match("^%d+$") or "")
                if balance~=bidBalance then bidBalance,rejectedNote=balance,nil end
                if bidBox:GetText()~="" and (not balance or balance<p.minimum or amount and amount>balance) then
                    if balance and amount and amount>balance then
                        rejectedNote,rejectedUntil="Your DKP changed to "..balance..". Enter a new bid.",now+3
                    end
                    setBidText("")
                    amount=nil
                end
                local canBid=open and not sending and balance~=nil and balance>=p.minimum
                if canBid then bidBox:Enable()
                else bidBox:Disable(); bidBox:ClearFocus() end
                local note,warning
                if not open then
                    note=balance and ("You have "..balance.." DKP.") or ""
                elseif not balance then
                    note=wallet and wallet.missing
                        and "Your DKP is missing. Ask the Loot Master to check your registration and press Publish."
                        or "Waiting for your DKP. Ask the Loot Master to press Publish."
                elseif balance<p.minimum then
                    note,warning="You have "..balance.." DKP, below the "..p.minimum
                        .." DKP minimum. You can only Pass.",true
                elseif rejectedNote and now<rejectedUntil then
                    note,warning=rejectedNote,true
                elseif amount and amount<p.minimum then
                    note,warning="The minimum bid is "..p.minimum.." DKP.",true
                else
                    note="You have "..balance.." DKP. Bid "..p.minimum.." to "..math.min(balance,999999).."."
                end
                bidNote:SetText(note)
                if warning then bidNote:SetTextColor(1,0.35,0.3) else bidNote:SetTextColor(0.85,0.85,0.85) end
                bidButton:SetEnabled(canBid and amount~=nil and amount>=p.minimum
                    and amount<=999999 and amount<=balance)
            end
            -- Whole DKP only, and never more than the bidder has: anything else puts back the last good amount.
            bidBox:SetScript("OnTextChanged",function(box)
                if cleaning then return end
                safe(function()
                    local text=box:GetText() or ""
                    local clean=(text:gsub("^0+",""))
                    local wallet=self.session:Wallet()
                    local balance=wallet and wallet.balance
                    local problem
                    if not balance then
                        clean=""
                    elseif clean:find("%D") then
                        problem="Whole DKP only: no letters, decimals or minus signs."
                    elseif #clean>6 then
                        problem="Bids go up to 999999 DKP."
                    elseif clean~="" and balance and tonumber(clean)>balance then
                        problem=balance>=1 and ("You have "..balance.." DKP: you can't bid more than "..balance..".")
                            or ("You have "..balance.." DKP: you can only Pass.")
                    end
                    if problem then
                        clean=lastBid
                        if balance and clean~="" and tonumber(clean)>balance then clean="" end
                        rejectedNote,rejectedUntil=problem,addon.Client.Clock()+3
                    end
                    if clean~=text then setBidText(clean) end
                    lastBid=clean
                    local shown=self.session.shown
                    if shown and shown.auction then bidState(shown) end
                end,report)
            end)
            popup.bidBox,popup.specButton,popup.bidButton,popup.bidPassButton=bidBox,specButton,bidButton,bidPassButton
            popup.offSpecButton,popup.bidLabel,popup.bidNote=offSpecButton,bidLabel,bidNote
        end
        local auction = p.auction == true
        local council = p.council == true
        -- A blind auction or council item centres everything; an item offer keeps its left-aligned layout.
        local function place(region,x,y,width,anchor)
            region:ClearAllPoints()
            local point=(auction or council) and "TOP" or "TOPLEFT"
            region:SetPoint(point,anchor or popup,point,x,y)
            if width then region:SetWidth(width) end
            if region.SetJustifyH then region:SetJustifyH((auction or council) and "CENTER" or "LEFT") end
        end
        infoButton:ClearAllPoints()
        if council then
            popup:SetSize(560,400)
            itemButton:SetSize(300,96); place(itemButton,0,-18); place(icon,0,-2,nil,itemButton)
            place(itemTitle,0,-70,510); place(itemHint,0,-92,510)
            place(outcome,0,-114,510); place(details,0,-146,510)
            place(timerLabel,0,-226,510); place(hint,0,-262,510); hint:SetHeight(48)
            infoButton:SetSize(80,22); infoButton:SetPoint("TOPLEFT",16,-16)
        elseif auction then
            popup:SetSize(560,510)
            itemButton:SetSize(300,96); place(itemButton,0,-18); place(icon,0,-2,nil,itemButton)
            place(itemTitle,0,-70,510); place(itemHint,0,-92,510)
            place(outcome,0,-114,510); place(details,0,-146,510)
            place(timerValue,0,-208,160); place(timerLabel,0,-242,510); place(timerBar,0,-264)
            place(hint,0,-408,510); hint:SetHeight(36)
            infoButton:SetSize(80,22); infoButton:SetPoint("TOPLEFT",16,-16)
        else
            popup:SetSize(560,390)
            itemButton:SetSize(510,48); place(itemButton,25,-20); place(icon,0,-2,nil,itemButton)
            place(itemTitle,78,-24,440); place(itemHint,78,-50,440)
            place(outcome,25,-80,510); place(details,25,-116,510)
            place(timerLabel,25,-196,400); place(timerValue,445,-190,90); place(timerBar,25,-222)
            place(hint,25,-242,510); hint:SetHeight(48)
            infoButton:SetSize(100,22); infoButton:SetPoint("BOTTOMRIGHT",-25,62)
        end
        for _,b in pairs(buttons) do if auction or council then b:Hide() else b:Show() end end
        for _,c in ipairs({bidBox,bidLabel,bidNote,specButton,offSpecButton,bidButton,bidPassButton}) do
            if auction then c:Show() else c:Hide() end
        end
        if council and not popup.councilButtons then
            popup.councilButtons = {}
            for i, answer in ipairs({"ms","os","pass"}) do
                local b = CreateFrame("Button",nil,popup,"UIPanelButtonTemplate")
                b:SetSize(150,30)
                b:SetPoint("BOTTOM",popup,"BOTTOM",(i-2)*165,22)
                b:SetText(answer=="ms" and "Main spec" or answer=="os" and "Off spec" or "Pass")
                -- The answer the Loot Master has (or is getting) carries the green tick of a selected row.
                b.tick=b:CreateTexture(nil,"OVERLAY")
                b.tick:SetSize(18,18); b.tick:SetPoint("LEFT",b,"LEFT",8,0)
                b.tick:SetTexture("Interface\\RAIDFRAME\\ReadyCheck-Ready"); b.tick:Hide()
                b.answer = answer
                b:SetScript("OnClick",function() safe(function() self.session:Answer(answer) end,report) end)
                popup.councilButtons[i] = b
            end
        end
        for _,b in ipairs(popup.councilButtons or {}) do
            if council then b:Show() else b:Hide() end
        end
        for _,region in ipairs({timerBar,timerValue}) do
            if council then region:Hide() else region:Show() end
        end
        local now = addon.Client.Clock()
        if itemID~=p.item then hideTooltip(); itemID=p.item; requestedItem=nil; warnings={} end
        local expired=now>=p.expires
        local rolling=p.stage=="rolling"
        local final=p.stage=="awarded" or p.stage=="disenchanted"
        local itemName = "Item #" .. p.item
        local api=type(C_Item)=="table" and C_Item or {}
        local name, nameReason = Read("GetItemNameByID",api.GetItemNameByID,p.item)
        local texture, textureReason = Read("GetItemIconByID",api.GetItemIconByID,p.item)
        local cachedName=name and type(name[1])=="string" and name[1]~=""
        local cachedIcon=texture and (type(texture[1])=="number" and texture[1]>0
            or type(texture[1])=="string" and texture[1]~="")
        if cachedName then itemName=name[1] end
        if not name then warn("item-name",nameReason) end
        if not texture then warn("item-icon",textureReason) end
        if (not cachedName or not cachedIcon) and not requestedItem then
            requestedItem=true
            local loaded, reason=Read("RequestLoadItemDataByID",api.RequestLoadItemDataByID,p.item)
            if not loaded then warn("item-load",reason) end
        end
        icon:SetTexture(cachedIcon and texture[1] or "Interface\\Icons\\INV_Misc_QuestionMark")
        itemTitle:SetText(itemName)
        itemHint:SetText((not cachedName or not cachedIcon) and "Loading the item; hover the icon to see it"
            or "Hover the icon to see the item")
        if council then
            local d = self.session.answer
            local mine = d and d.session == p.session and d.open == p.open
                and (d.status == "sending" or d.status == "confirmed") and d.answer or nil
            local sending = mine and d.status == "sending"
            local expiredCouncil = now >= p.expires
            local open = p.state == "open" and not expiredCouncil
            for _, b in ipairs(popup.councilButtons) do
                addon.MarkTab(b, b.answer == mine)
                if b.answer == mine then b.tick:Show() else b.tick:Hide() end
                b:SetEnabled(open and not sending)
            end
            outcome:SetText((testing() and "TEST - " or "")
                .. (open and "PwB Loot: Council - answers open" or "PwB Loot: Council - answers closed"))
            outcome:SetTextColor(1, 0.82, 0.35)
            details:SetText("Answer main spec, off spec or pass. The officers choose who gets it and set the DKP"
                .. " cost, never more than that player has. "
                .. (p.mainSpecFirst==false and "Main and off spec compete together." or "Main spec comes before off spec."))
            timerLabel:SetText(self.session:AnswerText())
            hint:SetText(expiredCouncil and "Out of date: ask the Loot Master to press Publish."
                or open and "You can change your answer until the item is awarded. No popup? Type ms, os or pass in raid chat."
                or "Answers closed. The officers name the winner.")
            hint:SetJustifyH("CENTER")
            popup.technical = {
                "Loot Master: " .. self.session.following,
                "Sent from the Loot Master's PC, entry " .. p.revision .. ". The guild page is the official record.",
                "Item #" .. p.item,
                (p.mainSpecFirst==false and "Loot Council. Officers consider both specs together,"
                    or "PwB Loot: Council. The officers pick from main-spec answers first, then off spec,")
                    .. " and set a whole-DKP cost of 0 or more.",
                "Council popup answers are not yet tested in WoW: Forever. If your answer isn't confirmed, type"
                    .. " ms, os or pass in raid chat.",
            }
            if testing() then
                table.insert(popup.technical, 1, "GROUP TEST: throwaway test DKP. Nothing here is a live award.")
            end
            popup:Show()
            return
        end
        if auction then
            local key = p.session .. ":" .. p.open
            if auctionKey ~= key then
                auctionKey, bidSpec, lastBid, rejectedNote = key, "ms", "", nil
                bidBox:SetText("")
            end
            addon.MarkTab(specButton,bidSpec=="ms")
            addon.MarkTab(offSpecButton,bidSpec=="os")
            if bidSpec=="ms" then specButton.tick:Show(); offSpecButton.tick:Hide()
            else specButton.tick:Hide(); offSpecButton.tick:Show() end
            offSpecButton:SetText(p.profile=="pwb" and p.phase~="open" and "Off spec (flex)" or "Off spec")
            local expiredAuction = now >= p.expires
            local open = p.state == "open" and not expiredAuction and now < p.deadline
            outcome:SetText((testing() and "TEST - " or "")
                .. (open and ((p.profile=="pwb" and (p.phase=="open" and "PwB Loot: Silent bids"
                    or "PwB Loot: Silent bids (original)") or "Blind auction") .. ": bidding open")
                    or "Bidding closed"))
            outcome:SetTextColor(1, 0.82, 0.35)
            details:SetText("Minimum bid " .. p.minimum .. " DKP. The winner pays "
                .. (p.rule == "full" and "their full bid" or "the second-highest bid + 1")
                .. ". Your bid stays secret.\n" .. self.session:BidText())
            local remaining = math.max(0, p.deadline - now)
            timerValue:SetText(open and (remaining .. "s") or "--")
            timerLabel:SetText(expiredAuction and "Out of date: ask the Loot Master to press Publish"
                or p.state == "closed" and "Bidding closed"
                or now >= p.deadline and "Time's up: the Loot Master records the bids"
                or "Time to bid")
            timerBar:SetValue(open and math.min(1, remaining / p.window) or 0)
            timerBar:SetStatusBarColor(remaining <= 5 and 0.9 or 0.75, remaining <= 5 and 0.22 or 0.6, 0.2)
            hint:SetText(open and (p.profile=="pwb" and
                (p.phase=="open" and (p.mainSpecFirst==false and "Both specs compete together. Bids lock at the deadline."
                    or "Main-spec bids beat off-spec bids. Bids lock at the deadline.")
                    or p.phase=="flex" and "Main specs passed. Approved flex players may bid. All bids lock at the deadline."
                    or "Main-spec bidding. Off-spec is for approved flex after all eligible main specs pass.")
                or "Enter DKP, choose your spec, then Send bid. You can replace your bid before time runs out.")
                or "Bidding closed. The Loot Master checks the bids and names the winner.")
            hint:SetJustifyH("CENTER")
            popup.technical = {
                "Loot Master: " .. self.session.following,
                "Sent from the Loot Master's PC, entry " .. p.revision .. ". The guild page is the official record.",
                "Item #" .. p.item,
                p.profile=="pwb" and p.phase=="open" and ("Minimum "..p.minimum..", whole DKP, never above your balance. "
                    ..(p.mainSpecFirst==false and "Both specs compete together. " or "Main spec beats off spec. ")
                    .."Tied top bids /roll and the winner pays the tied bid. No bids: guild bank.")
                    or p.profile=="pwb" and "Original bids: reviewed main-spec upgrades, then designated flex. No changes after the deadline, including manual bids. Tied top bids /roll."
                    or "Blind auction: highest main-spec bid first, otherwise off spec. Equal top bids /roll. Affordable bids only; trials bid off spec.",
                "Popup bidding is not yet tested in WoW: Forever. If your bid isn't confirmed, whisper the Loot Master.",
                "Your DKP comes from the Loot Master's client; the Loot Master still checks every bid."
            }
            if testing() then
                table.insert(popup.technical, 1, "GROUP TEST: throwaway test DKP. Nothing here is a live award.")
            end
            local d = self.session.bid
            local sending = d and d.open == p.open and d.status == "sending"
            specButton:SetEnabled(open and not sending)
            offSpecButton:SetEnabled(open and not sending and (p.profile~="pwb" or p.phase=="flex" or p.phase=="open"))
            bidState(p)
            bidPassButton:SetEnabled(open and not sending)
            if not open then bidBox:ClearFocus() end
            popup:Show()
            return
        end
        hint:SetJustifyH("LEFT")
        local resultText="Waiting for choices"
        if rolling then resultText="Rolling: no winner yet"
        elseif p.stage=="disenchant" then resultText="Nobody took it: it goes to the enchanter"
        elseif p.stage=="disenchanted" then resultText="Disenchanted to: "..p.winner
        elseif p.winner then
            resultText=(final and "Awarded to: " or "Winner: ")..p.winner
                .. (p.result=="winner" and " (you)" or "")
        end
        outcome:SetText((testing() and "TEST - " or "")..resultText)
        outcome:SetTextColor(p.winner and 0.4 or 1,p.winner and 1 or 0.82,p.winner and 0.45 or 0.35)
        -- What this costs you and what you would have left, before you press anything.
        local cost=p.allowed=="need" and p.need or p.allowed=="greed" and p.greed or nil
        local price=cost and ((p.allowed=="need" and "Need" or "Greed").." costs "..cost.." DKP: you'd have "
                ..(p.balance-cost).." left"..(p.allowed=="need" and (" (priority group "..p.group.." of 5)") or ""))
            or ("Need "..p.need.." DKP, Greed "..p.greed.." DKP. You have "..p.balance
                .." DKP (priority group "..p.group.." of 5)")
        -- After the award the balance already includes any charge, so show the change, not the old estimate.
        if final then
            local yours=p.result=="winner" and p.recentItem==p.item
            price=yours and (p.recentCost>0 and ("Charged "..p.recentCost.." DKP: you now have "..p.balance.." DKP")
                    or ("No DKP charged: you have "..p.balance.." DKP"))
                or ("Not charged: you have "..p.balance.." DKP")
        end
        details:SetText(price
            .. "\nNeed won this week: "..(p.weeklyNeed and "yes (lower priority)" or "no")
            .. "\nYour choice: "..self.session:RecordedChoice()..". "..self.session:DeliveryText())
        local recentName=p.recentItem>0 and "Item #"..p.recentItem or nil
        if p.recentItem>0 then
            local recent=Read("GetItemNameByID",api.GetItemNameByID,p.recentItem)
            if recent and type(recent[1])=="string" and recent[1]~="" then recentName=recent[1] end
        end
        local remaining=math.max(0,math.min(p.expires,rolling and p.deadline or p.expires)-now)
        timerValue:SetText((rolling or p.stage=="collect") and (remaining.."s") or "--")
        local timerText=p.stage=="collect" and "Time to choose"
            or "Winner chosen: waiting for the hand-over"
        if rolling then timerText=now>=p.deadline and "Time's up: the Loot Master closes the call" or "Roll call"
        elseif p.stage=="disenchant" then timerText="Waiting for the guild enchanter"
        elseif final then timerText="Recorded by the Loot Master" end
        if expired then timerText="Out of date: ask the Loot Master to press Publish"; timerValue:SetText("--") end
        timerLabel:SetText(timerText)
        timerBar:SetValue(not expired and (rolling or p.stage=="collect") and
            math.min(1,remaining/(rolling and 30 or 90)) or 0)
        timerBar:SetStatusBarColor(remaining<=5 and 0.9 or 0.75,remaining<=5 and 0.22 or 0.6,0.2)
        local rules=p.needResolution=="confirmed3" and "Full members Need down to -100 (-200 on an item marked major upgrade), before Greed. Full members' Greed (down to -100) comes before Trial Greed (down to 0). Pending DKP is settled first. The Loot Master checks and records rolls by hand."
            or p.needResolution=="confirmed2" and "Full members Need down to -100; an item marked major upgrade may go to -200, before Greed. Trial members Greed only, down to 0. The Loot Master checks and records rolls by hand."
            or p.needResolution=="rot" and "ROT Need: listed items, may go below the floor. Order: group, then DKP, then an exact tie."
            or p.needResolution=="floor" and "Need and Greed use each member's DKP floor. A blocked Need waits until after Greed; Trial members can't Need."
            or (p.needResolution=="balance" and
                "Need: highest group, then highest DKP (least negative in group 5). Roll only when called for an exact tie. Greed is unchanged."
                or "Old item: every Need group rolls; the highest group wins. Real /roll only; the Loot Master records the scores.")
        popup.technical={
            "Loot Master: "..self.session.following,
            "Sent from the Loot Master's PC, entry "..p.revision
                ..". The guild page is the official record.",
            "Your latest award: "..(recentName and (recentName.." ("..p.recentCost.." DKP)") or "none"),
            "Item #"..p.item,
            rules
        }
        if testing() then
            table.insert(popup.technical,1,"GROUP TEST: throwaway test DKP. Nothing here is a live award.")
        end
        -- One short line for the current step; the full rule text is under Details.
        local note=final and "Award recorded by the Loot Master. The item is handed over in game; nothing is automatic."
            or p.winner and "Winner decided, not an award yet. The Loot Master hands over the item and records it."
            or p.stage=="disenchant" and "No Need or Greed winner: the item goes to the guild enchanter."
            or rolling and p.called and "You are called: press Roll 1-100 (a real /roll) before the timer ends."
            or "Choose "..(p.allowed=="greed" and "Greed" or "Need").." or Pass. The Loot Master checks that you may take it."
        if rolling and p.called and not p.safeToRoll then
            note="You joined during the roll call: tell the Loot Master your first roll. Don't roll again."
        end
        if rolling and not p.called then note="You're not called to roll. Only roll if the Loot Master calls you." end
        if expired then note="This is the last update and may be out of date. Choosing and rolling are off." end
        hint:SetText(note)
        local sending=self.session.delivery and self.session.delivery.status=="sending"
        local choice=self.session:RecordedChoice()
        local collect = p.stage=="collect" and choice=="none" and not expired and not sending
        buttons.need:SetEnabled(collect and p.allowed=="need")
        buttons.greed:SetEnabled(collect and p.allowed=="greed")
        buttons.pass:SetEnabled(not sending and not final and p.stage~="disenchant" and not expired and choice~="pass"
            and (p.stage=="collect" or choice~="none"))
        local key=p.session..":"..p.open..":"..p.round
        buttons.roll:SetEnabled(p.safeToRoll and rolling and p.called and now<p.deadline and not expired
            and not self.session.attempted[key])
        popup:Show()
    end
    local function roll()
        Check(not offline(), "TEST MODE: real /roll is disabled")
        unlocked()
        local values, reason = Read("RandomRoll",RandomRoll,1,100)
        Check(values,reason)
        report("You rolled 1-100. The Loot Master enters the result; if no roll showed in chat, tell the Loot Master.")
    end
    self.session = addon.Participation.New(status.actor,addon.Client.Clock,send,groupMember,render,roll,report,
        function() return (addon.Client.GroupCharacters()) end,
        function(character) return addon.Client.GuildMember(character) end)
    local function enable()
        Check(not offline(), "TEST MODE: popup communication is disabled")
        Check(status.canWrite and ledger, "Readable interface/identity/clock and a valid local database are required")
        unlocked()
        Check(type(C_ChatInfo.SendAddonMessage)=="function", "SendAddonMessage unavailable")
        local registered, reason = Read("RegisterAddonMessagePrefix",C_ChatInfo.RegisterAddonMessagePrefix,
            activePrefix())
        Check(registered,reason)
        Check(registered[1]==0 or registered[1]==1, "Addon message prefix registration failed")
        Check(addon.SafeRegisterEvent(frame,"CHAT_MSG_ADDON","popup transport"),
            "Popup transport event is unavailable; use the local/manual Loot Master workflow")
        self.enabled = true
    end
    function self:Stop()
        self.enabled,self.queue=false,{}
        self.sentState,self.chunks={},{}
        self.controlStreak=0
        frame:UnregisterEvent("CHAT_MSG_ADDON")
        self.session:Off()
    end
    function self:Command(command)
        if offline() and (command=="host" or command=="publish"
            or command:sub(1,7)=="follow|" or command:sub(1,7)=="invite|") then
            Check(false, "TEST MODE: popup communication is disabled; use manual fictional choices and scores")
        end
        if command=="host" then
            enable()
            self.queue={}
            self.sentState={}
            self.chunks,self.controlStreak={},0
            self.session:Host(ledger)
            report("Popup host enabled. Invite verified group characters, await choices, then Start call. Native transport UNVERIFIED.")
            return true
        elseif command:sub(1,7)=="follow|" then
            local character=command:sub(8)
            Check(not character:find("|",1,true), "Use follow|LOOT MASTER'S FULL NAME")
            character=addon.Client.SenderName(character) or character
            enable()
            self.session:Follow(character)
            self.queue={}
            self.sentState={}
            self.chunks,self.controlStreak={},0
            report("Following "..character..". LM must use this client's exact full character name for invitations.")
            return true
        elseif command=="networkoff" then
            self:Stop()
            report("Popups are off; your records are unchanged.")
            return true
        elseif command=="publish" then
            if #self.queue==0 then self.sentState={}; self.session:ResendBalances() end
            self.session:Publish()
            report("Current popup status queued; this is not proof of receipt. Check recorded responses before Start call.")
            return true
        elseif command:sub(1,7)=="invite|" then
            local fields={}
            for value in (command.."|"):gmatch("(.-)|") do fields[#fields+1]=value end
            Check(#fields==5, "Use invite|Character|need-or-greed|checker-or--|eligibility evidence")
            self.session:Invite(fields[2],fields[3],fields[4]~="-" and fields[4] or nil,fields[5])
            report("Eligibility offer journaled and popup queued. Await the player's recorded choice.")
            return true
        end
        return false
    end
    frame:SetScript("OnEvent",function(_,event,prefix,message,channel,sender)
        if not self.enabled or offline() then return end
        safe(function()
            if event~="CHAT_MSG_ADDON" then return end
            if type(issecretvalue)=="function" then
                Check(not issecretvalue(prefix), "Secret addon prefix ignored")
            end
            if prefix~=activePrefix() then return end
            if type(issecretvalue)=="function" then
                for i = 1, 3 do
                    local value=select(i,message,channel,sender)
                    Check(not issecretvalue(value), "Secret addon message ignored; use manual LM entry")
                end
            end
            local group=channel=="RAID" or channel=="PARTY" or channel=="INSTANCE_CHAT"
            if channel~="WHISPER" and not group then return end
            Check(type(sender)=="string" and #sender<=120 and not sender:find("[%c|]"),
                "Malformed addon sender")
            Check(type(message)=="string","Malformed popup packet")
            local who=addon.Client.SenderName(sender) or sender
            -- Only the Loot Master's blind-auction notice and DKP list travel on the group channel; they are
            -- never split into chunks, and the Loot Master ignores their own copy.
            if group and (not message:match("^4|[BCD]|") or who==status.actor) then return end
            if not self.session.ledger and who~=self.session.following then return end
            if not groupMember(sender) then return end
            local complete=reassemble(who,message)
            if complete then self.session:Receive(who,complete) end
        end,report)
    end)
    local elapsed=0
    frame:SetScript("OnUpdate",function(_,delta)
        if not self.enabled or offline() then return end
        elapsed=elapsed+delta
        safe(function() self.session:Tick() end,report)
        local now=addon.Client.Clock()
        for key,pending in pairs(self.chunks) do
            if now>pending.expires then
                self.chunks[key]=nil
                report("Incomplete popup expired; no choice or award was assumed. Ask the Loot Master to Publish again.")
            end
        end
        if elapsed>=1.1 then
            elapsed=0
            if #self.queue>0 then
                local index=1
                if (self.controlStreak or 0)<3 then
                    for i,queued in ipairs(self.queue) do
                        if queued.control then index=i; break end
                    end
                else
                    for i,queued in ipairs(self.queue) do
                        if not queued.control then index=i; break end
                    end
                end
                local packet=table.remove(self.queue,index)
                self.controlStreak=packet.control and (self.controlStreak or 0)+1 or 0
                local held=false
                local sent=safe(function()
                    if packet.kind=="R" then
                        local d=self.session.delivery
                        if not d or d.status~="sending" or not self.session.current
                            or self.session.current.open~=d.open then return end
                        local expected=table.concat({"4","R",d.session,d.open,d.choice,d.sequence},"|")
                        if packet.source~=expected then return end
                    elseif packet.kind=="Q" then
                        -- Only the newest bid still waiting for the Loot Master goes out.
                        local d=self.session.bid
                        if not d or d.status~="sending" then return end
                        local expected=table.concat({"4","Q",d.session,d.open,d.amount,d.spec,d.sequence},"|")
                        if packet.source~=expected then return end
                    elseif packet.kind=="M" then
                        -- Only the newest council answer still waiting for the Loot Master goes out.
                        local d=self.session.answer
                        if not d or d.status~="sending" then return end
                        local expected=table.concat({"4","M",d.session,d.open,d.answer,d.sequence},"|")
                        if packet.source~=expected then return end
                    end
                    if HELD[packet.kind] then
                        local blocked=blockedBy()
                        local current=addon.Client.Clock()
                        packet.first=packet.first or current
                        if blocked and current-packet.first<HOLD then
                            table.insert(self.queue,index,packet)
                            held=true
                            if not self.session.holding then
                                self.session.holding=true
                                report("The game is holding addon messages for now ("..blocked
                                    .."); council messages wait up to a minute.")
                            end
                            return
                        end
                        self.session.holding=nil
                        Check(not blocked,"The game held addon messages for a minute ("..tostring(blocked)
                            .."); council message not sent. Type ms, os or pass in raid chat instead")
                    end
                    local lockdown = Read("InChatMessagingLockdown",
                        type(C_ChatInfo) == "table" and C_ChatInfo.InChatMessagingLockdown)
                    if lockdown and lockdown[1] == true and retryResponse(packet, "chat lockdown") then return end
                    unlocked()
                    local channel, target = "WHISPER", packet.target
                    if packet.target == false then
                        channel, target = groupChannel(), nil
                    else
                        Check(groupMember(packet.target),"Recipient left group; delivery stopped")
                    end
                    local values,reason=Read("SendAddonMessage",C_ChatInfo.SendAddonMessage,
                        activePrefix(),packet.message,channel,target)
                    Check(values,reason)
                    if values[1] ~= 0 and transientResult(values[1])
                        and retryResponse(packet, "addon-message throttle") then return end
                    Check(values[1]==0,"Popup delivery failed (code "..tostring(values[1]).."); receipt is not confirmed. Check client/account restrictions; tell the LM your choice/observed roll and have it recorded manually")
                    if packet.state and packet.single then self.sentState[packet.stateKey]=packet.source end
                end,report)
                if held then sent=true end
                if not sent and packet.kind=="R" and self.session.delivery then
                    self.session.delivery.status="failed"
                end
                local bid=self.session.bid
                if not sent and packet.kind=="Q" and bid and bid.status=="sending" then
                    bid.status="failed"
                end
                local answer=self.session.answer
                if not sent and packet.kind=="M" and answer and answer.status=="sending" then
                    answer.status="failed"
                end
            end
        end
        if popup and popup:IsShown() and self.session.shown then
            safe(function() render(self.session.shown) end,report)
        end
    end)
    if ledger and ledger.dispatcher then
        ledger.dispatcher:Subscribe(function()
            if self.enabled and self.session.ledger then self.session:Publish() end
        end)
    end
    return self
end

addon.ParticipationUI = Network
