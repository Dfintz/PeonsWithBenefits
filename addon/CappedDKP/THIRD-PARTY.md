# Source and licensing record

This is a **reduced CLM-derived addon**, not an unchanged CLM distribution or a
drop-in replacement for its libraries. It retains CLM's first-party balance and
loot model foundation, and replaces the guild policy, storage, notifications and
UI with a purpose-built single-writer implementation.

## Code included

Upstream: [Core Loot Manager](https://github.com/CoreLootManager/CoreLootManager),
revision `4548a4f37db929abb1121bcfba56c68a45d5cbb7`, Apache-2.0.
The complete license is in `LICENSE`; upstream attribution is retained in `NOTICE`.

| Distributed file | Upstream source | Changes |
| --- | --- | --- |
| `Models\PointInfo.lua` | `ClassicLootManager/Modules/Rosters/RosterManager/PointInfo.lua` | Retains model construction and spent/received/blocked accounting; standalone integer DKP, cap and separate refund-forfeiture accounting replace rounding/utility dependencies. |
| `Models\Loot.lua` | `ClassicLootManager/Modules/Loot/LootManager/Loot.lua` | Retains loot model and accessor structure; local entry snapshots and shared account identifiers replace upstream ledger/profile/GUID interfaces. |

Both files carry prominent modification notices. All other shipped Lua is original
code licensed Apache-2.0. No third-party library is bundled. The only bundled
image, `Media\Icon.tga`, comes from the guild's own logo and is **not** covered by
Apache-2.0 (see the 0.1.30 note below). Native Blizzard frame templates and
textures are referenced from the installed client, not copied into the package.

The 0.1.57 guild setup wizard (`GuildSetup.lua`), read-only projection
(`MemberView.lua`) and Forever transport/UI adapter (`MemberViewUI.lua`) are
original Apache-2.0 code. They use this addon's own ledger and wire format;
no additional addon, library or artwork is bundled.

The 0.1.58 fixes (guild restore, setup rank reading, officer and member
refresh handling, and counts-only Council wording) are original Apache-2.0
changes to existing files. No code, library or artwork was added.

0.1.59 renames the TOC title to **PwB Loot** and makes `/pwb` the main command
(`/cdkp` remains an alias). The rename was contributed by Zsolt Dollenstein in
PeonsWithBenefits#8 and ported here. It changes text and slash registration
only; the CLM credit in the TOC Author line, `LICENSE`, `NOTICE` and this record
is unchanged, and no code, library or artwork was added.

0.1.60 removes the `/cdkp` alias and the in-game notices that called
guild-confirmed Forever paths untested. It changes text and slash registration
only; no code, library or artwork was added.

0.1.61's Guild Master action for clearing an empty unreadable journal
(`Storage.lua`, `Guilds.lua`, `UI.lua`, `RaidStart.lua`) is original Apache-2.0
code. No third-party code, library or artwork was added.

0.1.62's typed-`/reload` finish for that clear, the Guild Setup rank-based role
picker (`GuildSetup.lua`), the Guild roster bulk review (`RosterUI.lua`,
`MemberMenu.lua`, `RaidStart.lua`) and the uploader's opt-in Guild Master-only
publishing policy (`tools/`) are original Apache-2.0 code. No third-party code,
library or artwork was added.

Version 0.1.50's automatic winner announcement and commit notification wiring in
`DistributionUI.lua` and `UI.lua` are original Apache-2.0 code. They reuse the
addon's client boundary and resolved loot state; no third-party code, library
or asset was added. CLM LICENSE, NOTICE and modified-model notices are unchanged.

The 0.1.53 profile consolidation (`Rulesets.lua`, its policy/auction/replay
integration, centered bid controls and navigation/settings changes) is original
Apache-2.0 code. PWB behavior implements the guild-provided rules and approved
first-raid amendment, not another addon's implementation. No third-party library,
code or asset was added; CLM LICENSE, NOTICE and modified-model notices remain.

The 0.1.54 prepared-approval binding, standing tie rolls, backdated boss-credit
decay, private bid-removal notices and Home correction summaries are original
Apache-2.0 changes to this addon's existing modules. No external implementation,
library, protocol or asset was copied or added. CLM LICENSE, NOTICE and the
modified-model notices remain unchanged.

The 0.1.55 configurable guild methods, journal-backed settings, cap/decay
integration, popup extensions and public rules rendering are original
Apache-2.0 code implementing the guild's approved decisions. No third-party
source, library, protocol or asset was added. CLM attribution and modified-model
notices are unchanged. Local simulator screenshots are development evidence,
not bundled game assets or an in-game compatibility claim.

The 0.1.53 DKP Rules council intake (`CouncilAnswers.lua`, and the council
popup changes in `Participation.lua`, `ParticipationUI.lua` and
`DistributionUI.lua`) is original Apache-2.0 code. The MS/OS/Pass idea is common
loot-council practice; no RCLootCouncil or other addon code, protocol, data or
asset was copied, and no library was added.

The 0.1.53 game-UI changes (the native right-click menu in `MemberMenu.lua`,
the Options > AddOns page in `UI.lua`, the opt-in metal frames in `Bootstrap.lua`,
`Settings.lua` and `Preferences.lua`, and the diagnostics line in `Client.lua`) are
original Apache-2.0 code. At runtime they call the installed client's `MenuUtil`,
`Settings` and `NineSliceUtil` APIs and its named `ButtonFrameTemplateNoPortrait`
and `GenericMetal` layouts. The Forever interface source was read only to confirm
those names and signatures; no Blizzard code, layout data, atlas or texture is
copied or bundled, and no library was added.

Version 0.1.44's `ChatClaims.lua` and its Distribution integration are original
Apache-2.0 code. They add no third-party parser, library or assets. CLM LICENSE,
NOTICE and the existing modified-model notices are unchanged.

Version 0.1.43's `Storage.lua` and compact SavedVariables reader are original
Apache-2.0 code. They reuse this addon's own JSON encoder/decoder; no compression,
serialization or other third-party library was added. CLM LICENSE and NOTICE
remain unchanged.

Version 0.1.44's member context menus, interface toggles, corner resizing and debug
presentation are original Apache-2.0 code. The resize grip consists of original
colored texture bars. No third-party code or assets were added. WowSim is used
only as an external local development aid; its source is not licensed for
redistribution and is not included in this repository or addon.

Version 0.1.44's Raid night flow changes (award dialog over Raid night, inline post-award
announcement, automatic selection of a newly opened item, finished-copy story from the
journal, and the Start call preview in `Rolls.Preview`) are original Apache-2.0 code.
Publicly documented behavior of popular loot addons (Gargul, RCLootCouncil, CEPGP and
Core Loot Manager: rule-ordered candidate lists, an item list that moves on to the next
item, award history) informed the design as general ideas only. No code, text, data or
assets from those addons were copied, and no library was added.

