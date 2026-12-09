# PwB Loot 0.1.62

0.1.62 changes three things in game. The **Guild roster** gives every
unregistered member one button that steps through **Skip**, **Add as player**
and **Add as alt**; chosen rows are highlighted, and **Review N to add** checks
the whole batch (a missing spec or alt target is flagged) before **Confirm
additions** records it. **Guild Setup** step 4 picks Officers, Raid leaders and
Loot Masters by guild rank: tick a rank, untick anyone it should not include,
add extra names if needed; the setup still records explicit character names.
**Clear old journal** now ends by asking you to type `/reload`: 0.1.61 cleared
the journal only in memory, so the real client never saved it; the guild has
confirmed the `/reload` finish in game. The roster review and the rank picker
have not yet been tried in the native client. Formats are unchanged, so 0.1.57
to 0.1.62 exchange data.

0.1.61 let the Guild Master clear an empty journal that this version can't
read, such as one saved empty by 0.1.56 or earlier. Home, the first Raid start
page and `/pwb clearjournal` offer **Clear old journal**. A journal with
entries is still refused and kept; only the in-game Guild Master of the matching
guild sees the action.

0.1.60 made `/pwb` the only command: the `/cdkp` alias has been removed, so
change any macro that still types it. The guild runs the addon on the native
WoW: Forever client and has confirmed windows, Test mode and Settings, the setup
wizard and Publish, loot popups reaching other players, officer sync, the member
read-only view and automatic `/roll` capture in game. Formats and officer sync
rules are unchanged, so 0.1.57 to 0.1.60 exchange data.

0.1.59 showed the addon as **PwB Loot** in the addon list and added `/pwb`.
Thanks to Zsolt Dollenstein (#8).

0.1.58 fixed 0.1.57 and kept its formats and officer sync rules. A restored
member copy keeps its chosen recorder, so the Guild Master cannot create a
second ledger. Another guild's old journal no longer blocks a guild's saved
records. Setup can map vacant ranks. Late replies and recorder reloads no longer
stall officer pulls or member refreshes. Counts-only Council no longer shows DKP
prices, and a corrected free award reads “Award corrected”.

PwB Loot records raid loot for WoW: Forever (interface 16001). On a fresh
ledger, the Guild Master opens `/pwb`, reviews guild ranks, method, values and
roles, then publishes one setup entry. Cancel writes nothing. Members use
**Member view** (`/pwb sync members`) to verify their recorder and explicitly
join a read-only view. A guild notice is not an officer journal or a public upload.

**Loot Council** starts with attendance, responses and item counts only. DKP is
“Not used”: no earnings, prices or penalties. Tracking DKP is opt-in during
setup; an existing ledger cannot switch between tracked and counts-only play.
**DKP Cap** uses fixed Need/Greed prices and five Need priorities. **DKP Bid**
uses timed silent bids. Review only the settings for your chosen method.

Tracked Council and Bid start with 2 DKP per boss, +2 for a personal full clear, 30 on the
first raid, no cap and 20% weekly decay. Cap starts with 5 per ordinary boss,
10 for the final boss, +5 for a personal full clear and Full/Trial caps of 280/100.
Cap retains its Need/Greed priorities, farm credits and debt floors.

In a DKP ledger, enabling or lowering a cap refuses
excess balances until explicitly reconciled; penalties never deepen debt.
Cap progression stays half Need rounded up, with the -150 floor; Bid progression
follows the minimum bid; tracked Council progression stays 10 DKP. Council/Bid cannot
create debt. Consumable bag checks never charge DKP automatically.

Delayed boss credits preserve cap loss and reset decay, including held earnings
settled after rank verification. A late kill uses its original raid-night week.
The public page displays the guild's last published settings.

**Breaking change:** old ledgers and 0.1.53–0.1.56 officer clients are refused.
Update officers, player popups and the uploader together to **0.1.62**
(0.1.57 to 0.1.61 can still exchange data with it). Old
ledgers are not migrated: keep backups; do not create a replacement simply
because you see an update warning.
Guild records remain separate; after a guild change, use `/reload`.
Manual Loot Master roll entry remains available.

The release ZIP has a single `CappedDKP` folder. Open the addon with `/pwb`.
WoW stores the addon's data in `SavedVariables/CappedDKP.lua`.
See `LICENSE`, `NOTICE` and `THIRD-PARTY.md` for source and artwork terms.
