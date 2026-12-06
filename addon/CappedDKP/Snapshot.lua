-- SPDX-License-Identifier: Apache-2.0
-- Original local identity comparison. A user-supplied commit is not remote approval evidence.
local _, addon = ...
local S = {}
local cache = setmetatable({}, {__mode = "k"})
local function hex(value, length)
    return type(value) == "string" and #value == length and value:match("^[0-9a-fA-F]+$")
end
local function validReceipt(receipt)
    return type(receipt)=="table" and receipt.version==1 and hex(receipt.revision,40)
        and hex(receipt.sha256,64) and type(receipt.actor)=="string"
        and type(receipt.checkedAt)=="number" and receipt.checkedAt>=0 and receipt.checkedAt<math.huge
        and receipt.checkedAt==math.floor(receipt.checkedAt)
        and type(receipt.events)=="number" and receipt.events>=0 and receipt.events<math.huge
        and receipt.events==math.floor(receipt.events)
end
function S.SizeLimit()
    return addon.SHA256Fast and 4 * 1024 * 1024 or 32768
end
function S.Identity(ledger)
    if type(ledger.InvalidateExports) == "function" then ledger:InvalidateExports() end
    local text = ledger:ExportJSON()
    addon.Check(#text <= S.SizeLimit(),
        "Journal exceeds safe interactive SHA-256 size for this client; use the offline manifest tool. No snapshot match attested.")
    local previous = cache[ledger]
    if not previous or previous.text ~= text then
        previous = {text = text, sha256 = addon.SHA256(text)}
        cache[ledger] = previous
    end
    return {events = #ledger.database.events, sha256 = previous.sha256}
end
function S.Check(ledger, revision, count, sha256)
    addon.Check(not ledger.practice, "TEST MODE cannot attest an official GitHub snapshot")
    addon.Rules.RequireOverview(ledger.state, ledger.actor)
    addon.Check(not ledger.state.loot, "Finish or cancel the current item before checking a raid-start snapshot")
    addon.Check(hex(revision, 40), "Enter the full 40-hex GitHub commit checked manually by an officer")
    addon.Integer(count, "Approved last event ID", 0)
    addon.Check(hex(sha256, 64), "Enter the approved export's full SHA-256 (64 hex characters)")
    local identity = S.Identity(ledger)
    addon.Check(count == identity.events, "Snapshot event count differs; preserve local data and reconcile before raid")
    addon.Check(sha256:lower() == identity.sha256,
        "Snapshot content differs despite event count; preserve both snapshots and reconcile before raid")
    addon.Check(type(CappedDKP_UI) == "table" and CappedDKP_UI.version == 1,
        "Local UI preferences unavailable; comparison not saved")
    CappedDKP_UI.snapshotCheck = {
        version = 1, revision = revision:lower(), events = count, sha256 = identity.sha256,
        actor = ledger.actor, checkedAt = ledger.clock()
    }
    return S.Report(ledger)
end
function S.Report(ledger)
    local ok, identity = pcall(S.Identity, ledger)
    if not ok then
        return "SNAPSHOT IDENTITY UNAVAILABLE: "..tostring(identity)
            .."\nJournal unchanged. Check the approved files offline; this is NOT a readiness pass."
    end
    local lines = {
        "LOCAL SNAPSHOT IDENTITY v1 | SHA-256 of exact /cdkp export|json bytes",
        "Last event ID: " .. identity.events,
        "Journal SHA-256: " .. identity.sha256,
        "This hashes the JSON journal, NOT the SavedVariables file. No network or approval verification."
    }
    if ledger.practice then
        lines[#lines+1] = "TEST MODE: synthetic journal; official snapshot check unavailable."
        return table.concat(lines, "\n")
    end
    local receipt = type(CappedDKP_UI) == "table" and CappedDKP_UI.snapshotCheck
    if receipt == nil then
        lines[#lines+1] = "NOT CHECKED: compare latest officer-approved GitHub commit/export manually before raid."
    elseif not validReceipt(receipt) then
        lines[#lines+1] = "INVALID local snapshot check; repeat the manual comparison. Journal is unchanged."
    else
        lines[#lines+1] = "Officer-supplied GitHub revision: " .. receipt.revision
        lines[#lines+1] = "Local comparison by " .. receipt.actor .. " at " .. receipt.checkedAt
        if receipt.events == identity.events and receipt.sha256 == identity.sha256 then
            lines[#lines+1] = "MATCHES supplied snapshot; whether GitHub has a newer accepted revision is UNKNOWN."
        else
            lines[#lines+1] = "LOCAL CHANGES / DIFFERENT SNAPSHOT: no longer matches the last local check; do not overwrite unsubmitted events."
        end
    end
    lines[#lines+1] = "Use snapshotcheck|FULL_COMMIT|LAST_EVENT_ID|JOURNAL_SHA256 after independent officer review."
    return table.concat(lines, "\n")
end
function S.HandoffBase(ledger)
    if ledger.practice then return 0,"TEST MODE: all fictional events; live comparison is not used." end
    addon.Rules.RequireOverview(ledger.state,ledger.actor)
    local receipt=type(CappedDKP_UI)=="table" and CappedDKP_UI.snapshotCheck
    if receipt==nil then return 0,"No snapshot check recorded: includes ALL local history." end
    addon.Check(validReceipt(receipt),"Invalid saved snapshot check; reconcile before selecting a handoff range")
    addon.Check(receipt.events<=#ledger.database.events,"Saved check is ahead of local history; preserve and reconcile both snapshots")
    local prefix=ledger:ExportPrefixJSON(receipt.events)
    addon.Check(#prefix<=S.SizeLimit(),"Checked prefix exceeds safe interactive hashing size; verify the range with the offline tool")
    addon.Check(addon.SHA256(prefix)==receipt.sha256:lower(),
        "Saved check does not match the local prefix; reconcile history before incremental handoff")
    return receipt.events,"Base from last local snapshot comparison: "..receipt.events
        ..". Prefix hash matches; GitHub approval/freshness is NOT verified."
end

function S.Handoff(ledger, base, format)
    if not ledger.practice then addon.Rules.RequireOverview(ledger.state,ledger.actor) end
    local source
    if base==nil then base,source=S.HandoffBase(ledger) end
    addon.Integer(base,"Reviewed base event ID",0)
    local last=#ledger.database.events
    addon.Check(base<=last,"Base is ahead of local history; preserve both snapshots and reconcile")
    addon.Check(format==nil or format=="csv","Handoff format must be csv or omitted")
    if format=="csv" then return ledger:ExportCSV(base) end
    local lines={
        ledger.practice and "TEST MODE - fictional handoff; do NOT submit as guild data"
            or "PRIVATE OFFICER HANDOFF - not a public report or accepted revision",
        source or "Manually selected base: "..base.." (NOT verified against GitHub)",
        "Event range: "..(last>base and (base+1).." through "..last or "none").." | Last event ID: "..last,
        base==0 and "Base 0 includes ALL history, not necessarily one raid." or "Only events after the supplied base are listed.",
        ledger.state.loot and "BLOCKED: active item; finish/cancel distribution before the final handoff."
            or "No active item in this copy of the guild records; actual handovers still need the independent officer check."
    }
    local counts={}
    for i=base+1,last do
        local event=ledger.database.events[i]
        counts[event.kind]=(counts[event.kind] or 0)+1
        local result=event.result or {}
        local suffix=""
        if event.kind=="award" or event.kind=="progression" or event.kind=="tradeaward" then
            suffix=" | item "..tostring(result.item).." | cost "..tostring(result.cost)
        elseif event.data.award then
            suffix=" | linked award "..event.data.award
        end
        lines[#lines+1]="Event "..i.." | "..event.time.." | "..event.kind..suffix
        if event.kind=="boss" then
            local accounts={}
            for id,row in pairs(result) do if type(row)=="table" then accounts[#accounts+1]=id end end
            table.sort(accounts)
            for _,id in ipairs(accounts) do
                local row=result[id]
                lines[#lines+1]="  "..id.." | credited "..tostring(row.credited)
                    .." | forfeited "..tostring(row.forfeited).." | pending "..tostring(row.pending)
                    .." | recorded raw "..tostring(row.raw).." | clear bonus "..tostring(row.fullClearBonus)
            end
        elseif event.kind=="settlecredit" then
            lines[#lines+1]="  "..tostring(result.account).." | released "..tostring(result.credited)
                .." | forfeited "..tostring(result.forfeited)
                ..(result.capped and (" | over the cap at decay "..tostring(result.capped)) or "")
                .." | assumed later verified rank for pending period"
        end
        for id,row in pairs(event.membership or {}) do
            if (row.capForfeited or 0)>0 then
                lines[#lines+1]="  "..id.." | membership cap forfeiture "..row.capForfeited
            end
        end
        if event.kind=="adopt" then
            lines[#lines+1]="  Reserve migration: inspect this event's stored result in the private JSON/CSV; do not reapply it."
        end
    end
    local kinds={}
    for kind in pairs(counts) do kinds[#kinds+1]=kind end
    table.sort(kinds)
    lines[#lines+1]="\nEvent counts (not a new economic calculation):"
    for _,kind in ipairs(kinds) do lines[#lines+1]=kind..": "..counts[kind] end
    local pending,held,unknown=0,0,0
    for id,a in pairs(ledger.state.accounts) do
        if addon.Policy.Pending(ledger.state,id) then held=held+1 end
        if addon.Policy.Active(ledger.state) and not a.departed and not addon.Policy.Known(a) then unknown=unknown+1 end
    end
    for _,credit in pairs(ledger.state.pendingCredits or {}) do if not credit.settled then pending=pending+1 end end
    lines[#lines+1]="Unsettled credits: "..pending.." across "..held.." accounts | Unverified accounts: "..unknown
    lines[#lines+1]="Review boss/clear/farm results, forfeitures, ranks, corrections and linked reversals in CSV/JSON; no new totals or acceptance inferred."
    lines[#lines+1]="\n"..S.Report(ledger)
    lines[#lines+1]="\n1. Independent officer checks actual handovers, claims, pending holds and corrections."
    lines[#lines+1]="2. Export journal CSV + characters CSV + journal JSON from the SAME final state; log out normally."
    lines[#lines+1]="3. Preserve the saved CappedDKP.lua and a separate backup with the game CLOSED; create/verify the offline identity manifest."
    lines[#lines+1]="4. Submit privately for second-officer PR review. No upload, approval, page or Discord update is performed here."
    lines[#lines+1]="5. Before copying any approved file, preserve local history; compare BOTH JSON journals offline and reconcile every local-only event."
    return table.concat(lines,"\n")
end
addon.Snapshot = S