Version 0.1.45's character-name handling in `Client.lua` (and its use in
`SyncUI.lua`, `ParticipationUI.lua`, `ChatClaims.lua` and `RollCapture.lua`) is
original Apache-2.0 code. OneForAll, EUI Standalone Forever Essentials, Syndicator,
GuildsForever and AKForeverTooltip, as installed or published, were read only for
what the Forever client returns for names and realms; none of their code, text or
assets was used, and no library was added. Core Loot Manager `LICENSE` and
`NOTICE` remain unchanged.

Version 0.1.46's group test (`GroupTest.lua`, `GroupTestUI.lua`, and the test channels
added to `Practice.lua`, `ParticipationUI.lua`, `SyncUI.lua`, `Sync.lua`,
`SyncApprovals.lua`, `SyncMerge.lua`, `RollCapture.lua` and the windows that use them)
is original Apache-2.0 code. It reuses this addon's own Wire format, popup and sync
transports and the client's addon-message APIs; no library, asset or data was added.

Version 0.1.47's raid check (`RaidCheck.lua`, `RaidCheckUI.lua`, and the
changes that connect it in `UI.lua`, `RaidStart.lua`, `Settings.lua`,
`Preferences.lua`, `Console.lua` and `Client.lua`) is original Apache-2.0 code. The
consumable list is the guild's own, from its Discord. Item IDs, effect durations and
buff spell IDs were looked up on Wowhead's WoW: Forever database on 2026-12-03; they
are facts about the game, and no Wowhead text, tooltip, icon or other asset was
copied. Client API names were checked against the Atraeau/WoW-Addons API export
(Forever build 70790); none of its code was used. No library was added, and Core
Loot Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.47's readable-windows change (font copies and row styles in
`Bootstrap.lua`, used by every window module) is original Apache-2.0 code. It uses
only the game's own fonts and textures (the ready-check tick and the quest-title
highlight); no font, image, library or code from another addon was added. Its other
fixes (`C_Item` item reads in `Client.lua`, clock-based message tokens through
`Wire.Token`) are original code too.

