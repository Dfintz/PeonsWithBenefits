-- SPDX-License-Identifier: Apache-2.0
-- Separate guild discovery prefix. Only a short notice is broadcast; requests, pages and
-- acknowledgements are whispers. This adapter never calls Execute/AppendVerified.
local _,addon=...
local M,Wire,Client=addon.MemberView,addon.Wire,addon.Client
local PREFIX="CDKPMV1"
local function unavailable() return nil,"Messaging unavailable or restricted. Ask for the recorder's exact name or the published guild page." end
local function messaging()
    if type(issecretvalue)~="function" or type(C_ChatInfo)~="table" or type(C_ChatInfo.SendAddonMessage)~="function" then return false end
    for _,n in ipairs({"AreOutgoingAddonChatMessagesRestricted","InChatMessagingLockdown"}) do
        local row=Client.Read(n,C_ChatInfo[n])
        if not row or row[1]~=false then return false end
    end
    return true
end
function M:Attach(ledger,client,network,report)
    local frame=CreateFrame("Frame")
    local queue,serial,elapsed,registered={},0,0,false
    local store=network.live.store.memberView or {}
    network.live.store.memberView=store
    local function guild()
        if ledger.guildLock then return nil end
        local k=Client.GuildKey()
        if k and k==ledger.guildKey then return k end
    end
    local function practice() return ledger.practice~=nil or network.test~=nil end
    local function canServe()
        local sync,s=network.live,ledger.state
        return not practice() and not ledger.guildLock and sync.store.mode=="host" and not sync.blocked
            and sync:HasSeed() and s.config and (s.writer and sync:IsWriter(client.actor)
            or not s.writer and addon.Rules.RoleSource(s,client.actor,"leader")~=nil)
    end
    local cached
    local function source(base,previous)
        if not canServe() or not guild() then return nil,"busy" end
        local chain=network.live.chain
        if not chain:Ready() then return nil,"busy" end
        local n=#ledger.database.events
        if base and base>n then return nil,"stale" end
        if base and base>0 and previous~=chain:HeadAt(base) then return nil,"conflict" end
        local receipt=type(CappedDKP_UI)=="table" and CappedDKP_UI.snapshotCheck
        local head=chain:Head()
        if cached and cached.head==head and cached.receipt==receipt then return cached.view end
        local approved
        if type(receipt)=="table" and receipt.version==1 and receipt.events==n
            and type(receipt.revision)=="string" and #receipt.revision==40 and not receipt.revision:find("[^a-f0-9]")
            and type(receipt.actor)=="string" and receipt.actor:find("%S") and not receipt.actor:find("[%c|]")
            and type(receipt.checkedAt)=="number" and receipt.checkedAt>=0 and receipt.checkedAt<4e9
            and receipt.checkedAt==math.floor(receipt.checkedAt)
            and type(receipt.sha256)=="string" and addon.Snapshot then
            local ok,id=pcall(addon.Snapshot.Identity,ledger)
            if ok and id.events==n and receipt.sha256==id.sha256 then approved=receipt.revision end
        end
        local v=M.Project(ledger,ledger.guildKey,head,approved)
        cached={view=v,head=head,receipt=receipt}
        return v
    end
    local function register()
        if registered then return true end
        if practice() or not messaging() then return unavailable() end
        local row=Client.Read("RegisterAddonMessagePrefix",C_ChatInfo.RegisterAddonMessagePrefix,PREFIX)
        registered=not not (row and (row[1]==0 or row[1]==1) and addon.SafeRegisterEvent(frame,"CHAT_MSG_ADDON","member view"))
        if not registered then return unavailable() end
        return true
    end
    local engine
    local function send(to,text)
        if not register() or not messaging() then return unavailable() end
        local msg=Wire.Unpack(text)
        if not msg or not to and msg.t~="notice" then return nil,"Only recorder notices may be broadcast." end
        serial=serial+1
        local parts=Wire.Split(text,Wire.Token("V",serial,Client.Clock()))
        if #queue+#parts>96 then return nil,"Member view queue is full; retry shortly." end
        for _,part in ipairs(parts) do
            queue[#queue+1]={to=to,gk=msg.gk,generation=engine.generation,t=msg.t,s=part}
        end
        return true
    end
    engine=M.New({me=client.actor,guild=guild,member=Client.GuildMember,practice=practice,immutable=true,
        clock=Client.Clock,store=store,source=source,canServe=canServe,send=send})
    self.engine=engine
    local assembler=Wire.Assembler(Client.Clock,{perSender=2,capacity=8,idle=15,lifetime=30})
    local rates,rateAt,seen,total={},0,0,0
    local function readable(...)
        for i=1,select("#",...) do
            local value=select(i,...)
            local ok,hidden=pcall(issecretvalue,value)
            if not ok or hidden then return false end
        end
        return true
    end
    frame:SetScript("OnEvent",function(_,event,prefix,packet,channel,sender)
        if event~="CHAT_MSG_ADDON" or practice() or type(issecretvalue)~="function" then return end
        if not readable(prefix,packet,channel,sender) or prefix~=PREFIX
            or type(sender)~="string" or #sender>64 or sender:find("[%c|]") then return end
        if channel~="GUILD" and channel~="WHISPER" then return end
        local from=Client.SenderName(sender)
        if not from or from==client.actor or not guild() or Client.GuildMember(from)~=true then return end
        if not Wire.Classify(packet) then return end
        if channel=="GUILD" and packet:sub(1,1)~="{" then return end
        if channel=="WHISPER" and not canServe() and store.recorder~=from then return end
        local now=Client.Clock()
        if now-rateAt>=10 or now<rateAt then rates,seen,total,rateAt={},0,0,now end
        if not rates[from] then if seen>=80 then return end; seen=seen+1; rates[from]=0 end
        rates[from],total=rates[from]+1,total+1
        if rates[from]>30 or total>180 then return end
        local text=assembler:Feed(from,packet)
        if not text then return end
        local msg=Wire.Unpack(text,{bytes=2400,nodes=36,depth=3})
        if msg then engine:Receive(from,channel,msg) end
    end)
    local active,nextRegister=nil,0
    local function tick()
        local k=engine:Scope()
        if k~=active or not k then
            if not k then queue={} end
            cached,active=nil,k
            assembler:Reset()
        end
        if not k then return end
        local now=Client.Clock()
        if not registered and now>=nextRegister then nextRegister=now+30; register() end
        engine:Tick()
        local p=table.remove(queue,1)
        if not p or p.gk~=k or p.generation~=engine.generation or p.to and Client.GuildMember(p.to)~=true then return end
        if (p.t=="page" or p.t=="notice" or p.t=="refused") and not canServe() then return end
        if (p.t=="get" or p.t=="ack") and p.to~=store.recorder then return end
        if not messaging() then engine.text="Messaging restricted. Cached data is not current; use the published page."; return end
        local row=Client.Read("SendAddonMessage",C_ChatInfo.SendAddonMessage,PREFIX,p.s,p.to and "WHISPER" or "GUILD",p.to)
        if not row or row[1]~=0 then
            engine.text=p.t=="notice" and "Guild notice not sent. Retry Host & announce or give members your exact name."
                or "Member message not sent. Check the recorder name or refresh; no delivery assumed."
        elseif p.t=="notice" then
            engine.text="Game accepted the recorder notice; guild delivery is not confirmed. Members can join by exact name."
        end
    end
    active=engine:Scope()
    frame:SetScript("OnUpdate",function(_,delta)
        elapsed=elapsed+(delta or 0)
        if elapsed<0.5 then return end
        elapsed=0
        local ok=pcall(tick)
        if not ok then engine.text="Member messaging unavailable; previous complete view preserved." end
        if self.window and self.window:IsShown() then self.render() end
    end)
    self.host=function()
        if practice() or not guild() or not network.live:HasSeed() then return nil,"Live guild setup required." end
        local ok,why=pcall(function() network:Enable(); network.live:Host() end)
        if not ok then return nil,tostring(why)..". Retry Host & announce in Member view; do not create a new journal." end
        return engine:Advertise()
    end

    function M:HostAndAdvertise()
        if self.host then return self.host() end
        return nil,"Open Member view on the recorder and retry Host & announce. Do not create a new journal."
    end
    register()
end

function M:Show()
    if self.window then addon.FocusWindow(self.window); self.render(); return true end
    local f=CreateFrame("Frame","CappedDKPMemberView",UIParent,"BackdropTemplate")
    self.window=f
    f:SetSize(640,530); f:SetPoint("CENTER"); f:SetClampedToScreen(true); f:EnableMouse(true)
    addon.MajorWindow(f)
    if type(UISpecialFrames)=="table" then UISpecialFrames[#UISpecialFrames+1]="CappedDKPMemberView" end
    local title=f:CreateFontString(nil,"OVERLAY",addon.Font("NormalLarge"))
    title:SetPoint("TOPLEFT",22,-20); title:SetText("Read-only guild view")
    local intro=f:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
    intro:SetPoint("TOPLEFT",22,-49); intro:SetWidth(596); intro:SetJustifyH("LEFT")
    intro:SetText("Ask your guild who records loot. Enter their exact character name below. Joining trusts this recorder for the member view only.")
    local input=CreateFrame("EditBox",nil,f,"InputBoxTemplate")
    input:SetPoint("TOPLEFT",26,-97); input:SetSize(202,28); input:SetAutoFocus(false); input:SetMaxLetters(64)
    local errorText
    local function act(callback)
        local ok,result,why=pcall(callback)
        errorText=not ok and tostring(result) or not result and tostring(why or "Unavailable.") or nil
        self.render()
    end
    local function button(label,x,y,w,fn)
        local b=CreateFrame("Button",nil,f,"UIPanelButtonTemplate")
        b:SetSize(w,27); b:SetPoint("TOPLEFT",x,y); b:SetText(label); b:SetScript("OnClick",fn)
    end
    button("Trust & join",238,-97,108,function() act(function() return self:Join(Client.SenderName(input:GetText())) end) end)
    button("Refresh",352,-97,84,function() act(function() return self:Refresh() end) end)
    button("Host & announce",442,-97,168,function() act(function() return self.host() end) end)
    button("Use noticed name",26,-131,180,function()
        local noticed=self:Status().notice
        errorText=not noticed and "No current guild notice. Ask your recorder for their exact character name." or nil
        if noticed then input:SetText(noticed) end
        self.render()
    end)
    button("Close",536,-14,75,function() f:Hide() end)
    local scroll=addon.ScrollArea(f)
    scroll:SetPoint("TOPLEFT",24,-170); scroll:SetPoint("BOTTOMRIGHT",-24,22)
    local child=CreateFrame("Frame",nil,scroll); child:SetWidth(562); scroll:SetScrollChild(child)
    local body=child:CreateFontString(nil,"OVERLAY",addon.Font("Highlight"))
    body:SetPoint("TOPLEFT"); body:SetWidth(558); body:SetJustifyH("LEFT"); body:SetJustifyV("TOP"); body:SetWordWrap(true)
    local last,priorView,priorStatus,priorNotice,priorError,priorRecorder
    self.render=function()
        local status=self:Status()
        local v=status.view
        if priorView==v and priorStatus==status.text and priorNotice==status.notice and priorError==errorText
            and priorRecorder==status.recorder then return end
        priorView,priorStatus,priorNotice,priorError,priorRecorder=v,status.text,status.notice,errorText,status.recorder
        local lines={status.text}
        if errorText then lines[#lines+1]=errorText end
        if status.notice then lines[#lines+1]="Recorder notice (not trusted automatically): "..status.notice end
        if status.recorder then lines[#lines+1]="Trusted recorder: "..status.recorder end
        if v then
            lines[#lines+1]="Cached from "..status.from.." at "..addon.FormatTime(status.received)..". A newer revision may exist."
            lines[#lines+1]="Revision "..v.revision.." | "..addon.Rulesets.MODE_NAMES[v.method]
                ..(v.trackDKP and " | DKP tracked" or " | Counts only")
            lines[#lines+1]=v.approved and ("Recorder matched the supplied reviewed revision "..v.approved.."; not checked online.")
                or "Working recorder copy; not matched to an approved GitHub revision."
            for _,k in ipairs(addon.Rulesets.OPTION_ORDER) do
                if v.rules[k]~=nil then lines[#lines+1]=addon.Rulesets.OPTION_FIELDS[k][1]..": "..tostring(v.rules[k]) end
            end
            lines[#lines+1]="Standings"
            for _,r in ipairs(v.standings) do
                lines[#lines+1]=r.name..": "..r.items.." items, "..r.bosses.." bosses"
                    ..(v.trackDKP and (", "..r.balance.." DKP ("..r.earned.." received, "..r.spent.." spent)") or "")
            end
            lines[#lines+1]="Latest awards"
            for _,r in ipairs(v.awards) do lines[#lines+1]="#"..r.id.."  Item "..r.item.." to "..r.name end
        else lines[#lines+1]="No complete view cached for this guild." end
        local text=table.concat(lines,"\n")
        if text~=last then
            last=text; body:SetText(text)
            child:SetHeight(math.max(50,(body.GetStringHeight and body:GetStringHeight() or #lines*20)+20))
        end
    end
    self.render(); addon.FocusWindow(f); return true
end
