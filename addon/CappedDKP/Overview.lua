-- SPDX-License-Identifier: Apache-2.0
-- Original read-only dashboard projection. Shared-account values repeat for alts.
local _, addon = ...
local Overview = {}

function Overview.LatestRun(s)
    local latest
    for id, run in pairs(s.runs) do
        if not latest or run.entry>s.runs[latest].entry then latest=id end
    end
    return latest
end

Overview.sortKeys={character=true,account=true,balance=true,need=true,count=true,battletag=true,discordLabel=true,presence=true}
Overview.filters={all=true,noLoot=true,needUsed=true,unmapped=true,unanswered=true}

Overview.standingsSortKeys={character=true,account=true,balance=true,activeCap=true,
    normalFloor=true,weeklyNeed=true,membershipStatus=true,alts=true}

-- One row per player (account), named after the main whose guild rank counts. Alts are listed on that row,
-- so a shared balance appears once and is never summed. only(row) optionally narrows the list.
function Overview.Standings(ledger,query,sort,descending,only)
    addon.Check(ledger,"Local ledger unavailable")
    query,sort=query or "",sort or "balance"
    addon.Check(type(query)=="string" and #query<=120,"Search must be at most 120 characters")
    addon.Check(Overview.standingsSortKeys[sort],"Unknown standings sort")
    local byAccount,order={},{}
    for _,row in ipairs(ledger:CharacterRows()) do
        local entry=byAccount[row.account]
        if not entry then
            entry=addon.Copy(row); entry.characters={}
            byAccount[row.account]=entry; order[#order+1]=entry
        end
        entry.characters[#entry.characters+1]=row.character
        if row.character==row.membershipCharacter then entry.character,entry.spec=row.character,row.spec end
    end
    local rows,needle={},query:lower()
    for _,entry in ipairs(order) do
        entry.alts=#entry.characters-1
        entry.atCap=type(entry.activeCap)=="number" and entry.balance>=entry.activeCap
        local searchable=table.concat({table.concat(entry.characters," "),entry.account,entry.spec or "",
            entry.membershipStatus}," "):lower()
        if (not only or only(entry)) and (needle=="" or searchable:find(needle,1,true)) then rows[#rows+1]=entry end
    end
    table.sort(rows,function(a,b)
        local x,y=a[sort],b[sort]
        if type(x)=="boolean" then x=x and 1 or 0; y=y and 1 or 0 end
        -- Unknown caps/floors stay last, in either numeric sort direction.
        if type(x)~=type(y) then return type(x)=="number" end
        if type(x)=="string" then x,y=x:lower(),y:lower() end
        if x==y then return a.character<b.character end
        if descending then return x>y end
        return x<y
    end)
    return rows,#rows
end

function Overview.Build(ledger, runID, filter, options)
    local s=ledger.state
    addon.Rules.RequireOverview(s,ledger.actor)
    runID=runID or Overview.LatestRun(s)
    addon.Check(not runID or s.runs[runID],"Unknown run; use an exact recorded run ID")
    options=options or {}
    local sort=options.sort or "character"
    local quick=options.filter or "all"
    addon.Check(Overview.sortKeys[sort],"Unknown roster sort")
    addon.Check(Overview.filters[quick],"Unknown roster filter")
    local result={run=runID,players={},drops={},accounts=0,totalCharacters=0}
    local present, awards, dropAwards = {}, {}, {}
    local query=(filter or ""):lower()
    for _, event in ipairs(ledger.database.events) do
        if event.kind=="boss" and event.data.run==runID then
            for _, character in ipairs(event.data.present) do present[character]=true end
        end
    end
    for id, award in pairs(s.awards) do
        if award.run==runID then
            awards[#awards+1]={id=id,record=award}
            if award.drop and not award.reversed then dropAwards[award.drop]={id=id,record=award} end
        end
    end
    table.sort(awards,function(a,b) return a.id<b.id end)
    local function recipient(id, award)
        return addon.History.Recipient(ledger, id, award)
    end
    local seen={}
    for character, accountID in pairs(s.characters) do
        local a=s.accounts[accountID]
        local row={
            character=character,account=accountID,balance=addon.Rules.Balance(a),
            need=next(a.needs)~=nil,battletag=a.battletag or "-",discord=a.discord or "-",
            discordName=a.discordName or "-",departed=a.departed,present=present[character]==true,
            count=0,loot={},membershipStatus=addon.Rules.Status(s,a),
            membershipCharacter=a.membershipCharacter,
            cap=addon.Rulesets.CapText(s,a)=="No cap" and "No cap"
                or addon.Policy.Active(s) and not addon.Policy.Known(a) and "UNVERIFIED" or addon.Rules.Cap(s,a),
            floor=addon.Rules.Floor(s,a),reserve=a.points.reserve or 0, membershipIssue=a.membershipIssue,
            category=addon.Teams.Label(s,a),teams=addon.Teams.OfAccount(s,accountID),
            altOf=addon.Teams.AltOf(a,character)
        }
        row.alts={}
        for alt,id in pairs(s.characters) do if id==accountID then row.alts[#row.alts+1]=alt end end
        table.sort(row.alts)
        local loot=s.loot
        row.unanswered=loot and loot.run==runID and (loot.offers or {})[accountID]~=nil
            and not loot.claims[accountID] or false
        row.offeredCharacter=row.unanswered and loot.offers[accountID].character or nil
        row.unmapped=row.battletag=="-" or row.discord=="-"
        row.discordLabel=row.discordName~="-" and row.discordName or row.discord
        row.presence=row.departed and "Departed" or row.present and "Recorded" or "-"
        for _, entry in ipairs(awards) do
            local award=entry.record
            if award.account==accountID then
                row.loot[#row.loot+1]={id=entry.id,item=award.item,cost=award.cost,mode=award.mode,
                    reversed=award.reversed,character=recipient(entry.id,award)}
                if not award.reversed and award.mode~="disenchant" then row.count=row.count+1 end
            end
        end
        local text=table.concat({character,accountID,row.battletag,row.discord,row.discordName}," "):lower()
        result.totalCharacters=result.totalCharacters+1
        local matches=quick=="all" or quick=="noLoot" and row.count==0 or quick=="needUsed" and row.need
            or quick=="unmapped" and row.unmapped or quick=="unanswered" and row.unanswered
        if matches and (query=="" or text:find(query,1,true)) then
            result.players[#result.players+1]=row
            if not seen[accountID] then seen[accountID]=true; result.accounts=result.accounts+1 end
        end
    end
    table.sort(result.players,function(a,b)
        local x,y=a[sort],b[sort]
        if type(x)=="boolean" then x=x and 1 or 0; y=y and 1 or 0 end
        if type(x)=="string" then x=x:lower(); y=y:lower() end
        if x==y then return a.character<b.character end
        if options.descending then return x>y end
        return x<y
    end)
    for id, drop in pairs(s.drops) do
        if drop.run==runID then
            local assigned=dropAwards[id]
            local row={id=id,item=drop.item,boss=drop.boss,source=drop.source,entry=drop.entry,
                ordinal=drop.ordinal,status=drop.void and "Voided" or "Unassigned",recipient="-",balance="-"}
            if drop.banked then
                local disposition = s.bank[drop.banked]
                row.status = "Guild bank: "..disposition.method
                row.recipient, row.proceeds = "Guild bank", disposition.proceeds
            elseif assigned then
                row.status=assigned.record.mode=="disenchant" and "Disenchanted" or "Awarded"
                row.recipient=recipient(assigned.id,assigned.record)
                row.balance=addon.Rules.Balance(s.accounts[assigned.record.account])
                row.award=assigned.id
            elseif s.loot and s.loot.drop==id then
                row.status=s.loot.stage=="ready" and "Resolved - not awarded" or s.loot.stage
                row.recipient=s.loot.winner and s.loot.claims[s.loot.winner].character or "-"
                row.balance=s.loot.winner and addon.Rules.Balance(s.accounts[s.loot.winner]) or "-"
            end
            result.drops[#result.drops+1]=row
        end
    end
    for _, entry in ipairs(awards) do
        local a=entry.record
        if not a.drop then
            result.drops[#result.drops+1]={id="award:"..entry.id,item=a.item,entry=entry.id,ordinal=0,
                boss="-",source="Unlinked award",status=a.reversed and "Reversed" or
                (a.mode=="disenchant" and "Disenchanted" or "Awarded"),
                recipient=recipient(entry.id,a),balance=addon.Rules.Balance(s.accounts[a.account]),award=entry.id}
        end
    end
    table.sort(result.drops,function(a,b)
        if a.entry~=b.entry then return a.entry<b.entry end
        return a.ordinal<b.ordinal
    end)
    return result
end

function Overview.PlayerDetails(ledger,runID,character,itemLabel)
    local data=Overview.Build(ledger,runID)
    local s=ledger.state
    local selected
    for _,row in ipairs(data.players) do if row.character==character then selected=row; break end end
    addon.Check(selected,"Select a registered character")
    local tracks=addon.Rulesets.TracksDKP(s)
    local lines={
        (ledger.practice and "TEST MODE | " or "")..selected.character..": "..(tracks and (selected.balance.." DKP") or "DKP: Not used")..". Main: "
            ..(selected.membershipCharacter or selected.account),
        "Linked characters: "..table.concat(selected.alts,", "),
        "Guild: "..(selected.category or "no commitment set")
            ..(selected.altOf and (", alt of "..selected.altOf) or "")
            ..(#selected.teams>0 and (", teams "..table.concat(selected.teams,", ")) or ""),
        "Membership: "..selected.membershipStatus..", rank from "..(selected.membershipCharacter or "NOT SET")
            ..(tracks and ((selected.cap=="No cap" and ", no cap" or ", cap "..selected.cap)..", floor "..selected.floor) or "")
            ..(selected.reserve~=0 and (", old reserve "..selected.reserve) or "")
            ..(selected.membershipIssue and (". Warning: "..selected.membershipIssue) or ""),
        "Discord ID: "..selected.discord,
        (addon.Rulesets.PWB(s) and "" or "Need this week: "..(selected.need and "used" or "not used")..". ")
            .."Items this run: "..selected.count
            ..". Boss credit this run: "..(selected.presence=="-" and "none" or selected.presence:lower())..".",
        "Still to answer the open item: "..(selected.offeredCharacter or "nobody"),
        "Loot this run (all their characters):"
    }
    if not tracks then
        local counts=addon.Rulesets.MemberCounts(s,selected.account)
        table.insert(lines,#lines,("All raids: %d bosses attended, %d items. Final answers: %d Main, %d Off, %d Pass.")
            :format(counts.bosses,counts.items,counts.main,counts.off,counts.pass))
    end
    if #selected.loot==0 then lines[#lines+1]="None" end
    for _,award in ipairs(selected.loot) do
        lines[#lines+1]="#"..award.id.." "..itemLabel(award.item).." - "..award.mode:gsub("^%l",string.upper)..", "
            ..(tracks and (award.cost.." DKP, ") or "")..award.character..(award.reversed and ", reversed" or "")
    end
    return table.concat(lines,"\n")
end

function Overview.TextHeight(value,columns,lineHeight,minimum)
    local rows=0
    for line in (value.."\n"):gmatch("(.-)\n") do
        rows=rows+math.max(1,math.ceil(#line/columns))
    end
    return math.max(minimum,rows*lineHeight)
end

function Overview.ReviewCapture(ledger,runID,boss,items)
    local s=ledger.state
    addon.Rules.RequireOverview(s,ledger.actor)
    addon.Check(s.runs[runID] and s.runs[runID].bosses[boss],"Choose a recorded run and its credited boss")
    addon.Check(type(items)=="table" and #items>0 and #items<=100,"Review 1-100 item rows")
    local counts,copies={},0
    for _,row in ipairs(items) do
        addon.Integer(row.item,"Reviewed item ID",1)
        addon.Integer(row.quantity,"Reviewed quantity",1)
        counts[row.item]=(counts[row.item] or 0)+row.quantity
        copies=copies+row.quantity
        addon.Check(copies<=200,"Review exceeds 200 copies; split verified observations")
    end
    local warnings={}
    for item,count in pairs(counts) do
        local existing,voided=0,0
        for _,drop in pairs(s.drops) do
            if drop.run==runID and drop.boss==boss and drop.item==item then
                if drop.void then voided=voided+1 else existing=existing+1 end
            end
        end
        local repeated=0
        for _,row in ipairs(items) do if row.item==item then repeated=repeated+1 end end
        if existing>0 or voided>0 or repeated>1 then
            warnings[#warnings+1]="Item #"..item..": "..count.." reviewed; "..existing.." recorded copies, "
                ..voided.." voided, "..repeated.." staged rows. Possible repeat; verify manually."
        end
    end
    table.sort(warnings)
    return warnings,copies
end

local FINISHES = {award=true, disenchant=true, progression=true, cancel=true, bank=true, tradeaward=true, councilaward=true}
local CHOICE_ORDER = {need=1, greed=2, ms=1, os=2}

-- The journal story of one finished copy: who claimed, passed or rolled between its open and its award.
-- Read-only; nil when the row has no recorded award. A trade correction reads its original award's call.
function Overview.ItemStory(ledger,row)
    local s,events=ledger.state,ledger.database.events
    local award=row and row.award and s.awards[row.award]
    local finish=award and events[row.award]
    if not finish then return nil end
    local anchor=row.award
    if finish.kind=="tradeaward" and type(finish.data.award)=="number" and events[finish.data.award] then
        anchor=finish.data.award
    end
    local opened
    for i=anchor-1,1,-1 do
        local kind=events[i].kind
        if kind=="open" or kind=="opendrop" then opened=i; break end
        if FINISHES[kind] then break end
    end
    local story={award=award,finish=finish,opened=opened and events[opened],rows={}}
    if not opened then return story end
    -- Claims, passes and rolls are per account, so linked characters share one row (named after the claim).
    local byAccount={}
    local function entry(character)
        local account=s.characters[character]
        local key=account or ("character:"..character)
        local r=byAccount[key]
        if not r then
            r={character=character,account=account,rolls={}}
            byAccount[key]=r
            story.rows[#story.rows+1]=r
        end
        return r
    end
    for i=opened+1,anchor-1 do
        local e=events[i]
        local d=e.data or {}
        if type(d.character)=="string" then
            if e.kind=="claim" then
                local r=entry(d.character); r.character,r.mode,r.passed=d.character,d.mode,nil
            elseif e.kind=="offer" then entry(d.character).offered=d.mode
            elseif e.kind=="pass" then entry(d.character).passed=true
            elseif e.kind=="councilanswer" then
                local r=entry(d.character)
                if d.answer=="pass" then r.passed=true else r.mode,r.passed=d.answer,nil end
            elseif e.kind=="roll" and type(d.value)=="number" then
                local r=entry(d.character); r.rolls[#r.rolls+1]=d.value
            elseif e.kind=="rollrepair" and type(d.value)=="number" then
                local r=entry(d.character); r.rolls[math.max(1,#r.rolls)]=d.value
            end
        end
    end
    local winner=award.mode~="disenchant" and award.account or nil
    local missed=s.missedRolls and s.missedRolls[opened] or {}
    for _,r in ipairs(story.rows) do
        r.won=winner~=nil and r.account==winner
        r.withdrawn=r.account~=nil and missed[r.account] or nil
        r.choice=r.passed and "pass" or r.mode or (r.offered and "no answer") or "-"
        r.roll,r.standing=r.rolls[#r.rolls],r.rolls[1]
    end
    table.sort(story.rows,function(a,b)
        if a.won~=b.won then return a.won end
        local x,y=CHOICE_ORDER[a.choice] or 3,CHOICE_ORDER[b.choice] or 3
        if x~=y then return x<y end
        if (a.roll or -1)~=(b.roll or -1) then return (a.roll or -1)>(b.roll or -1) end
        return a.character<b.character
    end)
    return story
end

function Overview.Distribution(ledger,runID,selection)
    local s=ledger.state
    local loot=s.loot
    local data=Overview.Build(ledger,runID or (loot and loot.run))
    data.candidates={}; data.groups={0,0,0,0,0}
    local token
    for i=#ledger.database.events,1,-1 do
        local event=ledger.database.events[i]
        if event.kind=="open" or event.kind=="opendrop" then token=event.id; break end
    end
    data.token=token
    if loot and loot.run==data.run then
        data.active=loot.drop or "active:"..token
        if not loot.drop then
            data.drops[#data.drops+1]={id=data.active,item=loot.item,boss=loot.boss,source="Unlinked active item",
                status=loot.stage,recipient=loot.winner and loot.claims[loot.winner].character or "-",balance="-"}
        end
    end
    -- With nothing open, the most recent copy is the one the Loot Master just handled.
    selection=selection or data.active or (data.drops[#data.drops] and data.drops[#data.drops].id)
    for _,row in ipairs(data.drops) do if row.id==selection then data.selected=row; break end end
    data.isActive=data.selected~=nil and selection==data.active
    if not data.isActive then
        data.story=data.selected and Overview.ItemStory(ledger,data.selected) or nil
        return data
    end
    data.loot=loot
    if loot.council then
        -- Officer council (PWB DKP Rules): the answers are the candidates; there are no claims or rolls.
        local players,order={}, {ms=1,os=2,pass=3}
        for _,row in ipairs(data.players) do players[row.account]=row end
        local mainSpec=addon.Rulesets.CouncilMainSpec(loot)
        for id,answer in pairs(loot.council.answers) do
            local a=s.accounts[id]
            local balance=addon.Rules.Balance(a)
            data.candidates[#data.candidates+1]={account=id,character=answer.character,answer=answer.answer,
                source=answer.source,balance=addon.Rulesets.TracksDKP(s) and balance or "Not used",count=players[id] and players[id].count or 0,
                membershipStatus=addon.Rules.Status(s,a),
                awardable=answer.answer=="ms" or answer.answer=="os" and not mainSpec,
                eligibility=answer.answer=="pass" and "Passed"
                    or answer.answer=="os" and mainSpec and "Off spec: waits while anyone answered main spec"
                    or ("Asked for it as "..(answer.answer=="ms" and "main spec" or "off spec")
                        ..(addon.Rulesets.TracksDKP(s) and (". Cost at most "..math.max(0,balance).." DKP") or ". DKP: Not used"))}
        end
        table.sort(data.candidates,function(a,b)
            if order[a.answer]~=order[b.answer] then return order[a.answer]<order[b.answer] end
            if a.balance~=b.balance then return a.balance>b.balance end
            return a.character<b.character
        end)
        return data
    end
    local pending=ledger.chatClaims and ledger.chatClaims:Pending() or {}
    -- Start call refuses while a chat report awaits verification, so nothing is predicted until it is resolved.
    if loot.stage=="collect" and next(pending)==nil and addon.Rolls and addon.Rolls.Preview then
        local ok,preview=pcall(addon.Rolls.Preview,s,loot)
        data.preview=ok and preview or nil
    end
    local preview=data.preview
    local accounts,players={},{}
    for _,row in ipairs(data.players) do players[row.account]=row end
    for id in pairs(loot.offers or {}) do accounts[id]=true end
    for id in pairs(loot.claims) do accounts[id]=true end
    for id in pairs(pending) do accounts[id]=true end
    for id in pairs(accounts) do
        local claim,offer,unverified=loot.claims[id],(loot.offers or {})[id],pending[id]
        local a=s.accounts[id]
        local mode=claim and claim.mode or unverified and unverified.mode or offer.mode
        local active=claim and claim.active==true
        local group=not unverified and mode=="need" and addon.Rules.Priority(a,loot.need) or nil
        if active and group then data.groups[group]=data.groups[group]+1 end
        local row={
            account=id,character=claim and claim.character or unverified and unverified.character or offer.character,
            unverified=unverified and true or nil,chatReport=unverified,
            balance=addon.Rules.Balance(a),group=group,mode=mode,
            response=unverified and "Unverified "..mode
                or not claim and "Awaiting choice" or active and mode or mode=="pass" and "pass" or "Withdrawn",
            active=active,called=active and loot.pending and loot.pending[id]==true or false,
            outlook=preview and (preview.winner==id and "Wins" or preview.called[id] and "Rolls") or nil,
            roll=loot.roundRolls and loot.roundRolls[id],standing=loot.rolls and loot.rolls[id],
            count=players[id] and players[id].count or 0,
            battletag=a.battletag or "-",discord=a.discord or "-",discordName=a.discordName or "-"
        }
        row.membershipStatus, row.floor = addon.Rules.Status(s,a), addon.Rules.Floor(s,a)
        row.eligibility = mode=="need" and not addon.Rules.CanNeed(s,a) and "Trial members can't Need"
            or addon.Rules.WithinFloor(s,a,mode=="need" and loot.need or loot.greed) and "Within the DKP floor"
            or mode=="need" and loot.rotEligible and "Only as ROT, after Greed" or "Would go below the DKP floor"
        if addon.Policy.Active(s) then
            row.eligibility = not addon.Policy.Known(a) and loot.need > 0 and "Guild rank not checked: no paid loot yet"
                or addon.Policy.Suspended(s,id,loot.run) and "Suspended for this raid"
                or mode=="need" and addon.Policy.NeedEligible(s,loot,id) and ("Can Need, before Greed"
                    ..(claim and claim.floorException and " (major upgrade: down to -200)" or " (down to -100)"))
                or mode=="need" and "Can't Need (DKP floor, rules or membership)"
                or addon.Rules.WithinFloor(s,a,loot.greed) and "Greed is within the DKP floor"
                or "Greed would go below the DKP floor"
        end
        if unverified then
            row.eligibility="Typed in "..unverified.channel.." chat, not checked yet: check main spec, duplicate tier and the rules"
        end
        if claim and claim.mode=="bid" then
            row.bid,row.bidSpec=claim.bid,claim.bidSpec
            row.eligibility="Bid "..claim.bid.." DKP, "..(claim.bidSpec=="ms" and "main spec" or "off spec")
                ..(row.balance<claim.bid and "; now has less DKP than the bid, so it doesn't count" or "")
        end
        data.candidates[#data.candidates+1]=row
    end
    -- The decided or called claimants lead; order never depends on scores, so rows hold still during a roll.
    local function rank(row)
        if row.account==loot.winner or row.outlook=="Wins" then return 0 end
        if row.called or row.outlook=="Rolls" then return 1 end
        if row.active then return 2 end
        if row.unverified or row.response=="Awaiting choice" then return 3 end
        return 4
    end
    table.sort(data.candidates,function(a,b)
        local x,y=rank(a),rank(b)
        if x~=y then return x<y end
        if a.bid and b.bid then
            if loot.auction.mainSpecFirst~=false and a.bidSpec~=b.bidSpec then return a.bidSpec=="ms" end
            if a.bid~=b.bid then return a.bid>b.bid end
        end
        if (a.group or 6)~=(b.group or 6) then return (a.group or 6)<(b.group or 6) end
        if loot.needResolution=="balance-v1" and a.group and a.balance~=b.balance then return a.balance>b.balance end
        return a.character<b.character
    end)
    return data
end

function Overview.Capture()
    local Read, Check = addon.Client.Read, addon.Check
    local count,reason=Read("GetNumLootItems",GetNumLootItems)
    Check(count,reason)
    addon.Integer(count[1],"Readable loot slot count",0)
    Check(count[1]<=100,"More than 100 loot slots; record verified drops manually")
    local items,copies={},0
    for slot=1,count[1] do
        local kind,kindReason=Read("GetLootSlotType",GetLootSlotType,slot)
        Check(kind,kindReason)
        Check(kind[1]==0 or kind[1]==1 or kind[1]==2 or kind[1]==3,"Unreadable loot slot type")
        if kind[1]==1 then
            local info,infoReason=Read("GetLootSlotInfo",GetLootSlotInfo,slot)
            local link,linkReason=Read("GetLootSlotLink",GetLootSlotLink,slot)
            Check(info,infoReason); Check(link,linkReason)
            local quantity=info[3]
            Check(type(link[1])=="string","Unreadable loot link; use Add drop")
            local item=link[1]:match("item:(%d+)")
            Check(item,"Loot item link unavailable/uncached; retry or enter manually")
            local itemID=tonumber(item)
            addon.Integer(itemID,"Readable item ID",1)
            addon.Integer(quantity,"Readable item quantity",1)
            copies=copies+quantity
            Check(copies<=200,"More than 200 copies; split verified drops into manual batches")
            items[#items+1]={item=itemID,quantity=quantity}
        end
    end
    Check(#items>0,"No readable item drops captured; verify loot window or enter manually")
    return items,copies
end

addon.Overview=Overview