The blind auction, price rule and weekly decay added after 0.1.47 (`Auction.lua`,
`AuctionBids.lua`, and the changes that connect them in `Rules.lua`, `Rolls.lua`,
`Policy.lua`, `Ledger.lua`, `Teams.lua`, `Console.lua`, `Settings.lua`, `UI.lua`,
`Overview.lua`, `DistributionUI.lua`, `History.lua`, `ChatClaims.lua`,
`Participation.lua`, `ParticipationUI.lua`, `GroupTestUI.lua`, and the uploader's `tools/capped_dkp_ledger.py`, `tools/capped_dkp_replay.lua` and
`tools/capped_dkp_publish.py`) are original Apache-2.0 code. Core Loot Manager's
own auction engine was not restored or copied, and no code, text or asset from
another loot or bidding addon was used. No library was added, and Core Loot Manager
`LICENSE` and `NOTICE` remain unchanged.

Version 0.1.49's bid-popup checks (the group DKP list in `Participation.lua`, and
the centred layout and whole-DKP bid box in `ParticipationUI.lua`) are original
Apache-2.0 code using only the client's own frames and addon messages. No library,
asset or code from another addon was added; Core Loot Manager `LICENSE` and
`NOTICE` remain unchanged.

Version 0.1.51's Raid night loot intake (`LootCapture.lua`, and the changes that
connect it in `DistributionUI.lua`, `CaptureReviewUI.lua`, `OverviewUI.lua`,
`UI.lua` and `Console.lua`) is original Apache-2.0 code that uses only the
client's own frames and loot APIs. No library, asset or code from another addon
was added; Core Loot Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.44 also adds `Teams.lua` (categories and teams) and `WeekUI.lua` (the
week calendar), and changes existing files for the raid-night decisions (tier-token
price, major-upgrade mark, Loot Master takeover, raider screen), class colours and
role names from guild ranks. All of it is original Apache-2.0 code that uses only
the client's own APIs; no library, asset or data was added. Guilds Forever, which
publishes no licence, was read only for its addon-message prefixes and saved-variable
names, to check that they don't clash with this addon's; none of its code, text or
assets was used. Core Loot Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.27's `SHA256.lua`, `Snapshot.lua`, readiness changes and offline
Python identity tool are original Apache-2.0 implementations. SHA-256 implements
the public algorithm/constants in FIPS 180-4 and optionally uses built-in client
bit operations. No cryptographic library is bundled. ProbablyFineDKP and Absolute
Raid Management informed general reliability/workflow ideas only; their code,
protocol implementation, assets and datasets were not copied. Upstream CLM
LICENSE and NOTICE remain unchanged.

Version 0.1.28's sequenced popup acknowledgements, bounded retry/queue logic,
personal summary, private raid-end report and offline transfer comparison are
original Apache-2.0 implementations of general reliability ideas. No source,
protocol implementation, assets or datasets from ProbablyFineDKP or Absolute
Raid Management were copied. No library/service dependency was added.

Version 0.1.29's command fixes (load-time `appealfile` registration, GitHub-ledger
report/prompt wording and officer encounter wording) are original Apache-2.0
changes. No third-party code, dependency or asset was added; upstream `LICENSE`
and `NOTICE` remain unchanged.

