# PwB Loot 0.1.55

PwB Loot tracks shared DKP and raid loot on WoW: Forever (interface 16001).
Type `/cdkp home` to see the active method, your recorded balance and what to do
next. **People** opens the standings.

**Settings > Guild rules** offers **Loot Council**, **DKP Cap** and **DKP Bid**.
Choosing a method loads its defaults. The Guild Master can customize bounded
earnings, prices, allowance, caps, decay, reviewed penalties and special rules.
Each saved change becomes a journal record; this is not a personal preference.
Changes require no open item, no held earnings and no confirmed boss that week.

Council/Bid start with 2 DKP per boss, +2 for a personal full clear, 30 on the
first raid, no cap and 20% weekly decay. Cap starts with 5 per ordinary boss,
10 for the final boss, +5 for a personal full clear and Full/Trial caps of 280/100.
Cap retains its Need/Greed priorities, farm credits and debt floors.

New journals start on current Council rules without an adoption step. Existing
journals are never automatically migrated. Enabling or lowering a cap refuses
excess balances until explicitly reconciled; penalties never deepen debt.
Cap progression stays half Need rounded up, with the -150 floor; Bid progression
follows the minimum bid; Council progression stays 10 DKP. Council/Bid cannot
create debt. Consumable bag checks never charge DKP automatically.

Delayed boss credits preserve cap loss and reset decay, including held earnings
settled after rank verification. A late kill uses its original raid-night week.
The public page displays the guild's last published settings.

Update recording officers, player popups and the uploader together to **0.1.55**.
Older builds cannot replay the new guild-option records or custom popup packets.
Sync warns about mixed rules versions but does not block them. Historical records
keep their original outcomes; this update does not rewrite old balances.
Guild records remain separate; after a guild change, use `/reload`.
Manual Loot Master roll entry remains available. These changes and automatic
roll capture have not been verified in the Forever client.

The release ZIP has a single `CappedDKP` folder. The folder name, `/cdkp`
command and existing saved-variable names remain unchanged.
See `LICENSE`, `NOTICE` and `THIRD-PARTY.md` for source and artwork terms.
