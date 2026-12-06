# PwB Loot 0.1.53

PwB Loot tracks shared DKP and raid loot on WoW: Forever (interface 16001).
Type `/cdkp home` to see the active method, your recorded balance and what to do
next. **People** opens the standings. The addon supports fixed prices, blind
auctions, council awards and silent bids.

This release separates records and sync by guild. Existing records with unknown
ownership must be confirmed, not silently assigned. Home distinguishes an idle
raider from one following an open item. The public publisher omits private
officer details, silent-bid tie rolls and unreviewed event types.

Officers should update the addon and uploader together before the next weekly
reset. After a guild change, use `/reload`. Manual Loot Master roll entry is
available; the new workflows and automatic roll capture are not verified in
the Forever client.

The release ZIP has a single `CappedDKP` folder. The folder name, `/cdkp`
command and existing saved-variable names remain unchanged.
See `LICENSE`, `NOTICE` and `THIRD-PARTY.md` for source and artwork terms.