Version 0.1.30's minimap button, its saved setting and the `/cdkp minimap` toggle
are original Apache-2.0 code. No minimap-button library (such as LibDBIcon),
LibDataBroker or other addon code was copied or bundled; the button uses the
client's own `Interface\Minimap` textures by path. `Media\Icon.tga` is the crest
from the Peons With Benefits guild logo, supplied by the guild, then cropped,
scaled to 64x64 and saved as TGA for this addon. Rights to the logo stay with its
owners: it is **not** licensed under Apache-2.0 and is not covered by `LICENSE` or
`NOTICE`. For 0.1.53 the guild confirmed rights-holder permission to redistribute
the supplied artwork in the addon, uploader, public source and guild page. This
does not relicense the artwork. Upstream `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.3 compared public native Forever addon behavior/API patterns in
`prijkes/WoWForeverAddons` revision `16f0a48448d8cd4cf62afad13124ebba614e8d09`
(MIT, copyright 2026 Jpnewby) and `ajkatz/AKForeverTooltip` revision
`740bd5029d60fcb3b88effe71ffb57c2b7813377` (MIT, copyright 2026 Purrdee).
No code/assets/libraries from either repository are distributed or required.
See `COMPATIBILITY.md` for the source observations and limitations.

Version 0.1.4's `Participation.lua` and `ParticipationUI.lua` are original
Apache-2.0 implementations, not CLM or Forever Loot Manager communication code.
No serializer, compression, event or networking library was copied or bundled.
The protocol uses fixed bounded fields, not executable Lua or imported journals.

Version 0.1.6's `Overview.lua` and `OverviewUI.lua` are original Apache-2.0
implementations. Native loot API declarations were inspected for signatures;
no upstream loot-frame implementation, assets or dependencies were copied.

Version 0.1.7's `DistributionUI.lua` and distribution projection are original
Apache-2.0 code. Public RCLootCouncil workflow documentation, Method Raid Tools
feature descriptions and Forever addon listings informed general organization
only (item queue, candidate table, history and clear outcome states). No code,
data, artwork or UI assets from those addons were copied. No council-vote,
auction, synthetic-roll or automated-trade implementation is included.

Version 0.1.8's `Preferences.lua`, `CaptureReviewUI.lua`, roster display filters
and shared-alt details are original Apache-2.0 implementations. They introduce
no bundled dependency, database, external service or copied addon asset.

Version 0.1.9's `RaidStart.lua` and guided setup/run forms are original
Apache-2.0 code. General onboarding and checklist patterns informed organization
only; no addon code, assets, guide data or external dependency is included.

Version 0.1.10's hybrid Need selection, historical policy marker and protocol-3
changes are original Apache-2.0 code implementing the guild's adopted decision.
No external addon implementation, library, asset or data was copied.

Version 0.1.11's current-policy settings screen and progression allocation
pricing update are original Apache-2.0 code. Settings forms reuse the existing
validated journal commands; no dependency or external service was added.

Version 0.1.17's `Practice.lua`, fictional scenarios, context isolation and
test-mode UI changes are original Apache-2.0 code. Version 0.1.16's CSV/JSON
serializers are also original. No third-party test framework, serializer,
communication library, addon code or asset was bundled for either feature.

Version 0.1.18's membership snapshots, rank mappings, cap reserve/history,
floor-aware loot phases and progression updates are original Apache-2.0 code.
The adapted `Models\PointInfo.lua` now subtracts nonspendable reserve from
active balance and carries an updated modification notice. Public Forever
API declarations were consulted only for availability limitations; no guild
addon code, guide data, assets or dependencies were copied. Upstream
`LICENSE` and `NOTICE` are unchanged.

## Deliberately excluded

Version 0.1.20 adds the original Apache-2.0 `Policy.lua` reducer/helpers and
prospective adoption, permanent reserve forfeiture, verified-rank cache,
pending credits, matrix eligibility, group/reset, discipline, bank and cutover
workflows. Existing models and historical reducers remain licensed as above.
No guide classifications, addon source/assets, dependencies or new client API
implementations were copied. Upstream `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.21 adds original ordered pending-credit settlement and audit/UI
changes under Apache-2.0. No new dependencies, guide data or third-party code
were added; upstream `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.22 adds original event-versioned pending-credit holds and
Full-before-Trial Greed resolution/UI. No third-party code or dependencies
were added; upstream license/attribution files remain unchanged.

Version 0.1.23 adds original pre-verification pending-credit holds and historical
departure reconciliation checks. No dependencies or third-party code were added.

Version 0.1.33 adds the original Apache-2.0 `RosterUI.lua` window, rank-to-role
sync rules, solid-window helpers and the reworked `Settings.lua` layout. No
dependencies, UI libraries or third-party code were added.

Version 0.1.34's bulk roster proposal, attendance review, export cache and
fixed-price tooltip changes are original Apache-2.0 code. GuildOS and GuildPilot
were compared as design references only; no code or assets from them or any
other addon were reused. No dependency was added; upstream `LICENSE` and
`NOTICE` remain unchanged.

Version 0.1.35's history projection, optional local roll suggestions, award
review and post-commit announcement UI are original Apache-2.0 code. No addon
source, library or asset was reused or added; the announcement uses the client's
native chat API only. Upstream `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.36's standings, history layout/detail, incremental exports and
client-format roll parser are original Apache-2.0 code with no new dependency.
EllesmereUI's [official site](https://ellesmereui.com) and
[static unlock preview](https://ellesmereui.com/media/previews/unlock-still.png)
were reviewed for generic layout-control and opt-in workflow ideas only.
Its [repository license](https://github.com/EllesmereGaming/EllesmereUI/blob/main/license.txt)
states All Rights Reserved. No EllesmereUI source, assets, fonts, datasets or
layout implementation were copied, adapted or bundled. The preview is not
shipped. Upstream CLM `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.37 modifies `Bootstrap.lua`, `CappedDKP.toc`, `Client.lua`,
`COMPATIBILITY.md`, `History.lua`, `HistoryUI.lua`, `ParticipationUI.lua`,
`Preferences.lua`, `README.md`, `StandingsUI.lua`, `THIRD-PARTY.md` and `UI.lua`
with original Apache-2.0 encounter review, read-only timelines, navigation,
checkup and layout controls. It adds `EncounterReview.lua` and `FollowUpUI.lua`,
also original Apache-2.0 code. No addon source, asset, library or dependency
was added or copied. Core Loot Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.38 modifies `Bootstrap.lua`, `CappedDKP.toc`, `COMPATIBILITY.md`,
`README.md`, `THIRD-PARTY.md` and `UI.lua`, and adds `RaidHelper.lua`,
`RaidHelperData.lua` (an empty stub), `RaidHelperUI.lua`, `Timeline.lua`,
`TimelineUI.lua` and `WipeLog.lua`. The companion tool
`tools\capped_dkp_raidhelper.py` and its tests are also new. All of it is original
Apache-2.0 code written without copying from any addon or library. Raid-Helper's
public API documentation was read only to learn the request and response shapes
of its balance and event endpoints; none of its code, assets or documentation
text was copied, and no Raid-Helper library or dependency is included. Balances,
names and events that the tool downloads are Raid-Helper's and the guild's data,
not covered by this addon's license, and the generated `RaidHelperData.lua` is
not distributed. The timeline concept and the Social Diary, GuildPilot and other
addons named in earlier reviews were design references only. WoW Logs and raider.io
are not contacted and no data, code or assets from either are included; any fact
from them enters only as text the guild curates itself. Raid-Helper's terms of
service were read for this release. They license the bot, website and API for
organising your own community's events, forbid getting around rate limits or
permissions and collecting other servers' or users' data without permission, and
forbid copying or redistributing website materials. The tool uses only the
guild's own key with at most 21 GET requests per fetch and ships none of those
materials. This is a summary, not legal advice. Core Loot Manager `LICENSE` and
`NOTICE` remain unchanged.

Version 0.1.39 modifies `Bootstrap.lua`, `CappedDKP.toc`, `COMPATIBILITY.md`,
`RaidHelper.lua`, `RaidHelperUI.lua`, `README.md`, `THIRD-PARTY.md` and `UI.lua`
with original Apache-2.0 changes and adds no addon file. The companion tools
`tools\capped_dkp_ledger.py`, `tools\capped_dkp_publish.py`,
`tools\capped_dkp_raidhelper_push.py`, `tools\capped_dkp_replay.lua` and
`tools\README.md`, with their tests, are new and original. They use only the
Python standard library and Lua 5.1, are not part of the addon package, and add no
dependency. They were written without copying from any addon or library.
GuildOS and GuildPilot (both MIT) and the other addons named in earlier reviews
remain design references only; no code from them was reused, so no MIT notice is
required. The publisher posts only to a Discord webhook URL that the guild
supplies, using the standard library, at most 50 messages per run; Discord's
terms were not reviewed for this release. The push tool writes only to the guild's
own Raid-Helper server, one `set` per linked member, with a pause between
requests (one second by default), no retries and a stop at the first error or
HTTP 429. That follows the terms summarised above (own community, no getting
around rate limits), but Raid-Helper publishes no numeric limit, so the first
live run should be a single member. The generated page and `history.json`
publish player names and DKP balances; they omit notes, disciplinary findings and
the name of whoever recorded, checked or approved each event.
Whether to publish that is the guild's decision and a data-protection question,
not a licensing one; this is not legal advice. Core Loot Manager `LICENSE` and
`NOTICE` remain unchanged.

Version 0.1.40 adds `SHA256.lua` (an implementation of FIPS 180-4), `Chain.lua`,
`Wire.lua`, `Sync.lua`, `SyncApprovals.lua`, `SyncHandover.lua` and `SyncUI.lua`
for in-game journal sync, remote approvals and Loot Master handover, and modifies
`Bootstrap.lua`, `CappedDKP.toc`, `Console.lua`, `COMPATIBILITY.md`, `README.md`
and `UI.lua`. All of it is original Apache-2.0 code. It uses only the client's own
addon-message API. It was written without copying CLM's comms or sync modules,
the excluded event-sourcing library or any other addon or library, and it does
not implement their protocols.

Version 0.1.41 adds `Outbox.lua` and modifies `Bootstrap.lua`, `CappedDKP.toc`,
`COMPATIBILITY.md`, `README.md`, `THIRD-PARTY.md` and `UI.lua`. These are original
Apache-2.0 changes. The new files below are original Apache-2.0 code written
without copying from any addon or library, and they are not part of the addon
package:

- `tools\capped_dkp_savedvars.py`, `capped_dkp_github.py`,
  `capped_dkp_companion.py`, `capped_dkp_uploader.py`, `capped_dkp_fluent.py`,
  `CappedDKP Uploader.pyw`, `CappedDKPLauncher.cs`, `build_uploader_portable.py`,
  `capped_dkp_ci.py` and `capped_dkp_scaffold.py`;
- the `ledger-repo-template\` folder;
- their tests.

They use only the Python standard library (with Tkinter for the window), the C#
compiler that ships with Windows, Git and, for the replay, Lua 5.1. The window's
Windows 11 look is drawn with Tk and system fonts; no Fluent, WinUI or other
design-system code, font or icon is bundled.

The workflows call three GitHub actions by full commit, each under its own
licence and not copied into this project:

- `actions/checkout` v7.0.1
- `actions/upload-pages-artifact` v5.0.0
- `actions/deploy-pages` v5.0.1

The scaffold copies this addon's `LICENSE` and `NOTICE` into the ledger
repository's `.cdkp\` folder with the vendored tools and rule modules.

The portable uploader zip bundles the CPython runtime of the Python that built it,
which includes OpenSSL, libffi and Tcl/Tk. Its `THIRD-PARTY-NOTICES.txt` and
Python's own `LICENSE.txt` carry their terms. The build refuses to run if that
`LICENSE.txt` lacks any of them. The runtime is not in the addon zip. Core Loot
Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.44: `SyncMerge.lua` (offers of plain account changes
from a forked Loot Master to the ledger writer) is new. It modifies `Sync.lua`,
`SyncUI.lua`, `CappedDKP.toc`, `README.md`, `THIRD-PARTY.md` and
`UX-TEST-AND-IMPROVEMENT-PLAN.md`, and `tests\test_capped_dkp_sync_merge.py` is new.
All of it is original Apache-2.0 code written without copying from CLM's comms or
sync modules, the excluded event-sourcing library or any other addon or library. It
uses only the client's own addon-message API and adds no dependency. Core Loot
Manager `LICENSE` and `NOTICE` remain unchanged.

Version 0.1.42 adds `OfficerNotes.lua` and modifies `Client.lua`, `Console.lua`,
`CappedDKP.toc`, `COMPATIBILITY.md`, `README.md` and `THIRD-PARTY.md`. These are
original Apache-2.0 changes written without copying from any addon or library.
They use only the client's own guild-roster API. The page-link format they write
matches this project's own publisher in `tools\`. No dependency was added, and Core
Loot Manager `LICENSE` and `NOTICE` remain unchanged.

CLM's `NOTICE` specifically assigns libraries their own licenses. Its packaging
configuration is not permission to relicense those libraries.

- `SamMousa/lua-eventsourcing` v1.7.0,
  `12dfcc569287c57f8880d81658d71deb2be9c3d4`: no explicit grant verified in the tag's
  license files, package metadata, TOC or readme. Entirely absent.
- `CoreLootManager/EventDispatcher` v1.1.2,
  `7c775faecc4dd65ecc2bfd704f56682604052e05`: same verification gap. Entirely absent.
- All upstream `Libs` content and build externals are excluded: LibStub, Ace3,
  CallbackHandler, lib-st, LibCandyBar, LibLogger, LibDBIcon, LibDeflate,
  LibSerialize, LibUIDropDownMenu, LibSharedMedia, SharedMediaWidgets,
  LibDataBroker, LibDeformat, LibExpiringTimer, ChatOps, LibJsonLua and LibLuaXML.
  Their licenses are therefore not asserted or relied upon.
- CLM's upstream XML loaders, build metadata, auctions, comms, sync, integrations,
  GUI and media are not shipped. No hidden build-time dependency download occurs.
- No Forever Loot Manager code, data, artwork or assets are used.

`Ledger.lua` is a new local transaction/replay journal, and `Dispatcher.lua` is a new
local callback notifier. They were written for this addon's data model, without
copying either excluded library. They **do not** implement those libraries' APIs or
network protocols. In particular there is no upstream guild synchronization,
compression, remote trust, or multi-writer merge capability.
