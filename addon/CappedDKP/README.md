# PwB Loot 0.1.54

PwB Loot tracks shared DKP and raid loot on WoW: Forever (interface 16001).
Type `/cdkp home` to see the active method, your recorded balance and what to do
next. **People** opens the standings. The addon supports fixed prices, blind
auctions, council awards and silent bids.

This release fixes:
- Remote approvals bind the exact prepared record and refuse membership, award
  or refund effects that disagree with the rules. Old pending requests need new approval.
- Valid tie rolls survive another bidder's repeated missed roll calls.
- Late boss confirmations include missed weekly decay: 32 DKP becomes 26 after
  one 20% reset, including earnings held for rank verification.
- Publishing a removed bid privately notifies that bidder; stale replies cannot restore it.
- Home shows reversed awards and the actual DKP returned.

Update recording officers, player popups and the uploader together to **0.1.54**.
Sync warns about mixed rules versions but does not block them. Historical unmarked
records keep their original outcomes; this update does not rewrite old balances.
Guild records remain separate; after a guild change, use `/reload`.
Manual Loot Master roll entry remains available. These changes and automatic
roll capture have not been verified in the Forever client.

The release ZIP has a single `CappedDKP` folder. The folder name, `/cdkp`
command and existing saved-variable names remain unchanged.
See `LICENSE`, `NOTICE` and `THIRD-PARTY.md` for source and artwork terms.
