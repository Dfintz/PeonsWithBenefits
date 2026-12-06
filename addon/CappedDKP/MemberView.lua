-- SPDX-License-Identifier: Apache-2.0
-- A member pulls a public read model, not a Ledger. Only an explicitly chosen, roster-verified
-- sender can replace a complete view. Hashes detect corruption/conflicts, not sender authenticity.
local _, addon = ...
local M, Engine, Wire = {}, {}, addon.Wire
Engine.__index = Engine
local PAGE, PAGES, ROWS, AWARDS, RETRY = 800, 120, 512, 40, 20
local REFRESH = 300
local EMPTY = "Read-only guild view. Choose a recorder you trust; verify their name with your guild."
local function key(v) return type(v)=="string" and #v<=25 and v:match("^club:[1-9]%d*$") end
local function name(v)
    return type(v)=="string" and #v<=64 and v:find("%S") and not v:find("[^%w\128-\255 '%-]")
end
local function int(n,lo,hi) return type(n)=="number" and n>=lo and n<=hi and n==math.floor(n) end
local function hex(v,n) return type(v)=="string" and #v==n and not v:find("[^a-f0-9]") end
local function only(t, allowed)
    if type(t)~="table" then return false end
    for k in pairs(t) do if not allowed[k] then return false end end
    return true
end
local function list(t,max,fn)
    if type(t)~="table" or #t>max then return false end
    local count=0
    for k,v in pairs(t) do
        if not int(k,1,#t) or not fn(v) then return false end
        count=count+1
    end
    return count==#t
end
local viewFields={guildKey=true,head=true,revision=true,method=true,trackDKP=true,approved=true,rules=true,standings=true,awards=true}
local rowFields={name=true,bosses=true,items=true,balance=true,earned=true,spent=true}
local awardFields={id=true,item=true,name=true}
local function visibleRule(method,track,k)
    if not track then return k=="mainSpecFirst" end
    if k=="minimum" or k=="window" then return method=="bids" end
    if k:match("Need$") or k:match("Greed$") then return method=="capped" end
    if k=="resistanceCost" then return method~="capped" end
    return true
end
local function valid(v)
    if not only(v,viewFields) or not key(v.guildKey) or not int(v.revision,1,1e7)
        or not hex(v.head,64) or not addon.Rulesets.MODE_NAMES[v.method] or type(v.trackDKP)~="boolean"
        or (not v.trackDKP and v.method~="council") or v.approved~=nil and not hex(v.approved,40)
        or type(v.rules)~="table" then return false end
    for k,value in pairs(v.rules) do
        local def=addon.Rulesets.OPTION_FIELDS[k]
        if not def or not visibleRule(v.method,v.trackDKP,k) or
            (def[2] and not int(value,def[2],def[3])) or (not def[2] and type(value)~="boolean") then return false end
    end
    local names,ids={},{}
    return list(v.standings,ROWS,function(row)
        if not only(row,rowFields) or not name(row.name) or names[row.name] or not int(row.bosses,0,1e7)
            or not int(row.items,0,1e7) then return false end
        names[row.name]=true
        for _,field in ipairs({"balance","earned","spent"}) do
            if v.trackDKP and not int(row[field],-1e12,1e12) or not v.trackDKP and row[field]~=nil then return false end
        end
        return true
    end) and list(v.awards,AWARDS,function(row)
        if not only(row,awardFields) or not name(row.name) or not int(row.id,1,v.revision)
            or ids[row.id] or not int(row.item,1,1e9) then return false end
        ids[row.id]=true
        return true
    end)
end

-- Deliberately use character names, not account IDs or arbitrary event fields. In particular,
-- per-player response counts are private even after a council award.
function M.Project(ledger, guild, head, approved)
    local s=ledger.state
    local c=s.config
    if ledger.practice or ledger.guildLock or not key(guild) or ledger.guildKey~=guild
        or not c or c.guildKey~=guild or not hex(head,64) then return nil end
    local v={guildKey=guild,revision=#ledger.database.events,head=head,approved=approved,
        method=c.profile.mode,trackDKP=addon.Rulesets.TracksDKP(s),rules={},standings={},awards={}}
    for k in pairs(addon.Rulesets.OPTION_FIELDS) do
        if visibleRule(v.method,v.trackDKP,k) then v.rules[k]=c.profile.options[k] end
    end
    local latest,items={},{}
    for id,award in pairs(s.awards) do
        local a=s.accounts[award.account]
        if a and name(a.membershipCharacter) and not award.reversed and award.mode~="disenchant" then
            items[award.account]=(items[award.account] or 0)+1
            if #latest<AWARDS or id>latest[#latest].id then
                local i=#latest+1
                while i>1 and latest[i-1].id<id do latest[i]=latest[i-1]; i=i-1 end
                latest[i]={id=id,item=award.item,name=a.membershipCharacter}
                latest[AWARDS+1]=nil
            end
        end
    end
    v.awards=latest
    for id,a in pairs(s.accounts) do
        if not a.departed then
            if #v.standings>=ROWS then return nil,"Guild standings exceed the view limit; use the published page." end
            local counts=s.memberCounts and s.memberCounts[id]
            local row={name=a.membershipCharacter,items=items[id] or 0,bosses=counts and counts.bosses or 0}
            if not name(row.name) then return nil,"Member character name unavailable." end
            if v.trackDKP then row.balance,row.earned,row.spent=addon.Rules.Balance(a),a.points.received,a.points.spent end
            v.standings[#v.standings+1]=row
        end
    end
    table.sort(v.standings,function(a,b) return a.name<b.name end)
    if valid(v) then return v end
end

function M.Sanitize(raw)
    if type(raw)~="table" or not key(raw.guildKey) or not name(raw.recorder) then return {} end
    local store={guildKey=raw.guildKey,recorder=raw.recorder}
    if valid(raw.view) and raw.view.guildKey==store.guildKey and name(raw.from)
        and int(raw.received,0,4e9) then
        local ok,text=pcall(Wire.Encode,raw.view)
        if ok and #text<=PAGE*PAGES then store.view,store.received,store.from=addon.Copy(raw.view),raw.received,raw.from end
    end
    return store
end

function M.New(o)
    return setmetatable({o=o,store=o.store,serving={},serial=0,text=EMPTY},Engine)
end
function Engine:Scope()
    local k=not self.o.practice() and self.o.guild()
    if not key(k) then k=nil end
    if k~=self.active then
        self.generation=(self.generation or 0)+1
        self.pending,self.acked,self.notice,self.serving,self.text,self.nextRefresh=nil,nil,nil,{},EMPTY,nil
        self.encoded=nil
        self.active=k
    end
    return k
end
function Engine:Status()
    local k=self:Scope()
    if not k then return {text="Read-only view unavailable: verify your live guild (not practice)."} end
    local s=self.store
    local view=k==s.guildKey and s.view or nil
    local text=view and self.text==EMPTY and "Showing the last complete cached view; refresh to check the recorder." or self.text
    return {text=text,notice=self.notice,recorder=k==s.guildKey and s.recorder or nil,view=view,
        received=view and s.received or nil,from=view and s.from or nil}
end
function Engine:HasJoined(guild)
    return not not (key(guild) and self:Scope()==guild and self.store.guildKey==guild and name(self.store.recorder))
end
function Engine:Send(to,kind,payload)
    local k=self:Scope()
    if not k then return nil,"Verify your guild first." end
    payload.gk,payload.mv=k,1
    local ok,sent,reason=pcall(self.o.send,to,Wire.Pack(kind,payload))
    if ok and sent then return true end
    return nil,ok and (reason or "Messaging unavailable.") or tostring(sent)
end
function Engine:Advertise()
    local k=self:Scope()
    if not k or not self.o.source then return nil,"Only the active guild recorder may announce." end
    if self.o.canServe then
        if not self.o.canServe() then return nil,"Use Host & announce on the guild recorder." end
    else
        local v=self.o.source()
        if not v or v.guildKey~=k or not valid(v) then return nil,"Only the active guild recorder may announce." end
    end
    local ok,reason=self:Send(nil,"notice",{})
    self.text=ok and "Recorder notice queued; guild delivery is not confirmed. Members must explicitly join."
        or "Guild notice unavailable. Retry Host & announce or give members your exact character name."
    return ok,reason
end
function Engine:Join(recorder)
    local k=self:Scope()
    if not k or not name(recorder) or recorder==self.o.me or self.o.member(recorder)~=true then
        return nil,"Use an exact guild character name and a verified, fresh guild roster."
    end
    if k~=self.store.guildKey then self.store.view,self.store.from,self.store.received=nil,nil,nil end
    self.store.guildKey,self.store.recorder=k,recorder
    return self:Refresh()
end
local function request(self)
    local p=self.pending
    p.when=self.o.clock()
    local old=self.store.view
    return self:Send(self.store.recorder,"get",{id=p.id,i=p.i,base=old and old.revision or 0,h=old and old.head or nil})
end
function Engine:Refresh()
    local k=self:Scope()
    if not k or self.store.guildKey~=k or not name(self.store.recorder) then return nil,"Join a trusted recorder first." end
    if self.o.member(self.store.recorder)~=true then return nil,"Waiting for a verified guild roster; refresh again." end
    self.serial=self.serial+1
    self.nextRefresh=self.o.clock()+REFRESH
    self.pending={id=Wire.Token("M",self.serial,self.o.clock()),i=1,parts={},tries=0}
    self.text="Requesting a fresh view from "..self.store.recorder.."; any cached view stays readable."
    local ok,why=request(self)
    if not ok then self.text="Waiting to retry: "..tostring(why) end
    return ok,why
end

local reasons={busy="Recorder busy or unavailable; refresh again.",stale="Stale recorder revision; cache preserved.",
    conflict="Journal conflict; cache preserved. Verify the reviewed copy with an officer.",
    limit="View unavailable or exceeds the safe transfer limit; use the published page."}
local function serve(self,from,m)
    if not self.o.source or not int(m.base,0,1e7) or (m.base>0 and not hex(m.h,64)) then return end
    local now=self.o.clock()
    local job=self.serving[from]
    if not job or m.id~=job.id then
        -- A recorder reload drops its page cursor. Let the member retry from page one.
        if m.i~=1 then return self:Send(from,"refused",{id=m.id,why="busy"}) end
        local total=0
        for person,j in pairs(self.serving) do
            if now-j.at>90 then self.serving[person]=nil else total=total+1 end
        end
        if total>=8 and not job then return self:Send(from,"refused",{id=m.id,why="busy"}) end
        local v,why=self.o.source(m.base,m.h)
        if not v or v.guildKey~=self.active or not valid(v) then
            return self:Send(from,"refused",{id=m.id,why=reasons[why] and why or "limit"})
        end
        if v.revision<m.base or (v.revision==m.base and v.head~=m.h) then
            return self:Send(from,"refused",{id=m.id,why=v.revision<m.base and "stale" or "conflict"})
        end
        local encoded=self.encoded
        if not encoded or encoded.view~=v then
            local text=Wire.Encode(v)
            local max=addon.SHA256Fast and PAGE*PAGES or 32768
            if #text>max then return self:Send(from,"refused",{id=m.id,why="limit"}) end
            encoded={view=v,body=text,n=math.ceil(#text/PAGE),digest=addon.SHA256(text)}
            if self.o.immutable then self.encoded=encoded end
        end
        job={id=m.id,body=encoded.body,n=encoded.n,digest=encoded.digest,last=0,at=now,tries=0}
        self.serving[from]=job
    end
    if m.i>job.n or m.i>job.last+1 or m.i<job.last then return end
    job.last,job.at=m.i,now
    return self:Send(from,"page",{id=job.id,i=m.i,n=job.n,d=job.digest,s=job.body:sub((m.i-1)*PAGE+1,m.i*PAGE)})
end
local msgFields={
    notice={},get={id=true,i=true,base=true,h=true},page={id=true,i=true,n=true,d=true,s=true},
    refused={id=true,why=true},ack={id=true,d=true}}
for _,f in pairs(msgFields) do f.t,f.v,f.mv,f.gk=true,true,true,true end
function Engine:Receive(from,channel,m)
    local k=self:Scope()
    if not k or not name(from) or from==self.o.me or type(m)~="table" or m.gk~=k or m.mv~=1 or m.v~=Wire.VERSION
        or not msgFields[m.t] or not only(m,msgFields[m.t]) or self.o.member(from)~=true then return end
    if m.t=="notice" then
        if channel=="GUILD" then self.notice,self.noticeAt=from,self.o.clock() end
        return
    end
    if channel~="WHISPER" or type(m.id)~="string" or #m.id~=8 or not m.id:match("^M%x+$") then return end
    if m.t=="get" or m.t=="ack" then
        if self.o.canServe and not self.o.canServe() then self.serving={}; return end
        if m.t=="get" then
            if int(m.i,1,PAGES) then serve(self,from,m) end
        else
            local job=self.serving[from]
            if job and job.id==m.id and job.last==job.n and job.digest==m.d then
                self.serving[from]=nil; self.text=from.." acknowledged the complete member view."
            end
        end
        return
    end
    if self.store.guildKey~=k or self.store.recorder~=from then return end
    local p=self.pending
    if not p or p.id~=m.id then
        local ack=self.acked
        if ack and m.t=="page" and m.id==ack.id and m.i==ack.n and m.d==ack.d and self.o.clock()-ack.at<=90 then
            self:Send(from,"ack",{id=m.id,d=m.d})
        end
        return
    end
    if m.t=="refused" and reasons[m.why] then
        self.text,self.pending=reasons[m.why],nil
        if m.why=="busy" then self.nextRefresh=self.o.clock()+RETRY; self.text="Recorder busy. Retrying in 20 seconds." end
        return
    end
    if m.t~="page" or not int(m.n,1,PAGES) or m.i~=p.i or m.i>m.n or not hex(m.d,64)
        or type(m.s)~="string" or #m.s<1 or #m.s>PAGE or (m.i<m.n and #m.s~=PAGE) then return end
    if p.d and (m.d~=p.d or m.n~=p.n) then self.text,self.pending=reasons.conflict,nil; return end
    p.parts[m.i],p.d,p.n,p.tries=m.s,m.d,m.n,0
    if m.i<m.n then
        p.i=p.i+1
        self.text="Receiving page "..p.i.." of "..m.n.."; previous complete view preserved."
        request(self); return
    end
    self.pending=nil
    local text=table.concat(p.parts)
    local v=Wire.Decode(text,{bytes=PAGE*PAGES,depth=5,nodes=14000})
    if addon.SHA256(text)~=p.d or not valid(v) or Wire.Encode(v)~=text or v.guildKey~=k then
        self.text="Invalid projection; previous complete view preserved."; return
    end
    local old=self.store.view
    if old and old.revision>v.revision then self.text=reasons.stale; return end
    if old and old.revision==v.revision then
        local a,b=v.approved,old.approved
        v.approved=b
        local same=Wire.Encode(old)==Wire.Encode(v)
        v.approved=a or (self.store.from==from and b or nil)
        if not same or a and b and a~=b then self.text=reasons.conflict; return end
    end
    self.store.view,self.store.from,self.store.received=v,from,self.o.clock()
    self.nextRefresh=self.store.received+REFRESH
    self.text="Received revision "..v.revision.." from "..from.."."
    self.acked={id=m.id,n=m.n,d=m.d,at=self.o.clock()}
    self:Send(from,"ack",{id=m.id,d=m.d})
end
function Engine:Tick()
    if not self:Scope() then return end
    local now=self.o.clock()
    if self.notice and now-self.noticeAt>600 then self.notice=nil end
    local p=self.pending
    if p and now-p.when>=RETRY then
        if p.tries>=3 or self.o.member(self.store.recorder)~=true then
            self.pending,self.text=nil,"Recorder unavailable; previous cache preserved. Check roster and refresh."
        else p.tries=p.tries+1; request(self) end
    elseif not p and self.store.guildKey==self.active and name(self.store.recorder)
        and now>=(self.nextRefresh or 0) then
        self.nextRefresh=now+30
        if self.o.member(self.store.recorder)==true then self:Refresh() end
    end
    for from,job in pairs(self.serving) do
        if now-job.at>90 or self.o.canServe and not self.o.canServe() or self.o.member(from)~=true then self.serving[from]=nil
        elseif job.last==job.n and now-job.at>=RETRY and job.tries<2 then
            job.tries=job.tries+1
            serve(self,from,{id=job.id,i=job.n,base=0})
        end
    end
end
function M:HasJoined(guild)
    if self.engine then return self.engine:HasJoined(guild) end
    local saved=type(CappedDKP_Sync)=="table" and CappedDKP_Sync.memberView
    return not not (key(guild) and type(saved)=="table" and saved.guildKey==guild and name(saved.recorder))
end
for _,method in ipairs({"Join","Refresh","Advertise","Status"}) do
    M[method]=function(self,...)
        if self.engine then return self.engine[method](self.engine,...) end
        if method=="Status" then return {text="Guild view is not available on this client yet."} end
        return nil,"Guild view is not available on this client yet."
    end
end
addon.MemberView=M
