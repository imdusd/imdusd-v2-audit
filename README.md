# imdUSD v2: audit snapshot

## Day 1 (this snapshot: the wave-8b fixes on the structure pass)

This snapshot is the DAY-1 build of v2, "hub and spokes". It changes the single-Ledger design that the later sections
describe (as audited in waves 1-5b); where the two differ, this section is right. No launch date is set and nothing
here is deployed.

- **Token.** `ImdUSD` has exactly three minters, each fixed once: the chain's core `Ledger` and the `MinterHub` (both
  wired by the deployer), and one bridge, set once through `Parameters`' 48 h `SET_BRIDGE` and checked by
  `ImdUSD.checkBridge` against the token's immutable LayerZero endpoint (`lzEndpoint`, a constructor argument) and this
  chain's Parameters, Ledger, Safe and Treasury. The old peg keeper slot is gone and the v1 `Migrator` is no longer a
  minter: it is a hub spoke. No owner, upgrade, pause or rescue.
- **Core: blue chips only, one per chain (Ethereum, Robinhood Chain 4663, Base).** `Ledger` (+ `LedgerSettlement`),
  `Pricer`, `Liquidator`, `Redeemer`, `Treasury`, `Parameters` (+ `ParametersRules`), `SavingsVault`, the blue `Backstop`
  sleeve and its standing bid, Chainlink-priced types only (Ethereum: ETH, wstETH, cbBTC, WBTC, sUSDS and a USDC
  MetaMorpho vault; 4663: ETH and staked USDG; Base: ETH, cbBTC, wstETH). Stripped out of the core (into the house, or
  removed): swarm-priced feeds, NHI, the depth rule, the twin rule, the live payout leg, seats, stock tokens, `writeOff`,
  the edge sleeve, the Allocator, PEG positions. Day-1 changes in the core: the unbacked brake also reads the hub
  (`LedgerBase._checkBrake`: core bad debt less Treasury imdUSD, plus `hub.unbacked()` less
  `min(exoticMargin, hub.exoticUnbacked())`, against `unbackedBrake x feeBase()`; `Parameters.exoticMargin`, kind
  28); the standing bid runs as a self-call inside a try (`Liquidator.standingBid`), so any revert in it falls back to
  the caller path; every instant lower clamps and never reverts on a value that already stands, and drops nothing queued (the Safe's
  incident batch is `[timelock.cancelAll(target), act]`; see "Structure pass"); retired kinds are refused, alone and in a BATCH. Every number a liquidation reads is
  held per version of the type's liquidation record, and a harsher change reaches open positions only 7 days after it
  is applied (see "Goal-audit fixes").
- **Minter hub** (`src/hub/MinterHub.sol`). One governed contract, one row per spoke (16 for its life): a cap per row, a
  total cap, and an exotic cap over the exotic rows. `used_s = outstanding_s + bad_s + covered_s`. A spoke mints inside
  its room and burns its own balance; it reports losses (`reportLoss`), which the pooled reserve (spokes' fee shares,
  `payReserve`) pays at once, non-exotic rows first; a reserve-paid loss stays counted against its row as `covered`
  (no room comes back) until imdUSD is paid back into the reserve (`repayReserve`, anyone; the spoke's `restore`) or the
  Safe releases it (`RELEASE_COVERED`, 48 h). The Safe can mark a suspected loss (`markLoss`) and freeze a row at once.
  It deploys with its totals and no rows: every spoke arrives by a 48 h `ADD_SPOKE`.
- **Spokes.**
  - **Stable module** (`src/peg/StableModule.sol`, `ERC4626Adapter.sol`): 1:1 mint and exit against USDC and USDS
    (Ethereum), USDG (4663) and USDC (Base). Minting only while the stable's Chainlink feed is fresh and in band, and was
    in band over the reopen delay; exits always open (no pause), at a fee that rises as the liquid reserve falls. A leg's
    reserve beyond its idle buffer may sit in one listed ERC-4626 vault through an adapter; the vault path is stateless
    (an exit pays idle first, then calls the vault; a vault that fails or pays short reverts that exit and nothing is
    recorded) and day 1 places no vault: every leg is idle. The
    imdUSD/stable pool's `PegHook` is FEE-ONLY now: it charges the toll on swaps away from $1 and sweeps it to the module
    (no keeper mint, no buffer, no TWAP).
  - **IMD house** (`src/house/`, Ethereum only): the audited v2 core of waves 1-5b, re-homed as an exotic hub spoke for
    sIMD and identity.md seat loans. It mints only through `hub.mint` on a borrow, books interest (never minted), is
    NOT redeemable (no Redeemer), and keeps its own `Parameters`, `Pricer`, `Treasury`, `Liquidator`, the swarm-priced
    feeds, the depth rule, the seat auctions and the edge sleeve's first loss (paid in kind only inside
    `Ledger.reportLoss`). It lends nothing new while it owes the hub anything. Since the structure pass it is the core's code
    (`src/common/`) plus an override layer, and the house code no day-1 plan deploys (`src/house/{dex,earn,peg,stocks}`,
    the house Allocator, `RateManager`, `MarketHoursFeed`, `MarketCalendar`) is removed.
  - **Fixed loans** (`src/spokes/FixedLoans.sol`, Ethereum only): imdUSD lent against sIMD for a fixed term at a price
    governance sets; no feed, no liquidation. After expiry and a grace anyone forfeits a loan and its shares sell by a
    falling-price lot; a lot's loss is reported to the hub.
  - **Morpho lender** (`src/morpho/`) with the stock oracle (`src/stocks/StockOracle.sol`, `MarketCalendar2.sol`): on
    4663 it mints imdUSD into Morpho markets of Robinhood stock tokens; the oracle (design S) prices a market at the
    lower of the feed's last two rounds, only in a regular session and only while they differ by at most JUMP, with
    both answers inside [MIN_ANSWER, MAX_ANSWER] and none during the chain's sequencer grace (see "Goal audit"). In scope
    from wave 7. Base deploys a blue-chip lender with no market and no hub row.
  - **Migrator** (v1 -> v2, 1:1), an exotic spoke, added last and small.
- **Bridge** (`src/bridge/ImdBridge.sol`): the wave-5 bridge, with several routes. Topology is a star: every chain links
  to Ethereum only (`script/LzPaths.sol` declares chains and paths; `script/launch/BridgeBatch.s.sol` writes each path's
  Safe files). Every limit, meter, breaker and delay is per path. A forged payload is refused before it executes by two plain switches
  (`voidPayload(hash)` everywhere, `refuse(srcEid, sender, nonce, hash)` at one nonce, keyed by path, nonce and hash: the
  sender is only logged), each lifted only by its own 48 h
  change; hold, RELEASE / DROP and the endpoint acts are gone (see "Structure pass").
- **Governance.** A 2-of-3 Safe per chain (no guardian, no separate freezer): every loosening is queued by the Safe in the chain's one `Timelock`
  (`src/gov/Timelock.sol`), waits 48 h in public and lands only when the Safe executes it (within 7 days of its ETA),
  validated again at execute; every tightening is instant and drops nothing queued.

**Wave 8b fixes** (this snapshot, the sixteenth commit; see "Wave 8b fixes"): the public wave-8b audit's 2 mediums and
17 lows and info findings (four panels on `3756d88`), each fixed in code with a regression test or, for four, stated in
NatSpec and in "Known issues after wave 8b".

**Structure pass** (the fifteenth commit, `3756d88`; see "Structure pass"): governance through one Timelock per
chain, a stateless stable-module vault path, one Ledger for the core and the house, and the bridge's refusals as two plain
switches; the Known issues refreshed for it ("Known issues after the structure pass").

**Bridge re-proposal fix** (in the fifteenth commit, found before the structure pass; see "Bridge re-proposal fix"): one bridge fix found while
framing the next audit panels (W8-D1), and three corrected Known-issues lines.

**Goal-audit-2 fixes** (the fourteenth commit, `71c3edf`; see "Goal-audit-2 fixes"): goal audit 2's 43 findings, each
fixed in code with a regression test or stated in "Known issues after the goal audit" (tagged "goal audit 2").

**Goal audit 2** (sent on the thirteenth commit, `619ffff`; see "Goal audit 2"): 47 items over 21 framing sheets
(`audit/goal2/`), on the code changed since `ff1c192` and where mechanisms meet.

**Goal-audit fixes** (the twelfth commit, `52ade16`; see "Goal-audit fixes"): the goal audit's 50 findings, each fixed in
code with a regression test or stated in "Known issues after the goal audit", and the Known issues refreshed.

**Goal audit** (sent on the eleventh commit, `ff1c192`; see "Goal audit"): one audit of the whole day-1 contract system
at once, 50 items, each reading its framing sheet `audit/goal/<key>.md` at `ff1c192`. Not in it: the keepers, the launch
tooling.

**Wave 7 panels** (sent on the tenth commit, `ab136ba`): 1 the hub and the core brake, 2 the stable module's exit, 3 fixed
loans and the house loss path, 4 the Morpho lender and the stock oracle (a first audit), 5 the bridge.

**Wave 6 panels** (sent on the ninth commit, `5719b27`): 1 the hub and the core's day-1 changes, 2 the stable module and
the toll, 3 the IMD house as deployed, 4 fixed loans, 5 the bridge (a re-check). Not in wave 6: the Morpho lender and
stock oracle, the keepers, the launch tooling.

**Launch numbers are PLACEHOLDERS.** Every cap, line, limit, seed minimum, margin and fee in the launch configs
(`script/DeployConfig.sol`, `script/LzPaths.sol`) that governance has not yet set is marked `PLACEHOLDER(...)` in the
source. A placeholder's size is not a finding; a property that fails at a value governance may set is.

**No rehearsal of the day-1 launch has been run.** The fork suites deploy the day-1 configs on forks of each chain, but
the staged launch (deploy, the Safe's files, opening the bridge) has not been rehearsed end to end, and the launch
tooling is not in this repository.

After the "Wave 8b fixes", "Structure pass", "Bridge re-proposal fix", "Goal-audit-2 fixes", "Goal audit 2", "Goal-audit fixes", "Goal audit" and "Wave 7" sections below, the rest of this README up to "Audit history" describes the v2 core as audited in
waves 1-5b; that code now lives on
as the blue-chip core plus the house, and its launch plan (12-07, a beta) is superseded by this section.

## Wave 8b fixes (this snapshot)

The sixteenth commit of this repository; everything else is as in the fifteenth (`3756d88`, the structure pass). It carries
the fixes of the public wave-8b audit, four panels sent on `3756d88`: 1 the stock oracle
([`9b4bcfb2`](https://explorer.imd.fun/jobs/9b4bcfb2-97ee-46fd-872a-183259ae0c87)), 2 the house first loss
([`dc6543cf`](https://explorer.imd.fun/jobs/dc6543cf-c07d-45cb-9e5c-ddbff62f8e23)), 3 the liquidation record
([`807f437c`](https://explorer.imd.fun/jobs/807f437c-509a-4814-b76c-c8eb663b3bb3)), 4 the bridge acts
([`27a9d5f6`](https://explorer.imd.fun/jobs/27a9d5f6-952b-43bd-a721-cd0dc399b3ad)). The judges reported 0 high / 2 medium /
15 low / 6 info; two of the infos are findings (L13, L17), the others answer the objectives' questions. Below, M1-M2 are
the mediums and L1-L17 the lows and the two info findings, numbered by panel. We reproduced or read every one on `3756d88`
before fixing it. Each is fixed in code with a regression test that fails on the code before the fix, or (marked "docs
only") stated in NatSpec and in "Known issues after wave 8b", with a test that pins the stated behaviour.

Mediums:
- **M1** (panel 1): a forced release proposed before the Safe's incident batch `[timelock.cancelAll(lender), refuse(id)]`
  survived it, and anyone could land it at its ETA, re-pricing a market the Safe had refused. `StockOracle.forceRelease` is
  now governor-only (`NotGovernor`): only the Safe lands it, like every Timelock execute (`StockOracleMultiplier`: a
  stranger's call reverts).
- **M2** (panel 3): `_bindAt` postponed every pending liquidation-record version the new one was no harsher than,
  including a MIXED version's relief, so a softening could get an untouched position liquidated inside its own
  `RISK_GRACE`. The postponement is deleted: no stored `bindAt` ever moves (`W8bMixedPostpone`; `PanelParams` M10, core and
  house, now expects the superseded raise to bind at its own `bindAt`, after its full grace).

Panel 1, the stock oracle:
- **L1**: `proposeForce(uint32 id)` and `forceRelease(uint32 id)` name the freeze they act on (`NoForce` unless
  `id == freezeId`), so a signed call held while the multiplier moved again cannot arm or release a newer freeze (`W8bL1`).
- **L2**: an unreadable `effectiveAt()` fails closed (the market reads frozen and `sync` records only `heldAt`), and the
  constructor refuses a token whose `effectiveAt()` cannot be read (`W8bL2`; `Goal2StockOracle` W7 now asserts the closed read).
- **L3** (docs only): the `StockLiquidator` seize is capped by the collateral, not by the debt; the keeper sizes a
  debt-closing seize under the debt by a margin and re-sends smaller on a revert (NatSpec; `W8bL3`).
- **L4**: `sync` measures `STEP_SETTLE` from `syncedAt` to the new change's `effectiveAt`, not to the call, so a late sync
  cannot release two quick small steps as two settled ones (`W8bL4`; the `StockOracleMultiplier` O8 case that asserted the
  late release now asserts the freeze).

Panel 2, the house first loss:
- **L5**: a held token that is priced but refused is judged dust at max(the live high, `lastHigh`), so a material holding is
  no longer skipped as dust at a stale price: the report waits (`W8bL5`). A token with no price is unchanged.
- **L6**: `netVested` (and the loss-block test) nets min(the booked edge bad debt, what a cover can collect, `collectable()`),
  so a bucket converting during an open wait no longer takes the interest the report cancels from existing holders (`W8bL6`).
- **L7**: the Treasury's `coverBadDebt` writes the type's surplus and `BadDebtCovered` from what the Ledger took (a balance
  difference), not what it offered (`W8bL7`; the core takes the whole amount, unchanged there).
- **L8** (docs only): a chain of short first-loss waits keeps every request matured since the chain began payable for as
  long as the chain lasts (`BackstopCommon` NatSpec; `W8bL8`).

Panel 3, the liquidation record:
- **L9**: a partial repay is held to min(the stored dust, the dust of the record the position is bound to), so inside a
  dust raise's `RISK_GRACE` a repair the bound record allows is no longer refused `DustDebt`; a borrow keeps the stored
  dust (`W8bL9`).
- **L10**: a call that moves nothing and harvests nothing (`repayFor(id, 0)`, a zero `addFor`, an empty adjust) no longer
  records accrued interest into the recorded debt, as `harvest` already did, so nobody compounds another's interest for free
  (`W8bL10`).
- **L11**: the core `Ledger.wire` is one-shot whatever the first call names: it reverts `AlreadyWired` unless both a
  Redeemer and a Liquidator are named and nothing is wired yet, as in the house (`W8bL11`).
- **L12** (docs only): `BorrowFor` / `OpenFor` carry no liquidation-record version and no rate bound (NatSpec on
  `PositionNFT.BORROW_TYPEHASH`, no typed-data change; `W8bL12` pins it and the nonce-bump defence).
- **L13** (docs only, info): the `SET_CAP` and `_liveLow` comments describe `lowerCap`'s guard as coded (1/100 of the cap
  standing, no price read).

Panel 4, the bridge acts:
- **L14**: `pause` records `pausedSince` when it closes an open path; at execute a SET_PATH lowering `inLimit`, a SET_DELAY
  shortening D and a RESET_BREAKER of a tripped path need the path paused without a break for `REOPEN_GAP` (48 h), so a
  pause made in the execute's own transaction no longer satisfies them (`PathOpen`). This also closes a stale SET_DELAY
  shortening D behind a one-block pause (`W8bL14`, `W8bL14b`).
- **L15**: refusals are keyed by (srcEid, nonce, payload hash): `refuse` and UNREFUSE keep their four words, and the sender
  is only logged; the getter is `refusals(uint32, uint64, bytes32)` (`W8bL15`; the `BridgeRefuse` line that listed a refuse
  under another sender as refusing nothing is dropped: that was the defect).
- **L16**: the block an UNPAUSE (alone or in a BATCH) is queued at is kept per operation; at execute one queued before a
  receive-library grace that ends after it reverts `GraceRunning` (`W8bL16`; `AuditW4BridgeReceiveGrace` now re-queues a
  fresh UNPAUSE after the grace).
- **L17** (info): `script/launch/BridgePathCheck.sol` also requires the breaker not tripped and `feeBps(eid) == 0`
  (`W8bL17`).

Interface changes: `StockOracle.proposeForce(uint32)` and `forceRelease(uint32)` (governor-only), `ImdBridge.pausedSince(uint32)`,
`ImdBridge.refusals(uint32, uint64, bytes32)`; the core `Ledger.wire` refuses a first call missing either module.
Mutation lists: rows added for L1, L2, L4, L5, L6, L14, L16, L17 (`W8b ...`) in the stock-oracle, house-backstop and
bridge lists, and the anchors the fixes moved updated. Tests (offline, Solar): 2,346 passed, 0 failed (363 suites: unit, invariant, house unit and invariant, the strip differential; forks not run). Sizes: not measured on this
commit (`ImdBridge` gained two mappings and the execute checks; it had 3,774 B left before the reopen-spacing change of
the fifteenth commit).

## Structure pass (the fifteenth commit, `3756d88`)

The fifteenth commit of this repository; everything else is as in the fourteenth (`71c3edf`), apart from the bridge
re-proposal fix below, which is in this commit too. The audit record (waves 3-7,
goal audits 1-2) showed that most repeat findings came from five structures. This commit changes those structures instead
of adding rules to them. No new feature; nothing deployed.

1. **One Timelock per chain** (`src/gov/Timelock.sol`, `src/Governed.sol`). Every governed contract (core and house
   `Parameters`, `Treasury`, `MinterHub`, `StableModule`, `FixedLoans`, `MorphoLender`, `ImdBridge`, `MarketCalendar2`)
   keeps its change kinds, `_validate` and `_apply` but holds NO pending change of its own. The chain's Safe queues a change
   in the Timelock (`queue(target, payload)`: the target validates it at once through `onQueue(id, payload)`), it waits
   `DELAY` (48 h) in public, and it lands only when the Safe executes it (`execute(id)`, from its ETA to ETA + `EXPIRY`,
   7 days; the target validates it again against the state then in force). Nobody else can queue, execute or cancel.
   `cancel(id)` and `cancelAll(target)` never revert. Instant tightening acts stay `onlyGovernor` functions of each
   contract, read nothing queued and drop nothing: the incident batch is `[timelock.cancelAll(target), target.<act>()]`.
   The Timelock hands each operation its id, so a target can key a record per operation (the hub's reserve mark,
   `reserveLowOf(id)`). Gone with the slots: proposal slots and slot locks, `cancel(kind)`, the 14-day apply window, every
   "instant act drops the pending proposal that would undo it" rule, `capBeforeRaise`, `FixedLoans.lowerAndAffirm` /
   `AffirmSkipped`, the bridge's propose-vs-apply (`msg.sig`) branches, the bridge settings version and trip numbers.
   `StockOracle.forceRelease` keeps its own 48 h (its governor proposes; anyone released a matured freeze, and since wave 8b only its governor does, M1): it is not a
   `Governed` contract.
2. **Stable module vault path is stateless.** An exit pays idle cash first, then the rest by a plain vault call; a vault
   that reverts, runs out of gas or pays short reverts that transaction and records nothing (no halt on a refusal, no share
   cut, no `PULL_GAS`, no `abandonVault` / `recover` / `strandedOf`, no SET_YIELD dip rule). `poke` reports only a
   shortfall on the module's own books (idle + booked); a VAULT loss reaches the hub only by the Safe's `reportLoss`.
   SET_YIELD never calls the old vault; SET_YIELD to no adapter writes the booked position off and is refused while the
   share is above 0. Day 1 places no vault: every leg is idle (the USDS leg too).
3. **One Ledger.** The core and the house are one code base: `src/common/` holds each shared contract once
   (`LedgerCommon`, `LedgerActions`, `SettlementCommon`, `LiquidatorCommon`, `ParametersCommon`, `ParametersActions`,
   `ParametersRulesCommon`, `PricerCommon`, `PricerOracleCommon`, `TreasuryCommon`, `BackstopCommon`) with a list of hooks
   at its end; `src/` and `src/house/` keep their contract names, files and constructors as the shared code plus an
   override layer (the house: lines, room, groups, edge first loss, auctions, its loss report, the sale path). Storage
   layout of each host and its delegatecall module is identical. The house code no day-1 plan deploys is removed
   (`src/house/{dex,earn,peg,stocks}`, the house `Allocator`, `RateManager`, `MarketHoursFeed`, `MarketCalendar`, the
   house copies of `PositionNFT`, `SavingsVault`, `Pulse`, `SortedPositions`, `ChainlinkFeed`, `Join`, `IFeed`,
   `FeedTraits`). Known differences kept on purpose are in "Known issues after the structure pass".
4. **Bridge refusals are two plain switches.** `voidPayload(hash)` (kept: that payload on every path and nonce) and the new
   `refuse(srcEid, sender, nonce, hash)` (that payload at that one nonce: for a replay of an honest payload at another
   nonce) are instant, read nothing, never expire, and are checked in `lzReceive` BY REVERTING, so EndpointV2 keeps the
   packet and the nonce for the honest one. Each is lifted only by its own 48 h change (`UNVOID`, kind 11; `UNREFUSE`,
   kind 12), and a payload let through after a refusal always QUEUES for the path's delay. Removed: `hold`, the hold record
   and its auto-release, RELEASE / DROP, `ENDPOINT_SKIP` / `NILIFY` / `BURN` (kinds 8-10), `InfeasibleEndpointAct`, the
   settings version (SET_DELAY is 6 words) and the trip number (RESET_BREAKER is `(14, eid)`; `tripBreaker` is
   idempotent). Nobody, the Safe included, can skip, nilify, burn or clear our packets at the endpoint (no delegate; the
   bridge calls none of them).
5. **Reopen spacing** (a review of the structure pass, R1): the old single slot kept any two applied bridge changes 48 h
   apart, which two guarantees relied on (a void sweep window after the DVN fix; `_setLimit`'s >= 96 h closed across an
   inbound lower). UNPAUSE (alone or in a BATCH) now lands, at execute, only `REOPEN_GAP` (48 h) after the path's last
   path / library / config change applied (`pathChangedAt`) and never while a live operation for the bridge would change
   that path (`ReopenTooSoon`, `ReopenWithQueuedChange`). The bridge notes such operations under each eid they change
   when they are queued (`_pathOps`) and UNPAUSE reads only those ids' liveness, so its cost follows that path's own
   changes, not the Timelock's history (600 unrelated operations: under 300k gas, `BridgeReopenSpacing` S4). Queued
   SET_DELAY / RESET_BREAKER are noted too (S5), and liveness is read by `Timelock.isLive` (T7; no payload copy, S6).

Tests (offline, Solar): 2,306 passed, 0 failed (345 suites). New suites: `Timelock`, `TimelockInvariants`, `GovGates` /
`GovGatesHouse` (every governed contract refuses strangers; every instant act lands in every Timelock state and is
idempotent), `GovHubMarks`, `StableStateless`, `OneLedger` (one test body run on the core and the house),
`BridgeRefuse`, `BridgeRefuseInvariants`, `BridgeReopenSpacing`; tests whose premise was "a stranger applies a matured
change" now assert that the stranger is refused and keep the property on what is left; tests of removed mechanisms are
deleted. New mutation list `test/fixtures/timelock/mutants.py`; the bridge, stable, hub, core and fixed-loan lists follow
the code. Findings closed by removing their code (no longer apply): BIA-F1, M08-F1, M08-F2, hold-drop F1, GTP-2, the hold
record and endpoint-act lines of waves 4-7, W8-D1 (its check is plain again), goal-2 M1 / FR2-1 (`capBeforeRaise`),
wave-7 stable L4 / M2 / FR3, wave-6 D5, fixed-loan D3 / L2 batch races. Sizes (solc 0.8.38 via-IR, from the source builds
of each step, not re-measured on this snapshot): house Ledger 24,189 B (387 B left), StableModule 4,181 B left, ImdBridge
3,774 B left before the reopen-spacing change (not measured after it), house ParametersRules 2,153 B left, house
Backstop 2,963 B left.

## Bridge re-proposal fix (in the fifteenth commit)

Found while framing the next audit panels, before the structure pass, and part of this commit. W8-D1 (Low, liveness of the
Safe's incident batch), found while framing the next audit panels: `SET_CONFIG`'s library-pin check (`UnpinnedLibrary`)
read the pins at propose, and the pins move when ANYONE applies the Safe's matured library move (`applyPending` is
permissionless). A stranger applying it one transaction in front reverted the Safe's batch [`pause(eid)`, `cancel()`,
`propose(SET_CONFIG on the libraries pinned when it signed)`], the pause included. The pin is now checked at apply only (the
`msg.sig` pattern `GraceRunning` uses); at propose an unpinned library is still floor-checked as either role (the lower
confirmation floor, an executor allowed), and a config on a library no longer pinned is refused when applied. So bridge
re-proposals land in every order, including against a stranger applying a matured library move. Tests: `W8BridgeConfigPin`
(the two proofs fail on `71c3edf` with `UnpinnedLibrary`), the stateful fuzz `testFuzz_strangersNeverRevertTheSafe` now
interleaves the Safe's library moves and config re-proposals with a stranger's apply, `BridgeReview` F1 asserts the refusal
at apply; four bridge mutation rows (`W8 D1`). ImdBridge 23,897 B under solc (679 B left). Since the structure pass the pin is a plain check at queue and at
execute again: only the Safe executes, so nobody moves the pins in front of its queue.

Corrected in Known issues (the code was right, the lines were not): the stock oracle's F1 (one wrong low costs the lender
nothing only for a borrower healthy at the honest round), and the house first-loss wait (a booked edge loss also brakes
house borrowing and freezes the house Treasury's imdUSD exits); the NatSpec of `StockOracle` (F1) and `MorphoLender`
(APPROVE) says the same.

## Goal-audit-2 fixes (the fourteenth commit, `71c3edf`)

The fourteenth commit of this repository. It carries the fixes of goal audit 2 (job
[`003a4a61`](https://explorer.imd.fun/jobs/003a4a61-770a-4c22-80c9-10df81f9d8eb), delivered on `619ffff`: 43 findings,
0 high / 1 medium / 21 low / 21 info as delivered). We reproduced or read every finding on `619ffff` before fixing it (none
unreproduced): 25 confirmed, 9 confirmed against a Known-issues line that understated them, 1 duplicate, 8 about the framing
sheets only; graded at the deploy configuration 0 high / 1 medium / 14 low / 19 info. The medium (SO-1): an issuer's
multiplier change and its reversal that no `sync` recorded (a return scheduled while the change was live made every `sync`
revert) left the rounds printed in the other unit pricing, at up to 2x, until a round in the current unit. Each code fix
has a regression test that fails on `619ffff` or on the code before the fix (`Goal2Bridge`, `Goal2StockOracle`,
`Goal2LenderPulse`, `Goal2CoreGov`, `Goal2HouseGov`, `Goal2EdgeWait`, `Goal2Fix*`, and new cases in `GoalDYieldHarvest`,
`GoalEPegToll`, `GoalESeatClaim`, `BridgeHold`, `AuditW4BridgeBurnSkipHead`; fork files `Goal2BridgeSkipStarve` on the real
EndpointV2 and `StockMultiplier`, which pins the real 4663 token's multiplier semantics) and mutation rows killed by named
tests. What was not changed in code is stated in "Known issues after the goal audit" (the lines tagged "goal audit 2").

An internal review of these fixes followed. It also covered the one goal item that did no work (the Treasury exits across
both Treasuries: its properties hold in the core and the house as deployed on day 1, with the `payNote` ordering stated).
Its findings are fixed here (`FR2-1`: `lowerCap`'s guard kept the OLDEST pre-raise cap across several raises; it now reads
the cap that stood just before the last raise applied, cleared when a new SET_CAP is proposed. `FR2-D2`: a yield source
without `highRate()` is refused at listing) or stated (`FR2-D1` the issuer can keep a stock unpriced; `FR2-D4` the house has
no owed-collateral route).

The 21 sheets in `audit/goal2/` are goal audit 2's, written for `619ffff` (see "Goal audit 2": their README:N and file:line
references point at that commit, with a list of corrections). The 50 sheets in `audit/goal/` are the first goal audit's,
written for `ff1c192`.

### What changed since the goal-audit-2 snapshot (`619ffff`)

- **Stocks.** `StockOracle.price` refuses a latest round at or before max(the token's `effectiveAt()`, `syncedAt`,
  `heldAt`); `sync` while a change is pending records `heldAt` instead of reverting, and the oracle is frozen while
  `effectiveAt` is still to come (SO-1). The step against the base is `mulDiv(diff, WAD, base, Ceil)`, saturating only when
  the ratio itself is out of range (SO-3). `MorphoLender` takes an immutable `pulse` (nonzero exactly with a calendar) and
  APPROVE refuses an oracle whose `pulse()` differs, at propose and at apply (SO-2).
- **Bridge.** `ENDPOINT_GAS` is gone: an ENDPOINT_* call that fails with no revert data (out of gas) reverts the apply
  (`InfeasibleEndpointAct`); only the endpoint's own refusal is a no-op (M08-F1). A RELEASE naming a payload is accepted at
  propose on a nonce never held (M08-F2).
- **House first loss.** The first-loss wait lives at sleeve level: `Backstop.noteOwed()` (permissionless, idempotent) is its
  one writer, called after every change to `owedBadDebt()` (liquidation, write-off, report, anyone's cover, re-listing,
  disable); waits less than `CLAIM_WINDOW` apart chain from the earliest start; zero-length waits are dropped;
  `Ledger.badSince` is removed (M05-1/2/3). `releaseEdgeMark` reads through `tick` (LRH-4).
- **Governance and the liquidation record.** The timelocked Treasury imdUSD payout is applied by the governor only (core
  and house, TGE-1). A house borrow on a position under the rate floor moves it to the floor, as in the core (XRR-1). The
  edge/Treasury interest split accrues first on every route that changes it (LRH-1). `setGenesisTarget` is refused once the
  type has debt (core and house, LRC-1). `lowerCap`'s unit guard reads the lower of the cap standing and `capBeforeRaise`
  (M1, FR2-1). Every writer of the posted depth is bounded to uint128 (LRH-3). ADD_ILK and `addGenesisIlk` refuse a yield
  source without `highRate()` (FR2-D2). The `borrowFor` NatSpec says it moves the rate to the floor (PSM-1).
- **Yield.** A position's yield mark starts at max(rate, `highRate`) on the first mark, a debt-free refresh and a deposit's
  blend (core and house; `IRateSource.highRate()`, FG-3).
- **Seats.** A second forced sale inside an open claim window keeps the earliest record (SFJ-1); SeatFeed's 20% fall bound
  rounds up (SFJ-2).
- **Peg toll and stable module.** `PegHook`'s early return tests the rate in the path's FINE units (F1). A frozen-issuer
  exit re-reads the reserve after the pull and refuses `WouldShort` (SM-M1).
- **Stated, not changed** (see "Known issues after the goal audit", "goal audit 2"): `lift` outside RISK_GRACE (LRH-2), the
  liquidation need (LRC-2), the reserve share and other reads at once (M14-2), a frozen row's report and the hub's mark
  (M3), RateFeed headroom (FG-2), the remote-leaf clock (FG-1), a rate source reverting with data (M14-1), the toll's gas
  per crossed tick (F2, the walk kept), the band's reopen after SET_BAND (SM-E2), a lending-type vault after `rebalance`
  (SM-E3), the daily mint bucket (SM-E4), the toll sweep's order (XPMF-1), the house Allocator's lowers (M2, not
  deployed), the dust reference (CBS-2 residual), the issuer keeping a stock unpriced (FR2-D1), the house owed-collateral
  route (FR2-D4).
- **Tests.** Mutation rows for every fix in the core, house, house-backstop, bridge, stable-module, peg-hook, stock-oracle
  and morpho-lender lists (each killed by a named test); the core survivor "B-harvest unpriced" is killed
  (`GoalFixD2BoundQuote`).

## Goal audit 2 (the thirteenth commit, `619ffff`)

A second goal audit, framed on the thirteenth commit: 47 items, each reading its framing sheet **`audit/goal2/<sheet>.md`
at `619ffff`**. It focuses on the code changed since the goal-audit snapshot (`git diff ff1c192 619ffff`) and on
where mechanisms meet: 13 sheets, one per changed mechanism, each worked by three items through a different lens (math and
accounting; ordering and permissions, including governance applied by any account; economics and incentives), and 8 cross
sheets that name two mechanisms and the state they share. A sheet lists the files, the writers and readers of the state it
covers, the existing tests, the PROPERTIES that must hold, the CLAIMS TO CHECK and the KNOWN issues by README line at
`619ffff`. Delivered: "Audit history" row 9; the fixes are in the fourteenth commit (see "Goal-audit-2 fixes").

**The sheets cite `619ffff`.** Every `README:N` and `file:line` in `audit/goal2/` points at the README and code of
`619ffff`, not at this commit: this README's Known issues have moved and several of the cited lines were rewritten (the
"goal audit 2" lines). Nothing in this commit relies on those numbers; read a sheet against `619ffff`, or find its cited
statement here by name.

Corrections to the goal-2 sheets (goal audit 2's sheet-only findings, and what the fixes changed; no code):
- **liq-record-house** (LRH-5): house `Liquidator:298` is `releaseEdgeMark` (it now reads through `tick`, LRH-4), not
  `tick`; `Pricer.sol:118` reads `maxLull`; house `Parameters.sol:141` writes `edgePremium` (`setGenesisBackstops`); the
  SET_DEPTH comment in house ParametersRules said "any value" while propose bounds it to uint128 (comment fixed here).
- **house-first-loss** (M05-4): add house Ledger `s.badDebt = 0` (write-off) to the bad-debt writers; the Backstop `coll`
  writers are :534/:606/:689/:745 (withdraw, closeBid, in-kind, convert), not "conversions, claim". The wait's writer is
  now ONE function, `Backstop.noteOwed()`; `Ledger.badSince` no longer exists.
- **stable-module** (SM-E1): the `minted` writers are mint, poke's `restore` (:329) and `_report` (:860, from poke /
  reportLoss / abandonVault); add `recover` (:448), the SET_YIELD apply (:991) and the hook sweep's transfers to the leg's
  balance readers.
- **stock-oracle** (SO-4): `NotYet` is at StockOracle :238 at `619ffff`, not :240; the rule is now max(`effectiveAt`,
  `syncedAt`, `heldAt`), so cite it by name.
- **seat-feed-join** (SFJ-3): the SeatFeed constructor writes `cap` (:125, the first attestation recorded raw); SeatJoin
  :645 reads the median (`_feed().median()`).
- **position-sigs** (PSO-1): RateManager (core and house) reads `epochOf` at :143/:150/:194.
- **x-rights-record** (XRR-2): LedgerSettlement.sol:237 reverts `NotOwner` for an operator in a charged change, so
  SET_RATE alone never writes `p.version`.
- **x-liq-sleeve-loss** (C3): house Backstop `closeBid` prices from `oracle.priceOf` (:600-602) and only writes `lastHigh`
  (:603); its readers are `nav` / `coverBadDebt` (:386, :683) (see "Dust reference before a feed's death").
- **Changed by the fixes**, for every sheet that cites them: the RateFeed P4 bound (FG-2 wording); SeatFeed's figure bound
  (rounded up, SFJ-2); the seat claim window (earliest record, SFJ-1); PegHook P1 "within one unit per swap" now holds at
  the sub-pip edge (F1); StableModule P2/P4 under a freeze hold by refusal (SM-M1).
- **x-treasury-exits** (P1 wording): "cover keeps first call" is too strong for notes. A matured note's redemption
  (`payNote`) ordered ahead of a liquidation in the same block legitimately takes imdUSD that would have covered that
  liquidation's bad debt: the guard reads only bad debt already booked, and a matured note is a claim. Read P1 as: no
  imdUSD leaves either Treasury other than as cover while bad debt is BOOKED, and no stranger applies the imdUSD payout;
  the Safe's own ordering of its payout (governor-only, TGE-1) against a liquidation is the Safe's choice, not a defect.

## Goal-audit fixes (the twelfth commit, `52ade16`)

The twelfth commit of this repository. It carries the fixes of the goal audit (job
[`92cb2435`](https://explorer.imd.fun/jobs/92cb2435-fd3a-425b-a14f-87b2d077932f), delivered on `ff1c192`: 50 findings,
0 high / 3 medium / 33 low / 14 info as judged). We reproduced every finding on `ff1c192` before fixing it and graded
them 0 high / 1 medium / 26 low / 23 info (the medium: a matured skew raise applied by anyone while a type's price legs
disagree liquidated healthy positions in that block). Each code fix has a regression test that fails on `ff1c192`
(`GoalFixA*`, `GoalD*`, `GoalE*`, `AuditD1BridgeGoal*`, `AuditGoalStocks`, `BridgeUnblockMeter`; stateful campaigns
`GovGraceInvariants` and `HouseGovGraceInvariants`) and a mutation row killed by a named test. An internal review of the
fixes followed; its findings are fixed here too (`FR-1` SeatFeed's figure ceiling per attestation time, `FR-3` the first
swap past the band after `initialize`). A fact-check of goal audit 2's framing found one more, fixed in the thirteenth
commit (`619ffff`): a harvest
the owner did not choose (anyone's `harvest`, a redemption's harvest, `addFor` / `repayFor`) priced the yield at the type's
STORED skew, while liquidation health prices the same pending harvest at the position's BOUND skew, so after a skew raise
applied by anyone a stranger's harvest could make a healthy position liquidatable inside `RISK_GRACE`. Every harvest now
prices the yield at the position's bound quote (`GoalFixD1Harvest*`; both `GovGraceInvariants` campaigns gained a
stranger-touch action and invariants I3/I4). A second fact-check found that this fix could block a repay: the bound
quote's feed and trait reads depend on the skew (house: a trait read only when the legs agree at it; core: the peg
aggregator), so a bound skew other than the stored one could make that read revert where the stored quote did not. The
rule now: a repay, a deposit, `addFor` / `repayFor`, a harvest or a rate change never needs a price, so the harvest reads
the bound quote through a try and, when it reverts or is unpriced, keeps the mark (no harvest that time), exactly as for an
unpriced stored quote (`GoalFixD2BoundQuote*`). What was not changed in code is stated in "Known issues after the goal audit".

The 50 sheets in `audit/goal/` are the goal audit's, written for `ff1c192`: their README line numbers and file:line
references point at that commit, not at this one. Goal audit 2's sheets, written for `619ffff`, are in `audit/goal2/`.

### What changed since the goal-audit snapshot (`ff1c192`)

- **Governed changes never reach live positions without a week** (GLP-1/2/3/6/7). Every number a liquidation reads (mat,
  chop, the skew that sets the liquidation price, the yieldFee a harvest charges, the target buffer, dust) is held per
  version of the type's liquidation record (`ParametersBase.LiqRisk`, read with `Parameters.boundRisk(ilk, version)`). A
  position stays on the version it last took on risk under; a change harsher in any field binds `RISK_GRACE` (7 days) after
  it is applied, a kinder or equal one at once. A harvest, whoever runs it, charges each position's bound yieldFee and
  prices the yield at its bound skew's quote, so it lands where liquidation health simulated it.
  `Liquidator.liquidate(id, minPaid, maxRepaid)` and `bite(id, minPaid, maxRepaid)` revert `PaidTooLow` / `RepaidTooHigh`
  (the one-argument forms remain, unguarded; the `minSeized` forms are gone). `SET_SAVINGS_SHARE` (core) and
  `SET_EDGE_PREMIUM` (house) accrue every type first. House: a running grace ends at the end stored at the mark, so a
  lowered `maxLull` reaches only later marks. Core: a borrow on a position under the rate floor moves it to the floor.
- **Core money guards.** Treasury imdUSD leaves only to cover bad debt, or while none is booked (`BadDebtOutstanding`;
  core and house), and the payout leaves the fee notes' outstanding face (`NotesShort`) (CBS-1). The unbacked brake is
  judged before a borrow's own fee mint (brake-exotic-margin F1). A same-rate `setRate` changes nothing (CLP-1). A
  negative rate answer is unpriced (core-yield-harvest F1). A composite or rate too large to compute reads as no value
  (core-pricer-feeds F1). A later zero supply is a fee-base record (BFB-2). `lowerCap` reads no price (GIA-1).
  `MorphoLender.refuse(id)`, the Safe's instant stop for a matured APPROVE (GLP-4). `SET_OFFSETS` names the table it keeps
  (`keptOffsets()`, checked at propose and apply; GLP-5).
- **House.** A report ends an in-kind first-loss wait (and opens the claim window after it) only if a real wait happened,
  and only for requests that wait held (HEFL-1). A held token with no price makes the report wait unless it is retired or
  dust (HEFL-2). The dust reference is refreshed on every conversion step (CBS-2, core Backstop too). A remote leaf's
  window is ordered against its capped clock (proven-pool F1); the core composites answer `converged()` (proven-pool F3);
  the posted depth is bounded (GPA-1). SeatFeed's fall cap holds against the live accepted value (a rise waits for a
  poke), and the figure's rise ceiling is fixed per attestation time (HS-2, FR-1). A seat sold by force keeps its
  arrivals for its borrower for 2 days (`SeatJoin.SALE_CLAIM_WINDOW`, HS-3).
- **Signatures** (TA-1, core and house `PositionNFT`): `PermitOperator`, `BorrowFor` and `OpenFor` carry the position's
  transfer epoch (`epochOf`, last field): a signed grant, borrow or open dies when the position changes hands.
- **Stable module.** `rebalance` reads the vault after its deposit and needs the deposit released now (SDC-1); `redeem`
  prices on the liquidity before the pull, as `quoteRedeem` does (SEL-1); a `SET_BAND` to a new feed closes the band until
  a poke after the reopen delay on that feed (SRBG-1).
- **Peg toll** (peg-toll-hook F1): priced on the swap's own path, so splitting a push gains nothing (see Known issues).
- **Bridge.** Endpoint acts are decided by the endpoint at apply, a refusal is a no-op, with a gas floor (BIA-F1; the floor was removed by goal audit 2, M08-F1);
  UNVOID and RESET_BREAKER re-proposals land whatever a stranger did first (BIA-F2); a DROP closes any nonce held at least
  once (hold-drop F1); duplicate endpoint items in a BATCH apply as no-ops (GTP-1); the `_setLimit` comment states the
  bound that holds. The house's stale path builders and `script/house/DeployMainnetBridge.s.sol` are deleted:
  `script/LzPaths.sol` is the one source (lzpaths F1), and file B2 compares every value its batch writes to it
  (`script/launch/BridgePathCheck.sol`, lzpaths F2).
- **Stocks.** The price needs a latest round printed after the last recorded multiplier change (`NotYet`, SMF-1);
  SESSION_ROUNDS binds only in the first `SESSION_WAIT` (30 min) of a session (SOS-1); `sync` saturates instead of
  overflowing (SMF-2); `MarketCalendar2.openTime` counts each second once (stock-calendar F1).
- **Stated, not changed** (see "Known issues after the goal audit"): the StockLiquidator float under the oracle's F7
  (SL-1: a keeper gate), the swarm-leaf bounds (HPL-F1, house-swarmfeed F1/F2), the fee base's third gas-only route
  (BFB-1), the hub's low-water mark (hub F1/F2), redemption while an issuer pauses (core-redeemer F1), the harvest order
  (core-yield-harvest F2), the deployer before the seal (GIA-2), one pending slot (GTP-2), the calendar's F2 wording.
- **Tests.** New mutation list `test/fixtures/peg-hook/mutants.py`; rows added to the core, house-backstop, bridge,
  stable-module, stock-oracle and house lists for every fix.

## Goal audit (the eleventh commit, `ff1c192`)

The eleventh commit of this repository. ONE audit of the whole day-1 contract system at once, against properties, instead
of one panel per area: a goal of 50 items, one per mechanism or property cluster (the hub and the core brake; core
positions, rates, yield harvest, liquidation, prices, losses and Treasury custody; imdUSD's own payment paths; the stable
module and the toll; the IMD house; fixed loans; the bridge; the Morpho lender and the stock oracle; governance; cross-cutting
classes such as the supply identity and records reachable by another event). Each item reads its framing sheet,
**`audit/goal/<key>.md` at `ff1c192`**: the files, the PROPERTIES that must hold, the CLAIMS TO CHECK (falsifiable: confirm
or refute each with a test), the KNOWN issues and the proof standard. The sheets are part of the audited material and name no
commit; the goal's objective pinned `ff1c192`. Each sheet's KNOWN names the "Known issues" lines below that cover its item; a
line written for code that has since moved or changed covers nothing, and a consequence worse than written is a finding. A
sheet's property or claim that misdescribes this code is itself a finding (report it as refuted, with file:line).

Scope: see "Audit scope (goal audit)". Not in it: the keepers (a separate repository), the launch tooling (not in this
repository), rehearsals, and the size of a `PLACEHOLDER`. Delivered: "Audit history" row 8; the fixes are in the twelfth
commit (see "Goal-audit fixes").

### What changed since the wave-7 snapshot (`ab136ba`)

**The wave-7 judges' findings** (0 high, 6 medium, 24 low, 7 info; regression tests `AuditW7Judge*`, each failing on the
code before the fix):
- Hub: the reserve's low-water mark falls by each outflow (imdUSD parked inside the applying transaction hides nothing); a
  frozen row's `restore` mints nothing back; `SET_OTHER_IMD` is bounded.
- Stable module: `rebalance` guards the vault, not only the leg (no deposit into a vault that reads short or releases
  nothing); `abandonVault(index, adapter)` names the vault it drops; an issuer's pause is not a vault refusal; `PULL_GAS`
  5,250,000; a vault that refuses or pays short has its share cut to 0 (announced as `YieldSet`, a pending `SET_YIELD` of
  the leg dropped); the harvest clock moves only on a read above `booked`; adapter views are read raw; `maxMint` removed
  (size).
- Fixed loans: the FL file is `lowerAndAffirm(p, configHash)` (the lower always lands; `AffirmSkipped` if a change landed
  in front); `open(shares, minOut, configHash())` and `extend(id, maxPay, extendHash())` bind what the borrower read;
  extensions are judged against each set of numbers whole.
- House: in-kind first loss capped at what a cover collects; a composite leg too large to compute reads as no value; a
  request that matured during a `FirstLossOwed` wait stays claimable for a whole window after the report; `owedEndedAt` is
  written only when the type had bad debt booked; `setGenesisDepthRule` bounds `otherLines` as `SET_OTHER_IMD` does.
- Bridge: a DROP closes any ended nonce (no toggle); a `SET_DELAY` that shortens D is accepted only on a paused path; `hold`
  binds whatever is stored, NIL included; UNCANCEL and UNPAUSE re-proposals survive a stranger's apply of the original.
- StockLiquidator: only `seizedAssets` mode (`SharesMode`), the seize as a maximum (`NothingToSeize`), `SettleGasShort`.

**The stock oracle is design S** (`StockOracle`, `VERSION` 2; it replaces the wave-7 oracle: no median close, soft line,
rise hold, recovery rule, open grace or checkpoint). `price()` = min(latest answer, the round before it in the same proxy
phase) x SCALE, only in a regular session, only while the two rounds differ by at most JUMP, both inside [MIN_ANSWER,
MAX_ANSWER]; with SESSION_ROUNDS both rounds must be of this session; nothing prices while the chain's Pulse reads a
sequencer grace. Its NatSpec states the rule and the claims F1-F8 (see Known issues). Per-ticker JUMP, SESSION_ROUNDS and
MIN_ANSWER are in `StocksConfig` (`script/DeployConfig.sol`, PLACEHOLDERs). The config rule LLTV x LIF / (1 - JUMP) < 1 per
market is tested (`StocksConfigRules`) and checked by MorphoLender's APPROVE.

**An internal review of the whole build after wave 7** (regression tests `AuditS12*`, `FR*`):
- Core: a Treasury exit the collateral token refuses (an issuer blocklist) is held as `Ledger.owedToTreasury(join)` and paid
  later (`payOwed`: anyone, all of it to the Treasury; or the Treasury's 48 h payout with the Join as the asset), so no
  liquidation, redemption or harvest waits on the Treasury's standing with an issuer.
- Stocks: `MIN_ANSWER` and the Pulse grace in the oracle (F7, F8); `StockLiquidator.liquidate` only on a market the lender
  approved (`NotOurMarket`), `take` only an approved market's collateral, never imdUSD (`NotCollateral`); MorphoLender's
  APPROVE binds the oracle's governor, calendar and the JUMP rule (the lender takes the chain's calendar as a constructor
  argument); `MarketCalendar2.closeDay` is refused once the day's regular session has started.
- Hub: `freeze(i)` and `markLoss(i)` drop a pending RELEASE_COVERED of the row. Stable module: the views price a leg whose
  share was cut as `redeem` does, and count the vault under an issuer freeze. The Migrator is an exotic row; Ethereum's
  exotic margin is 1,000 (10% of its exotic rows in force).
- Tests: the mutation lists share one runner (`test/fixtures/mutlib.py`, with a self-test); new lists for the core money
  paths, the house Backstop, the bridge and the reach gate; the house list re-anchored; invariant campaigns that must reach
  the time-gated money paths assert it (`test/utils/ReachGate.sol`); `foundry.toml` sets `dynamic_test_linking = false`.

Removed tests (the wave-7 oracle's rules): `test/unit/StockOracle{MedianClose,MondayGap,OpenPrint,RecoveryCrossing,
RiseHold,SoftLine,W7Recheckpoint}.t.sol`, `test/unit/FixReview2StockMedian.t.sol`, the fixtures `CRCL24.bin` and
`MSTR24.bin`; the other stock-oracle fixtures were regenerated for design S.

## Wave 7 (the tenth commit, `ab136ba`)

The tenth commit of this repository. It carries the fixes of the wave-6 judges' findings (34: 0 high, 6 medium, 20
low, 8 info; every code fix with a regression test that fails on the code before it, `AuditW6Judge*`), the fixes of two
internal reviews of those fixes (`FixReview*`) and of the reviews of the wave-7 requests before they were sent
(`FramingR1HubBrake`, `FixedLoansDecision14`, `StockOracle{RiseHold,RecoveryCrossing,OpenPrint,W7Recheckpoint}`), and
the Morpho lender and stock oracle as built for day 1 (first audited here). Every property below has a test; mutation
checks under `test/fixtures/*/mutants.py` require a named test to fail on each broken variant.

**Panels** (all five sent on `ab136ba`): 1 the hub and the core brake (a re-check), 2 the stable module's exit (a
re-check), 3 fixed loans and the house loss path (a re-check), 4 the Morpho lender and the stock oracle (a first audit),
5 the bridge (a re-check). Not in this wave: the keepers, the launch tooling. The judges' findings are fixed or stated in
the goal-audit snapshot (see "Goal audit").

### What changed since the wave-6 snapshot (5719b27), by panel

**1. Hub and core brake.**
- `MinterHub.reserveLow`: a loosening that reads the reserve (`SET_EXOTIC_CAP`, `RELEASE_RESERVE`) is judged at apply on
  the lowest reserve since the first of them was proposed (`GovernedByKind._proposed` hook; the mark falls with every
  reserve outflow). Property: imdUSD parked in the reserve only around the apply backs nothing.
- `hub.mint` refuses the hub as recipient (only `restore` mints into the reserve, at most what it covered).
  Property: the reserve rises only by `payReserve`, `repayReserve`, `restore` or a transfer in.
- `UNFREEZE` is refused while the row's loss stands as `bad`, `covered` or a mark (refused at propose while
  `covered != 0`). Property: a reported loss holds a freeze until it is paid back.
- The core brake (`LedgerBase._checkBrake`) and the Redeemer divide by `ImdUSD.feeBase()`: min(`circulating()`, the
  lowest supply standing at the START of a minting or burning transaction in the current or previous 1-hour bucket).
  Properties: supply minted in the bucket (a refill of a fall too) never lifts the brake before it stood across a
  bucket edge; a burn and re-mint inside one transaction leaves no trace; repay, deposit, liquidation and redemption
  never brake.
- `RETIRE_SLEEVE_TOKEN` is decoded at propose exactly as at apply (both `ParametersRules`), alone and in a BATCH.

**2. Stable module (drafted panel).**
- An exit that meets a vault refusal returns 0 with nothing moved, so the halt stands (`redeem` returns 0, not a
  revert). A failed vault pull counts as a refusal only if the call could give the vault `PULL_GAS` (5,000,000); with
  less it reverts `PullGas`, so no caller's gas choice fakes a refusal.
- `rebalance` never deposits into a halted leg or a vault that reads short; `poke`'s restore is capped by the row's cap
  room; a relisted stable starts halted; a replaced leg's index is refused; `SET_YIELD`'s apply runs under the lock;
  each adapter view gets `VIEW_GAS` (1,000,000); a short-gassed harvest no longer resets the rate-cap clock; the
  reopen-delay walk skips a round answering <= 0.
- Removed for size: the `liquid(stable)`, `reserve(stable)` and `settleLoss()` views and the `Empty` error (read them
  off chain as `IStableModule` documents; `poke(stable)` settles).

**3. Fixed loans and the house loss path.**
- `extend` never brings a loan's forfeit date (expiry + grace) earlier, and buys at most one extension per window.
- Only the borrower repays in part; anyone still repays in full.
- `affirm(configHash())` binds the lend price, every term and every limit in force; every applied change closes NEW
  loans until the next affirm; `feeBps >= 1`. Extensions are never closed by an apply: they run on the more
  conservative of the last affirmed numbers and the current ones (`extendTerms()`).
- `script/launch/FlGate.sol`: the Safe's FL file (`lowerLendPrice` + `affirm`, one MultiSend) is not built while a
  `SET_TERMS` or `SET_LIMITS` is pending, so no change applied in front can revert it.
- House: an edge-sleeve token whose type is priced but which the oracle refuses makes the loss report wait
  (`FirstLossOwed`) instead of skipping its first loss for good; the report flag gates in-kind payment
  (`reporting()`, `InReport`); the house `Treasury.wireNotes` is refused once the Ledger is wired; the house deploy
  scripts that wired the Ledger before `wireNotes` were removed (`script/house/deploy/*` stays).

**4. Morpho lender and stock oracle (first audit; the oracle described here was replaced by design S in the goal-audit snapshot).**
- The close C is the MEDIAN of the answers held at 7 instants 5 minutes apart over the last 30 minutes before the
  regular close: one wrong round at the close cannot set it.
- DOWN is set per market, wider than the fall each market's LLTV absorbs (`StocksConfigRules` R1).
- The SOFT line (CRCL, MSTR, SGOV): below C x (1 - SOFT) a drop prices only once held at 3 of 5 instants 75 s apart,
  at max(their median, the latest answer).
- A rise counts only once held: in session above the soft line the price is min(latest, the held median, C x (1 + UP));
  a recovery across the soft line not yet held reverts `RiseNotHeld`; once a round has printed at or after the open,
  no price (`OpenGrace`) until in-session rounds hold every sample instant, so a pre-open round never sets the
  in-session price.
- `checkpoint` moves the multiplier step base only with a close whose window began after the last multiplier change.
- `StockLiquidator`'s operator is immutable (the stocks keeper's liquidation key) and its `maxRepaid` / seized caps keep
  our backstop from paying above the market; `MorphoLender.assets()` counts claims only (a donation counts for nothing).

**5. Bridge (drafted panel).**
- A raised limit restarts its window full (in-limit traffic never trips a path across a rule-abiding `SET_PATH`); a
  path's first settings start the instant meter empty, also after an `UNPAUSE` of the unset path.
- A DROP, or a RELEASE naming a payload (goal audit 2 M08-F2), is accepted on a nonce never held (a stranger's `lzReceive` cannot revert the Safe's incident batch); a DROP over
  a DROP closes the nonce until a RELEASE names the honest payload.
- The breaker's counters are 32 bits.

Launch config (`script/DeployConfig.sol`): the borrowed caps of the three chains total a fixed bootstrap
(`LaunchPegRule.BOOTSTRAP`, 50,000) at launch, split across the chains' core lines and hub rows; the stable module's seed
minimum is 0 (everything opens at launch); every number governance still has to set stays a `PLACEHOLDER`.

## Before day 1 (waves 1-5b)

imdUSD v2 is a modular, over-collateralised CDP stablecoin. One multi-collateral `Ledger` keeps every position. Each
borrower sets their own interest rate, and imdUSD is redeemable against the lowest-rate positions first, in the style of
Liquity v2, with a per-type decaying redemption fee. Collateral is priced by `Pricer` from two legs per type: Chainlink
aggregators (ETH, wstETH, cbBTC/WBTC, stablecoins, ERC-4626 share rates) or swarm-attested feeds (EIP-712 attestations
signed by the IdentityMD oracle network, for IMD/sIMD, the network-health index NHI and NFT seat prices).

What this core adds over a plain CDP:

- **Positions are ERC-721 ids.** `PositionNFT` holds ownership; the position's whole state lives in the `Ledger` under
  its id, so a transfer carries debt, rate, cooldown and premium rate. Ids are counterfactual (`positionId(owner, ilk,
  salt)`), an owner may hold any number per type, and operators hold separate rights (ADD, REPAY, SET_RATE,
  WITHDRAW/BORROW to the owner, WITHDRAW_ANY/BORROW_ANY to any address), granted per position or for all of an owner's
  positions and dropped on transfer. EIP-712 `permitOperator`, `openFor` and `borrowFor` (ERC-1271 accepted) let a key
  with no gas own and borrow; `bumpNonce(n)` cancels a whole pre-signed queue.
- **Size splits.** `Ledger` runs redemption, liquidation and write-off in `LedgerSettlement` by `delegatecall` on its own
  storage (shared layout in `LedgerBase`); `Parameters` runs per-kind validation and application in `ParametersRules` by
  `delegatecall` (shared layout in `ParametersBase`). Both splits keep the contracts under EIP-170/EIP-3860. Each module
  is deployed on its own before its parent, which takes its address and refuses a module that does not serve it.
- **Versioned liquidation risk.** A type's `mat` and `chop` are kept per version. A position stays on the version it last
  took risk under until a newer version reaches its `bindAt`: a change that only lowers mat and chop binds at once, any
  other change binds `RISK_GRACE` (7 days) later. NHI-linked types keep a live `mat` and version only `chop`.
- **One pending proposal per kind** (`GovernedByKind`, used by `Parameters` and `Allocator`): every raise waits 48 hours
  and expires 14 days after its ETA; a proposal locks the kinds it would change; instant lowerings cancel pending
  proposals touching the same field.
- **Backstop sleeves.** Two `Backstop` instances per chain: `blue` (ETH, wstETH, BTC, staked stables) and `edge` (sIMD,
  later edge types). A sleeve is a STANDING BID: when a covered position is liquidated and the sleeve has room for the
  whole debt, it buys the collateral in the liquidation's own transaction at the liquidation price plus the penalty;
  its depositors keep the penalty less the Treasury's cut and the marker's chip. Seats are an auction type: no sleeve
  bids on them, they sell by Dutch auction. The edge sleeve also takes FIRST LOSS on edge types' bad debt before the Treasury, earns a premium (a share
  of edge interest, streamed over 7 days), and bounds the summed edge debt (`edgeCapacity` = max(3 x net vested imdUSD,
  a 60-day bootstrap allowance)). Deposits wait a day bucket, withdrawals queue 7 days and must be claimed within 2.
  `PricerOracle` gives the sleeves their prices from the Pricer's quotes.
- **Partial liquidation to a target.** A fungible type with a target buffer repays only what restores `mat + buffer`.
- **Allocator.** The only way protocol funds move, modelled on Spark's ALM controller: no recipient argument anywhere,
  allowlisted targets, a refilling rate limit per (action, target), slippage bounds from two feeds, and a freezer (the
  Safe) that can stop it. Its four discretionary jobs are RULE-DRIVEN: anyone may call them and the contract picks amount,
  price and route. Seized collateral sells by a descending auction per (sleeve, token) (103% of the sleeve's highest
  price, `max(low, high, redemption payout)`, falling to 98% of `low` over 2 hours, paid in imdUSD straight to the sleeve
  through `Backstop.sell` and never under its floor; collateral that arrives later, once it passes 5% of the sleeve's
  holding, stops the price until anyone restarts the run, which offers all of it from the top; smaller arrivals sell at
  the run's price, never under the floor);
  `rebalanceVault` keeps a Safe-set amount of an asset liquid and deposits the rest in its one approved vault;
  `topUpBuffer` fills the peg buffer to its target; `rebalanceLp` moves protocol-owned `PegLPVault` shares toward a target
  behind a spot-versus-TWAP gate (no target set means no rule). A keeper role still exists for manual actions; the beta
  adds none. At genesis nothing is allowlisted: every Allocator action, collateral sales included, waits until the Safe's
  48-hour setup applies (targets, buckets, auto vault, LP target).
- **PEG positions.** A position type whose collateral is `PegLPVault` shares (the protocol's imdUSD/USDC peg-pool LP
  vault on the `PegHook` pool). `PegPositionZap` takes a user's USDC, flash-mints imdUSD, deposits both in the vault's
  proportion, wraps the shares 1:1 as `PegCollateral` (only the zap can mint it) and borrows exactly the imdUSD placed:
  debt that is peg liquidity. `PegShareFeed` prices a share from the vault's own holdings (imdUSD at $1, USDC at
  min($1, Chainlink)); its spot instance reads 0 while the vault is one-sided, which stops new PEG debt.
- **Measured IMD depth.** The sIMD line obeys `line x (1 + chop) + redeemCap (+ other chains' IMD lines) <= k x depth`.
  `DepthSampler` measures each IMD exit pool's depth to -15% on chain from the pool's own liquidity, in hourly buckets;
  `ImdDepth` sums the samplers and keeps a robust 7-day low, min'd with a swarm-attested depth leg once configured. A
  posted figure is only a ceiling. The band's reference price is IMD/ETH pool 0xb07d's END-OF-BLOCK price, proven from
  Ethereum state (`ProvenPoolPrice`: the block header against `blockhash`, then the PoolManager's account proof and the
  pool's `slot0` storage proof, verified with Optimism's MerkleTrie/RLPReader, vendored in `src/vendor/optimism`), x
  Chainlink ETH/USD; a proven price lives 6 hours and anyone may prove a newer block.
- **Swarm legs follow, they do not reject (price design C).** A swarm-priced leaf accepts every valid attestation as a
  TARGET and moves its stored value toward it by at most the epoch's allowance (the cap; for spot and seat leaves 2x the
  cap for the one step that opens an epoch after a silence, while the price and NHI leaves never widen); the epoch
  anchors at the stored value, and within a live epoch every stored value also stays within one cap of every other value
  stored in it (`epochRange()`). `attested()` is the last target and
  `converged()` says whether the stored value is it; composites (`ProductFeed`, `RateFeed`, `SeatFeed`, `SeatSpotLeg`)
  pass both traits through `FeedTraits`. The Pricer treats a leg that has not converged as not agreeing, so a clamped
  leg prices (and liquidates) but lends nothing. sIMD's SPOT leg is the proven pool price (`ProvenPoolPrice` x ETH/USD x
  the share rate), and for a type whose spot is proven the Pricer's liquidation price is `low = agree ? min(median,
  spot) : max(spot, min(median, max(attestedMedian, median x (1 - TWIN_STEP))))`, with `attestedMedian` the median
  leaf's last attested target and `TWIN_STEP` one allowance (20%) (changed in wave 4, bounded in wave 5: a median clamped
  above its target counts at its target, but at most one allowance below the stored median): a wrong median cannot
  liquidate below the proven price, and pushed pool reads plus a pushed proof cannot lower `low` more than one allowance
  below the stored median. `PricerOracle` (the sleeves' prices) refuses a value only the proven spot shows above
  `median x (1 + skew)`.
- **RateManager.** Optional, outside the core: owners grant it SET_RATE only; a manager key re-rates members within fixed
  bounds, each member's own floor and ceiling, and only outside their 7-day rate cooldown.

Also in place from the earlier core: a Uniswap v4 hook (`PegHook`) on the imdUSD/USDC pool that charges a toll on swaps
that push the price away from $1 and runs a capped peg keeper; `SavingsVault` (sImdUSD), which streams a governed share
of borrower interest to savers; identity.md NFT seats as auction-liquidated collateral through per-seat accounts;
`FeeNotes`; the v1 -> v2 `Migrator`.

All governance goes through `Parameters` (a 2-of-3 Safe as governor). **Launch on 12-07 (changed since the fourth
audit):** the Ethereum beta AND the full Robinhood Chain (chain 4663) core, with stock-token collateral (`src/stocks/`,
`MarketCalendar`, `MarketHoursFeed`), the sequencer grace (`Pulse`) and the LayerZero V2 bridge (`ImdBridge`) on both
chains. Value crosses the bridge only after the Safe's one-time `SET_BRIDGE` on each chain, which the Safe proposes only
once the re-check of this round's bridge findings comes back clean. LAUNCH ORDER (both chains; changed in wave 5b):
12-05 the core is deployed and the Safe executes file B2 (it pauses the path in the same transaction, then proposes the
path BATCH) and file B1 (`SET_BRIDGE`); 12-07 both apply, the path still PAUSED; then the per-nonce void sweep; then file
B3 (`BridgeBatch.open()`, UNPAUSE, refused unless `SET_BRIDGE` has applied on that chain, the path is set and paused, and
the sweep is marked done), which applies 48 h later, about 12-09: VALUE CROSSES ABOUT 12-09. The instant allowance then
starts empty and refills over a day; transfers above it queue for 12 h and anyone claims them. Not part of the launch: a leveraged loop vault
(`LoopVault`), an AMM of two ERC-4626 tokens (`src/dex/`) and `RateManager`. `script/` holds the deploy scripts the tests
import, plus the four launch files listed under Audit scope (the rest of the launch tooling and the operator runbook are
not public).

## Build and test

Requires Foundry 1.9 (solc 0.8.38, `via_ir`, `bytecode_hash = "none"`). Dependencies are vendored under `lib/`; no
network is needed for the offline suites.

```bash
forge build                                                    # solc via_ir: a clean build takes a long time
forge test --no-dynamic-test-linking --no-match-path 'test/*fork/*'      # offline: unit + invariant suites (2,346 tests)
forge build --use solar && forge test --use solar --no-dynamic-test-linking --no-match-path 'test/*fork/*'   # fast dev loop

# One panel's suites (the BUILD line of each audit objective), e.g. the hub:
forge test --use solar --no-dynamic-test-linking --match-path 'test/{unit/{MinterHub,AuditD1ExoticMargin,AuditD1ReserveOrder,AuditW6JudgeHub,AuditW6JudgeRetire,AuditW2RedeemFeeBase,AuditW3FeeBase,FixReviewD1BrakeRoundTrip,FixReview2D1BrakeRefill,FramingR1HubBrake,GovHubMarks,StandingBid}.t.sol,house/unit/AuditW6JudgeRetire.t.sol,invariant/HubInvariants.t.sol,diff/StripDifferential.t.sol}'

# Fork suites: one file at a time, single-threaded (in parallel, set-up calls hit RPC rate limits)
MAINNET_RPC_URL=<archive rpc> forge test --no-dynamic-test-linking --match-path test/fork/FixedLoans.fork.t.sol --threads 1
BASE_RPC_URL=<archive rpc> MAINNET_RPC_URL=<archive rpc> forge test --no-dynamic-test-linking --match-path test/fork/BasePaths.fork.t.sol --threads 1
ROBINHOOD_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --no-dynamic-test-linking --match-path 'test/fork/{StockOracle,MorphoLender}.fork.t.sol' --threads 1

# Mutation checks (each row edits the source, runs the suites under Solar and restores the file; run on a clean tree):
python3 -I test/fixtures/fixed-loans/mutants.py      # also test/fixtures/{hub,core,stable-module,peg-hook,morpho-lender,stock-oracle,bridge,house-backstop,reach-gate,timelock}/mutants.py, script/house/mutate-house.py
python3 -I test/fixtures/mutlib_selftest.py          # the shared runner: a harness error is an ERROR, never a kill
```

`--use solar` builds in seconds and is fine for iterating, but Solar has accepted syntax that solc rejects; confirm
anything you rely on with solc. Fork suites skip when their RPC variable is unset (`REQUIRE_FORK=1` makes them fail
instead): `MAINNET_RPC_URL` (an archive node for the files that pin a block), `BASE_RPC_URL`, `ROBINHOOD_RPC_URL`.
Layout: `test/unit`, `test/invariant`, `test/fork` hold the core, hub, spokes and bridge suites; `test/house/` the
house's (the audited suites of waves 1-5b, re-homed); `test/diff/` a differential fuzz of the core strip against a
frozen copy of the pre-strip system (`test/diff/before/`). The default profile's `fs_permissions` are read-only.

Notes on the suites:
- Pass `--no-dynamic-test-linking` to every run: under dynamic test linking a `vm.expectRevert` followed by `new` ends the
  test at its first case, so later cases of a constructor test would pass without running. `foundry.toml` now sets
  `dynamic_test_linking = false`, so a plain `forge test` is the same.
- Invariant campaigns that must reach a time-gated money path (fixed-loan sale and forfeit, seat auctions, hub
  RELEASE_COVERED, core harvest and note redemption, lender liquidations) assert it over the whole campaign
  (`test/utils/ReachGate.sol`): a campaign that never reaches it fails.
- Mutation lists run through `test/fixtures/mutlib.py`: a row counts as killed only when a NAMED test failed on the mutant;
  a compile error, no results or a test that did not run is an error (exit 1), never a kill.
- `BASE_RPC_URL` must serve old blocks (an archive node): the Base fork files pin a block that public pruned nodes have
  dropped. The public Robinhood Chain RPC above works for the 4663 forks.
- `test/fork/StockOracle.fork.t.sol` F1 / F6: for about a day after an issuer multiplier step is scheduled on a ticker,
  the instants they warp back to are inside the scheduled window (frozen by design); such a ticker is skipped and logged
  ("F1: skipped ...": F1 checks the first 3 of NVDA, TSLA, SPY, AAPL, USO with no step pending). Not a failure.
- `test/fork/Robinhood.t.sol::test_chainLineAcrossTypes` fails at live 4663 state (`CeilingExceeded` instead of
  `ChainLineExceeded`) since the 4663 chain line rose to 50,000: the test needs a third type or a lower line. Known, not
  a finding.
- The mutation scripts write the source in place (the stock-oracle one works on a temporary copy): run them on a clean
  tree, one at a time.

## Audit history

Every review of v2 so far, oldest first. The public audits are IdentityMD swarm panel audits bought on this repository:
each panel is four specialists (math, permissions, economics, control flow) and a judge who rules on their findings.
Counts below are the **judges'** findings (critical / high / medium / low / info); specialists' raw findings are more
and are folded into the judges'. None of these is a third-party audit firm.

| # | Date | Review | Code | Jobs | Judges' findings (C/H/M/L/I) | Fixes |
|---|---|---|---|---|---|---|
| 0 | 2026-10-30 | In-house adversarial review of the full v2 tree (eleven areas, with PoCs and economic models) | private tree `dd776c7` | in-house | 1 / 4 / 19 / 33 / ~60 | Resolved 2026-10-31 before the first snapshot: the critical, every high and most mediums fixed with regression tests that fail on `dd776c7` (37 fixed, 7 settled by decision, 16 left open with reasons). |
| 1 | 2026-11-10 | Public audit, wave 1: eight panels (ledger and liquidation, treasury and backstop, oracles and depth, governance, peg, seats, deploy, full system) | `2875ffb` | [`59d97f98`](https://explorer.imd.fun/jobs/59d97f98-3694-4e00-9c77-f2195bd39818) [`584aadc2`](https://explorer.imd.fun/jobs/584aadc2-a902-47dd-b639-e46a8223a277) [`bd0ce553`](https://explorer.imd.fun/jobs/bd0ce553-aab0-46da-be9b-00db8049dbd7) [`cd9184ac`](https://explorer.imd.fun/jobs/cd9184ac-e25e-4415-8605-194bf21e3501) [`561e7d5b`](https://explorer.imd.fun/jobs/561e7d5b-d64f-4233-9443-9761bd51546c) [`3d73817d`](https://explorer.imd.fun/jobs/3d73817d-9b86-45c4-b371-4e179fb3bb38) [`17e4edf1`](https://explorer.imd.fun/jobs/17e4edf1-6697-4353-9311-12eb9ca61aab) [`4384ebcc`](https://explorer.imd.fun/jobs/4384ebcc-37f4-4bc3-8e2b-fc48f01f0701) | 0 / 0 / 6 / 31 / 43 | In `5de80a6`; tests `AuditW1*`. 57 of the 58 Foundry proofs reproduced before fixing. |
| 2 | 2026-11-13 | Public audit, wave 2: three panels (money paths, prices, running the system), each re-checking the wave-1 fixes | `5de80a6` | [`5fcd4063`](https://explorer.imd.fun/jobs/5fcd4063-312b-4b6f-aa7b-e848428876a7) [`5a8d427d`](https://explorer.imd.fun/jobs/5a8d427d-7b2d-401b-b11d-86ecf5b96364) [`62b92eb1`](https://explorer.imd.fun/jobs/62b92eb1-7472-440c-ad76-2e55e66a1f65) | 0 / 1 / 3 / 8 / 5 | In `c64ecee`; tests `AuditW2*`. |
| 3 | 2026-11-14 | Public audit, wave 3: three panels re-checking the wave-2 fixes (Allocator, Backstop, imdUSD; SwarmFeed and seats; Parameters and depth); a gas review alongside | `c64ecee` | [`f3a96d58`](https://explorer.imd.fun/jobs/f3a96d58-3fc2-418b-b2e9-cd72c50fd656) [`ff9ebb9d`](https://explorer.imd.fun/jobs/ff9ebb9d-f675-492e-84e4-32cf85c0375a) [`b19b5e0c`](https://explorer.imd.fun/jobs/b19b5e0c-704e-4104-a012-f4a8bfc22b72) | 0 / 0 / 4 / 6 / 7 | In `67eadea`; tests `AuditW3*`, each with a property test that fails on `c64ecee`. |
| 4 | 2026-11-15 | Public audit, wave 4: price design C, the LayerZero bridge, Robinhood stock tokens | `67eadea` | [`0cb1541e`](https://explorer.imd.fun/jobs/0cb1541e-5d63-4866-815a-425703d326e1) [`34e546c2`](https://explorer.imd.fun/jobs/34e546c2-837d-46c9-8a21-0671ec934a8b) [`549dae1c`](https://explorer.imd.fun/jobs/549dae1c-abf5-4fad-9d13-d4571492dd9b) | price 0 / 0 / 2 / 4 / 0; bridge 0 / 2 / 1 / 9 / 2; stocks 0 / 2 / 2 / 4 / 1 | In `422a337` (the fifth commit); tests `AuditW4*`, each with a property test that fails on `67eadea`; the bridge then moved to holds with no guardian (`BridgeHold.t.sol`). |
| 4k | 2026-11-15 | Public audit of the v2 keeper (an off-chain process with no on-chain rights), in [imdusd/imdusd-v2-keeper-audit](https://github.com/imdusd/imdusd-v2-keeper-audit) | `e53d362` | [`ae48df88`](https://explorer.imd.fun/jobs/ae48df88-ca87-40e8-b8c2-5ed739b81de5) | 0 / 2 / 8 / 2 / 1 | Fixed, with the judge's proofs kept as regression tests; published as the keeper repository's second commit. |
| 5 | 2026-11-18 | Public audit, wave 5: four panels (the bridge and its Safe batches, Robinhood Chain core and stocks, a price re-check, the keeper) | `422a337` (keeper `f30a9d0`) | [`74838ad4`](https://explorer.imd.fun/jobs/74838ad4-d315-4e51-a299-0a67060f493e) [`ec9fe0d5`](https://explorer.imd.fun/jobs/ec9fe0d5-bd7a-4f65-8810-7b6cdf3223cc) [`a25568fd`](https://explorer.imd.fun/jobs/a25568fd-be59-4392-9008-91c77729bd94) [`76be5a3d`](https://explorer.imd.fun/jobs/76be5a3d-63b6-41b6-8331-0b711566dd39) | bridge 0 / 0 / 2 / 6 / 1; stocks 0 / 0 / 3 / 3 / 0; price 0 / 1 / 2 / 1 / 2; keeper 0 / 4 / 10 / 10 / 1 (5 high / 17 medium / 20 low in all) | Contracts in this snapshot (the sixth commit); tests `AuditW5Bridge*`, `AuditW5Price*`, `AuditW5Stock*`, each with a property test that fails on `422a337`; then a review of the fixes, whose findings are fixed here too. Keeper fixes go to the keeper repository. |
| 5b | 2026-11 | Public audit, wave 5b: re-check of the wave-5 fixes | `07b1a00` | not run (superseded by the day-1 build) | | The bridge re-check moved into wave 6 (panel 5). |
| 6 | 2026-12-01 | Public audit, wave 6: the day-1 build: the hub and the core's day-1 changes, the stable module and the toll, the IMD house as deployed, fixed loans, the bridge (re-check) | `5719b27` | [`5937da4b`](https://explorer.imd.fun/jobs/5937da4b-ddc9-4719-b73c-de2ead491e25) [`21f26e7b`](https://explorer.imd.fun/jobs/21f26e7b-8e02-4b00-a41f-7fc0f98e4a6e) [`ad4f75ab`](https://explorer.imd.fun/jobs/ad4f75ab-8d61-4951-bc65-214951e52ac1) [`157d860f`](https://explorer.imd.fun/jobs/157d860f-dc22-4fa5-9ce4-a1683d3da28c) [`dc9419af`](https://explorer.imd.fun/jobs/dc9419af-5dd4-4980-9a18-bfda2f6dd093) | hub 0 / 0 / 0 / 5 / 1; stable module 0 / 0 / 2 / 6 / 1; house 0 / 0 / 2 / 1 / 0; fixed loans 0 / 0 / 1 / 4 / 3; bridge 0 / 0 / 1 / 4 / 2 (0 high / 6 medium / 20 low / 8 info in all) | In the tenth commit (`ab136ba`): every medium and 19 of the 20 lows fixed in code, the rest documented (Known issues); tests `AuditW6Judge*`, each with a property test that fails on the code before the fix; then internal reviews of the fixes, whose findings are fixed here too (`FixReview*`). |
| 7 | 2026-12-02 | Public audit, wave 7: re-checks of the wave-6 fixes (the hub and the core brake; the stable module's exit; fixed loans and the house loss path; the bridge) and a first audit of the Morpho lender and the stock oracle | `ab136ba` | [`d9aa6add`](https://explorer.imd.fun/jobs/d9aa6add-e480-4950-b01a-ab91f039f97c) [`dcd31c11`](https://explorer.imd.fun/jobs/dcd31c11-b5c5-4adc-b2ab-4faaa50f4e1b) [`4d56c477`](https://explorer.imd.fun/jobs/4d56c477-4266-4883-bf12-a7783bc8b0c8) [`94f14292`](https://explorer.imd.fun/jobs/94f14292-18e2-4c65-8397-abb29b502d09) [`439d66ba`](https://explorer.imd.fun/jobs/439d66ba-4639-4188-a436-0b72d04a1499) | hub 0 / 0 / 0 / 4 / 2; stable module 0 / 0 / 2 / 6 / 2; fixed loans and house 0 / 0 / 0 / 6 / 2; Morpho and stocks 0 / 0 / 2 / 5 / 0; bridge 0 / 0 / 2 / 3 / 1 (0 high / 6 medium / 24 low / 7 info in all) | In the eleventh commit (`ff1c192`): every medium fixed (the stock oracle's soft-line medium by design S, which removed that rule), the lows fixed or stated in Known issues; tests `AuditW7Judge*`, each with a regression that fails on the code before the fix; then an internal review of the whole build, whose fixes are here too (`AuditS12*`, `FR*`). |
| 8 | 2026-12-04 | Public goal audit: the whole day-1 contract system in one goal of 50 items (an audit per item, merges, a judged write-up), each item with its framing sheet `audit/goal/<key>.md` | `ff1c192` | [`92cb2435`](https://explorer.imd.fun/jobs/92cb2435-fd3a-425b-a14f-87b2d077932f) | 0 / 0 / 3 / 33 / 14 (50 findings, as judged) | In the twelfth commit (`52ade16`): every finding reproduced before fixing (our grading: 0 high / 1 medium / 26 low / 23 info); each fixed in code with a regression test that fails on `ff1c192` (`GoalFixA*`, `GoalD*`, `GoalE*`, `AuditD1BridgeGoal*`, `AuditGoalStocks`) or stated in Known issues; then an internal review of the fixes, whose findings are fixed there too. |
| 9 | 2026-12-05 | Public goal audit 2: the code changed since `ff1c192` and where mechanisms meet, in one goal of 47 items (13 changed mechanisms, each through three lenses: math and accounting, ordering and permissions, economics; 8 cross items), each item with its framing sheet `audit/goal2/<sheet>.md` | `619ffff` | [`003a4a61`](https://explorer.imd.fun/jobs/003a4a61-770a-4c22-80c9-10df81f9d8eb) | 0 / 0 / 1 / 21 / 21 (43 findings, as delivered) | In the fourteenth commit (`71c3edf`): every finding reproduced or read as stated on `619ffff` (our grading at the deploy configuration: 0 high / 1 medium / 14 low / 19 info, plus 8 about the sheets only and 1 duplicate); each fixed in code with a regression test that fails on `619ffff` or on the code before the fix (`Goal2*`) or stated in Known issues (tagged "goal audit 2"); then an internal review of the fixes, whose findings are fixed here too (`FR2-1`, `FR2-D2`) or stated (`FR2-D1`, `FR2-D4`). |
| 10 | 2026-12-12 | Public audit, wave 8b: four panels on the structure pass (the stock oracle, the house first loss, the liquidation record, the bridge acts) | `3756d88` | [`9b4bcfb2`](https://explorer.imd.fun/jobs/9b4bcfb2-97ee-46fd-872a-183259ae0c87) [`dc6543cf`](https://explorer.imd.fun/jobs/dc6543cf-c07d-45cb-9e5c-ddbff62f8e23) [`807f437c`](https://explorer.imd.fun/jobs/807f437c-509a-4814-b76c-c8eb663b3bb3) [`27a9d5f6`](https://explorer.imd.fun/jobs/27a9d5f6-952b-43bd-a721-cd0dc399b3ad) | stock oracle 0 / 0 / 1 / 4 / 1; house first loss 0 / 0 / 0 / 4 / 1; liquidation record 0 / 0 / 1 / 4 / 2; bridge acts 0 / 0 / 0 / 3 / 2 (0 high / 2 medium / 15 low / 6 info in all) | In the sixteenth commit: both mediums and 13 of the lows and info findings fixed in code, four stated (L3, L8, L12, L13; Known issues after wave 8b); tests `W8bL*`, `W8bMixedPostpone`, each failing on the code before the fix or pinning the stated behaviour. |

The "Known issues" and "What changed since" sections below list, wave by wave, what each audit found that we accept and
what each snapshot changed.

## Audit scope (goal audit)

Every contract that deploys on day 1, through the 50 items' sheets (`audit/goal/<key>.md`, each naming its files):
`src/` (the core: `ImdUSD`, `Ledger` + `LedgerSettlement` + `LedgerBase`, `Liquidator`, `Redeemer`, `Pricer` and
`src/feeds/`, `Treasury`, `Parameters` + `ParametersRules` + `ParametersBase`, `GovernedByKind`, `Pulse`, `SavingsVault`,
`Migrator`, `src/backstop/`; `src/hub/`; `src/peg/` (the stable module, its adapter, the toll hook, FeeNotes);
`src/spokes/FixedLoans.sol`; `src/bridge/`; `src/morpho/` and `src/stocks/`; the IMD house in `src/house/` as deployed),
and the deploy configuration and stages in `script/` (`DeployConfig.sol`, `LzPaths.sol`, `script/deploy/`,
`script/house/deploy/`; `script/launch/{LaunchBase,SafeBatch,BridgeBatch,FlGate}` as cited by the sheets).

Out of scope: `test/` and mocks, `lib/` and vendored upstream code, the keepers, the launch tooling (not in this
repository), the house's parts not deployed on day 1 (`src/house/{dex,earn,peg,stocks}`, `managers/RateManager`, the house
`SavingsVault`, `Pulse`, `MarketHoursFeed`, `MarketCalendar`, `Backstop.sell`).

## Audit scope (wave 7)

Five panels (three sent first, two the same day); each objective names its files, properties and BUILD line. nSLOC by the rule below
(whole files).

| Panel | Contracts | nSLOC |
|---|---|---|
| 1. Hub and core brake (re-check) | `src/hub/MinterHub.sol` 481, `src/ImdUSD.sol` 263, `src/LedgerBase.sol` 343, `src/GovernedByKind.sol` 108, `src/ParametersRules.sol` 175 + `src/house/ParametersRules.sol` 292, `src/Redeemer.sol` 103 (+ `Liquidator.standingBid`, carried) | 1,765 |
| 2. Stable module exit (re-check) | `src/peg/StableModule.sol` 724, `IStableModule.sol` 40 | 764 |
| 3. Fixed loans and the house loss path (re-check) | `src/spokes/FixedLoans.sol` 471, `script/launch/FlGate.sol` 8, `src/house/backstop/Backstop.sol` 607, `src/house/Treasury.sol` 140, `src/house/Join.sol` 36 (+ the report gates in the house `Ledger` / `LedgerSettlement`) | 1,262 |
| 4. Morpho lender and stock oracle (first audit) | `src/stocks/StockOracle.sol` 389, `MarketCalendar2.sol` 219, `src/morpho/MorphoLender.sol` 302, `StockLiquidator.sol` 63, `StockMarketSeeder.sol` 44, `MorphoMath.sol` 38 (+ `StocksConfig` in `script/DeployConfig.sol`) | 1,055 |
| 5. Bridge (re-check) | `src/bridge/ImdBridge.sol` 775, `script/LzPaths.sol` 213 | 988 |

Compile-only, out of scope: `script/launch/LaunchBase.sol` and `script/launch/SafeBatch.s.sol` (BridgeBatch and the FL
file import them; `SafeBatch.fl` and `FlGate` are in panel 3). Out of scope as before: `test/`, `lib/`, the keepers, the
launch tooling.

## Audit scope (wave 6, day 1)

Five panels; each objective names its files, properties and BUILD line. nSLOC by the rule below (whole files).

| Panel | Contracts | nSLOC |
|---|---|---|
| 1. Hub and core changes | `src/hub/MinterHub.sol`, `IMinterHub.sol`; `src/ImdUSD.sol` (minters, `lzEndpoint`, `checkBridge`); the core's day-1 changes in `LedgerBase` (`_checkBrake`), `Parameters` / `ParametersBase` / `ParametersRules` (`exoticMargin`, instant lowers, retired kinds), `Liquidator` (`standingBid`) | 474 + 267 + 1,136 |
| 2. Stable module and toll | `src/peg/StableModule.sol`, `IStableModule.sol`, `ERC4626Adapter.sol`, `PegHook.sol` | 1,011 |
| 3. IMD house, as deployed | `src/house/` except `dex/`, `earn/`, `peg/`, `stocks/`, `managers/`, `SavingsVault`, `Pulse`, `MarketHoursFeed`, `MarketCalendar` (and `Backstop.sell`, not reachable); vendored `src/house/vendor/optimism` | 5,536 + 349 vendored |
| 4. Fixed loans | `src/spokes/FixedLoans.sol` | 444 |
| 5. Bridge (re-check) | `src/bridge/ImdBridge.sol`, `ImdUSD.checkBridge`, `script/LzPaths.sol`, `script/launch/BridgeBatch.s.sol` | 775 + 419 |

Not in wave 6: `src/morpho/` and `src/stocks/` (audited from wave 7), the keepers, the launch tooling. Compile-only, out
of scope: `script/launch/LaunchBase.sol` and `script/launch/SafeBatch.s.sol` (BridgeBatch imports them). Out of scope:
`test/`, `lib/`, `script/` other than the files named, unless a finding in scope reaches through them; the deploy
scripts (`script/deploy/Stage*.sol`, `script/house/`) are worth reading for what is set at genesis and what is left
to governance.

## Audit scope (waves 4-5b, kept for reference)

nSLOC per area: Solidity source lines left after removing `//` and `/* */` comments and blank lines, counted per file
with a small script (the same rule as `cloc`'s code lines; pragma and import lines count). This rule gives slightly
higher figures than the previous snapshot's table (for example 1,049 against 1,014 for the same old core files), so
compare areas within this table, not across snapshots.

**Round 1: what the beta deploys (8,005 nSLOC, plus 349 vendored)**

The beta is `script/DeployBeta.s.sol`, which runs `script/Deploy.s.sol` with `BetaConfig` (`script/DeployConfig.sol`):
the full mainnet config with lower lines, a 300k chain-wide debt cap, seats on, and LoopVault and the DEX off. It
deploys every contract below.

| Area | Contracts | nSLOC |
|---|---|---|
| A. Core | `Ledger`, `LedgerBase`, `LedgerSettlement`, `PositionNFT`, `SortedPositions`, `Join`, `ImdUSD`, `Migrator`, `SavingsVault`, `TransientReentrancyGuard`, `IPositions` | 1,671 |
| B. Liquidation and redemption | `Liquidator`, `Redeemer`, `Pricer`, `Treasury` | 573 |
| C. Feeds | `ChainlinkFeed`, `ProductFeed`, `RateFeed`, `LivePoolPrice`, `SwarmFeed`, `SwarmFeeds`, `IFeed`, `IERC4626Min`, `ProvenPoolPrice`, `FeedTraits` | 841 |
| D. Peg | `PegHook`, `FeeNotes` | 596 |
| E. Governance | `Parameters`, `ParametersBase`, `ParametersRules`, `Governed`, `GovernedByKind` | 1,156 |
| F. Seats | `SeatAccount`, `SeatJoin`, `SeatFeed` | 871 |
| G. Peg LP vault and PEG positions | `PegLPVault`, `PegCollateral`, `PegShareFeed`, `PegPositionZap` | 599 |
| H. Backstop and Allocator | `Backstop`, `IBackstop`, `PricerOracle`, `Allocator` | 1,268 |
| I. Measured depth | `DepthSampler`, `ImdDepth` | 430 |
| Vendored (in scope as used) | `src/vendor/optimism`: `MerkleTrie`, `SecureMerkleTrie`, `RLPReader`, `RLPErrors`, `Bytes` (op-contracts/v9.0.0, imports made relative; PROVENANCE.md) | 349 |

**Round 2: Robinhood Chain and the bridge, launching on 12-07 with the beta (1,931 nSLOC)**

Audited early in wave 4 as "after the beta"; they now launch on 12-07. Robinhood Chain runs the SAME core contracts as
Round 1 (one `Ledger`, `Parameters`, `Pricer`, ... per chain) with its own configuration; the chain-specific pieces are
below. The Robinhood configuration, its deploy scripts and the bridge Safe batches have been in scope since wave 5.

| Area | Contracts | nSLOC |
|---|---|---|
| Bridge | `src/bridge/ImdBridge.sol` (LayerZero V2 burn and mint; imdUSD's bridge minter, `Parameters`' `SET_BRIDGE` and `ImdUSD.checkBridge`; per-path inbound delay: instant cap, claims, cancels, bulk-cancel cutoff, queue breaker, governable settings; Safe-only pause, hold, void, cancel and tighten, no guardian), `Pulse` (the sequencer grace on a chain with no uptime feed) | 773 |
| Stock tokens | `src/stocks/StockVault.sol`, `src/stocks/StockJoin.sol`, `src/feeds/MarketHoursFeed.sol`, `src/feeds/MarketCalendar.sol` | 374 |
| Robinhood configuration | `library RobinhoodConfig` in `script/DeployConfig.sol` (types, mats, lines incl. the IMD line 0 at genesis and its raise payload, feeds, chain line, Pulse gap/grace, bridge limits and inbound-delay launch values, DVNs, confirmations, enforced `lzReceive` gas) | 303 |
| Robinhood deploy | `script/DeployRobinhood.s.sol`, `script/DeployChain.s.sol`, `script/deploy/StageChain.sol` (Pulse, ImdBridge and the stock module as resumable deploy hooks) | 201 |
| Bridge Safe batches | `script/launch/BridgeBatch.s.sol` (each chain's path BATCH, created paused; the separate, gated `SET_BRIDGE` file; the gated UNPAUSE file B3), `script/launch/Safe4663.s.sol` (re-creates the mainnet governance Safe at the same address on 4663, simulation only) | 280 |

Compile-only, OUT of scope: `script/launch/LaunchBase.sol` and `script/launch/SafeBatch.s.sol` (1,069 nSLOC), included
only because the bridge batches import them (the deployment record, the stage post-checks and the Safe Transaction
Builder file writer). The rest of the launch tooling (the staged launch scripts, `launch.sh`, rehearsals, the operator
runbook) is not public.

**Other later modules**

| Area | Contracts | nSLOC | This round |
|---|---|---|---|
| Rate manager | `RateManager` | 148 | as before |
| Loop vault | `src/earn/LoopVault.sol` | 510 | out of scope |
| DEX | `src/dex/` | 875 | out of scope |

Out of scope: `test/`, `script/` (except the Round 2 files named above), `lib/`, unless a finding in scope reaches through them. The deploy scripts are worth
reading for the wiring (`script/deploy/Stage*.sol`): what is set at genesis and sealed, and what is left to governance.

## Key invariants

1. **Supply equation.** At rest, `totalSupply == Σ debt + Σ badDebt + reserveBacked + migrator outstanding + peg keeper
   outstanding + bridge received − bridge sent` (see the `LedgerBase` header; a queued inbound bridge transfer counts as
   received when it is claimed, and the bridge's `queued` holds what is pending). Flash-minted amounts exist only inside a
   transaction (`circulating()` is the supply before the transaction's first mint or burn). The edge premium and interest are minted on both sides at once.
2. **Solvency and health.** No action that adds debt or removes collateral leaves a position below its type's liquidation
   ratio at the borrow price (`min(low, cap)`; a charged rate change and a de-risking repay-and-withdraw at `low`: neither
   is a borrow), and none is allowed unless the price is fresh, its two legs agree within `skew` and every swarm leg it
   reads has converged on its last attested value. Repayments and deposits need no price. Liquidation health uses the position's BOUND risk version.
3. **Line.** For every type, `debt + badDebt <= line`; on a capped chain the chain-wide sum (and any group cap) holds too.
4. **Edge capacity.** The SUM of every edge type's debt plus bad debt stays within the edge sleeve's `edgeCapacity`, less
   the edge debt under a live liquidation mark. Checked wherever edge debt is created.
5. **Sleeve accounting.** A sleeve's shares are claims on vested imdUSD plus the collateral it holds, per token; exits
   are pro rata in kind; booked but uncovered bad debt on its types is netted out of the imdUSD used to price
   conversions, pay exits, bid and size edge lines; a bid or a cover never spends below `MIN_RESIDUE` (1 imdUSD); a
   deposit converts only after a full day bucket and never while the booked loss exceeds the cover room. Edge bad debt is
   covered by the edge sleeve first, then the Treasury (`Treasury.coverBadDebt`).
6. **Depth rule.** For the IMD-collateral type: `line x (1 + chop) + redeemCap (+ other chains' IMD lines) <= k x
   depthIMD`, with `depthIMD` the measured depth, capped by a posted ceiling.
7. **Timelock.** Every governed raise (lines, risk values, fees, minters, new types, the depth leg, depth ceiling, sleeves, Allocator limits)
   waits 48 hours; lowerings that reduce risk are instant and cancel pending proposals touching the same field; a queued
   proposal expires 14 days after its ETA; one pending slot per kind.
8. **Minters set once.** imdUSD has four minters, each fixed once: `ledger` and `migrator` (wired by the deployer),
   `keeper` (the peg hook, set by the deployer before the seal) and `bridge` (set once through the timelocked
   `Parameters`; on each chain the Safe proposes it only once the bridge re-check is clean, and until it applies the
   bridge mints nothing). The imdUSD token has no owner, upgrade, pause or rescue.

## Trust model

Since the structure pass (see the top): every governed contract's loosening is queued by the Safe in the chain's one
`Timelock` and lands only when the Safe executes it (48 h to 9 days after the queue); nobody else applies anything, and
an instant act drops nothing queued. Where the text below says "anyone may apply", a pending proposal, `cancel()`, `hold`
or RELEASE, read the structure-pass section: the bridge's instant refusals are `voidPayload` and `refuse` only.

- **Governor:** a 2-of-3 Safe, immutable in each contract. It acts only through the 48-hour timelocks of `Parameters`,
  `Treasury` and `Allocator`, except instant actions: the risk-reducing ones (lowering a line, a cap, a keeper cap, a
  depth ceiling, a bucket; disabling a sleeve listing; freezing the Allocator), unfreezing the Allocator, and
  `Allocator.returnToTreasury` (funds held there back to the Treasury, no bucket), and `Treasury.retireReserve` (burning
  Treasury imdUSD against reserve-backed supply; it was permissionless before wave 2). It cannot move user collateral or
  mint imdUSD directly. It can name one bridge minter, once, through the 48-hour timelock (`SET_BRIDGE`): that minter
  can mint without limit and burn from any holder. `ImdUSD.checkBridge` refuses, at propose and at apply, a candidate
  that does not report itself wired to this chain's imdUSD, LayerZero EndpointV2, Safe and Treasury (it reads the
  candidate's own views, so a contract written to report that wiring passes). On 12-07 it names `ImdBridge` on both chains, once the bridge
  re-check is clean (`script/launch/BridgeBatch.s.sol` refuses to write that file otherwise).
- **Bridge (no guardian):** only the Safe acts on `ImdBridge`. Its instant acts can only close or delay: `pause` a path,
  `hold` one inbound message (72 h, once per nonce, never renewable), `voidPayload` a payload hash for good,
  `cancelClaim` one queued transfer, `tighten` a path's delay settings (lower the instant cap or the queue breaker,
  lengthen the delay, move the bulk-cancel cutoff earlier; each field lands at the tighter of the argument and what
  stands) and `tripBreaker`. None of these instant acts, nor `cancel()` of a pending proposal, can be made to revert by
  another account's transaction (a stale target is a no-op), so the Safe can batch them. Everything that opens, loosens or releases
  (UNPAUSE, RELEASE, UNVOID, UNCANCEL, RESET_BREAKER, SET_DELAY, paths, libraries, DVN configs, limits) waits 48 hours,
  and once it has waited anyone may apply it. Value relies on the DVN set (3 required: LayerZero Labs, Twinstake, P2P;
  floors in source) and LayerZero's EndpointV2. Against a compromised DVN set the INBOUND DELAY is the bound: per path,
  what mints at once is at most the instant cap C per day (decaying; C + C x t / 1 day over any interval t); anything else
  queues and is claimable by anyone only after the path's delay D, inside which the Safe pauses the path or cancels; with
  no human action at all, at most the queue breaker B queued within 4 UTC days reaches a claim before the path trips
  (launch values per path: C 5,000/day, D 12 h, B 50,000; limits 50,000 per day each way). Every timelocked act that can let
  a refused packet run again (UNPAUSE, ANY SET_PATH on a set path, a SET_DELAY raising C) restarts the instant allowance
  empty, and a payload the Safe held or voided always queues for D when it runs (a hold is a delay, not a void). The minimum transfer (10
  imdUSD) bounds how many honest nonces a forger can consume. An off-chain watcher holds no key: it matches `Received`,
  `Queued` and `PacketVerified` on one chain with `Sent` on the other and alerts the Safe's signers.
- **Robinhood Chain sequencer:** a silence longer than the Pulse gap opens a grace in which liquidations, stock auction
  takes, write-offs, redemptions and new debt (a borrow, a withdrawal that leaves debt, a charged rate change) wait;
  repayment and deposits always run. The Pulse sees only silence: anyone may poke it, so a sequencer that censors but
  still includes a poke opens no grace (accepted).
- **Swarm attester:** swarm-priced feeds (sIMD legs, NHI, seat median and spot, the depth leg) accept an EIP-712
  attestation only from one pinned signer, for one pinned question (bound by hash), with absolute floors (panel of at
  least 100, at least 51 agreeing). Every valid attestation is a target: the stored value moves toward it by at most a
  fixed cap per epoch, and (spot and seat leaves only) the one step that opens an epoch after a silence (maxAge plus an
  hour) by at most 2x the cap; within an epoch every stored value stays within one cap of every other. Nothing beyond the
  live epoch's anchor, its stored range and the last target is remembered. Relaying is permissionless. A compromised
  attester (or a wrong majority) moves a leg one allowance per epoch for as long as it lasts, and about as many epochs
  of honest attestations undo it; the response is the governor's instant `Parameters.lowerLine(ilk, 0)` (no new debt on
  the type, liquidations continue) and a re-point. sIMD's spot leg is the proven pool price, with no attester in it: a
  wrong sIMD median cannot set the liquidation price below the proven price (less `skew`). NHI and seat legs have no
  such twin. On a remote chain with no block clock only the deployment relays a feed's first value.
- **Chainlink:** aggregators are trusted within staleness bounds; answers at the aggregator's min/max clamp or above a
  sanity cap read as unpriced.
- **Allocator callers:** the rule-driven actions are open to anyone; a caller picks only the MOMENT. Every action draws on
  the same Safe-set targets and refilling buckets, so a bucket is the most an action can move in its window. Rule-driven
  calls emit `Ruled` (and `AuctionStarted` / `Bought`); `Acted` is emitted only for a keeper's or the governor's action.
- **Keeper role:** a key the governor may add to the `Allocator` through its timelock (THE BETA ADDS NONE). It CAN move
  protocol funds held by the Allocator between the Allocator and allowlisted protocol targets only, each within its bucket
  and a two-feed slippage bound; it CANNOT name a recipient, raise a bucket or add a target, move user funds, mint imdUSD
  or change any parameter.
- **Freezer:** the Safe, from genesis (there is no separate freezer key). `freeze()` stops every keeper and rule-driven
  Allocator action; only the governor unfreezes. An operator watches the Allocator's logs and alerts; it holds no key that
  can move or stop protocol funds. Permissionless chores (relaying attestations, sampling `DepthSampler`, poking
  `ImdDepth`, marking and liquidating, starting auctions) anyone may run.
- **Seat claim rules:** `SET_SEAT_CLAIM` refuses a listed set of token-moving selectors (approve, transfer, permit,
  burn, ERC-4626 and Compound-style redeem/withdraw, ERC-6909 operator forms and others). A denylist cannot be complete:
  what a selector does is the target's code, so every claim-rule proposal must be reviewed against the target's ABI and
  code before the Safe signs it.
- **Issuers:** USDC/USDT can blacklist addresses; stock tokens (Robinhood Chain) carry issuer pause, blocklist and `adminBurn`
  keys that the protocol cannot prevent, only cap by debt lines.
- **Relayers and samplers:** permissionless; liveness of swarm-priced types depends on someone buying and relaying
  attestations. Stale prices stop borrowing, not repayment.

## Known issues and accepted risks

Items below are known and do not need to be reported unless you find a materially worse consequence.

### Known issues after wave 8b (this snapshot)

The current statements: where a line below (any list, the structure-pass list included) repeats or changes one of these,
this one stands. Each names the wave-8b finding it answers (M1-M2, L1-L17, see "Wave 8b fixes").

#### Stocks
- **The forced release is the Safe's alone** (M1, L1): `proposeForce(id)` and `forceRelease(id)` are governor-only and
  name the freeze they act on. No permissionless apply is left anywhere: the structure-pass line "`StockOracle.forceRelease`
  is the one permissionless apply left" no longer applies. The incident batch `[timelock.cancelAll(lender), refuse(id)]`
  needs no `cancelForce` (it stays available).
- **An unreadable `effectiveAt` fails closed** (L2): the market reads frozen and `sync` records only `heldAt` until the
  getter answers again. Replaces "An unreadable `effectiveAt` reads 0 (the sync records bound it)" in the goal-audit list.
- **A token whose `effectiveAt()` reads 0 never settles the step base** (the L4 rule's other side): `STEP_SETTLE` is
  measured from `syncedAt` to the change's `effectiveAt`, so a token that answers 0 measures no time, the base never moves,
  and small steps add up against it until their total passes `SMALL_STEP` and the market freezes for the Safe's forced
  release (liveness, fail-safe). On 4663 `effectiveAt` reads the change's scheduled time (as measured there).
- **The backstop seize is capped by collateral, not by debt** (L3, docs only): in Morpho's `seizedAssets` mode a seize worth
  more than the debt left underflows inside Morpho, so a dust repay on the borrower's behalf (anyone's `repay`) or a price
  rise in front of a seize sized to close the whole debt makes the call revert. Liveness only (nothing is spent; Morpho's
  own liquidators are unaffected). Operator rule: size a debt-closing seize under the debt by a margin (at least 0.1% of the
  debt and the price's one-round move) and re-send smaller on a revert.

#### House first loss
- **A chain of short waits keeps old requests payable** (L8, docs only; the true claim bound): waits that start less than
  `CLAIM_WINDOW` after the last one ended join the chain, and a request the chain held stays payable until `CLAIM_WINDOW`
  after the chain ends, however long it runs. So the set that can leave ahead of the next booking is every request matured
  since the chain began, not only those inside one 2-day window (replaces the 2-day bound of "Exits inside the claim window
  before a loss" for a chained wait). Each wait needs a real booked edge loss; an exit is pro rata and net of what is booked.
- **Refused but priced in-kind tokens** (L5): judged dust at max(the live high, `lastHigh`); a material holding makes the
  report wait. A token with no price (low 0) keeps the earlier rule (retired, or dust at its last good price; the CBS-2
  residual).
- **What a wait nets** (L6, L7): `netVested` nets min(the booked edge bad debt, `collectable()`), the part a cover can burn;
  the rest is booked interest the report cancels. The house Treasury's surplus and `BadDebtCovered` follow what the Ledger
  took.

#### Liquidation record and borrowing
- **No stored `bindAt` moves** (M2): a later version no harsher than a pending one binds on its own terms; positions still
  on the old version may pass through the superseded pending one, which keeps its full `RISK_GRACE`.
- **Interest is simple per touch** (L10 residual): a call that moves nothing keeps the recorded debt and its clock, but any
  call that moves 1 wei (a repay, an add, a borrow; `repayFor` and `addFor` are anyone's) still records the accrued interest
  into the recorded debt, so a stranger can compound another's interest once per call at the cost of gas and 1 wei.
- **Repay dust inside a grace** (L9): a partial repay is refused only below min(the stored dust, the bound record's dust);
  a borrow uses the stored dust and rebinds. Inside a dust raise's `RISK_GRACE` a position can therefore sit between the two
  dusts after a repay (it was "a repair keeps the old version"; the repay's dust now follows that version too).
- **Signed borrows carry no risk version and no rate bound** (L12, docs only): a `BorrowFor` / `OpenFor` lands under
  whatever liquidation record and rate floor are stored when it is relayed (the relayer picks the block). One signed before
  a harsher SET_RISK and relayed after its execute rebinds the position to the newest version (also one still inside its
  grace) and moves the whole debt to a raised rate floor. Signers keep deadlines short and bump their nonce (`bumpNonce`)
  when a SET_RISK is queued.
- **Core `Ledger.wire` is one-shot** (L11): a first call missing the Redeemer or the Liquidator reverts; nothing can be
  re-wired after it.

#### Bridge
- **Refusals are keyed without the sender** (L15): `refuse(srcEid, sender, nonce, hash)` and UNREFUSE refuse that payload
  at that nonce of that path whatever sender they name (`lzReceive` runs only the path's peer); the sender is only logged.
  The structure-pass line "`refuse` covers one nonce" stands.
- **Acts that need a paused path need it for 48 h** (L14): at execute a SET_PATH lowering `inLimit`, a SET_DELAY shortening D
  and a RESET_BREAKER of a tripped path need the path paused without a break for `REOPEN_GAP` (`pausedSince`, written when
  `pause` closes an open path; a path that has never been open counts as paused). So the Safe pauses at least 48 h before it
  executes one; an incident batch that pauses at once and executes such an act in the same transaction reverts `PathOpen`.
  Replaces the structure-pass line "A stale SET_DELAY": a SET_DELAY queued before a `tighten` and executed after it can
  still undo the tightening, but only on a path paused for 48 h, so no claim queued while the path was open is freed early
  (wave-7 C14 holds); the incident batch's `cancelAll(bridge)` still kills it.
- **UNPAUSE and a receive-library grace** (L16): an UNPAUSE queued before a receive-library pin whose grace ends after the
  UNPAUSE's queue block is refused at execute (`GraceRunning`); one queued during the grace was already refused at queue.
  The Safe queues the UNPAUSE again after the grace (48 h more).
- **`BridgePathCheck`** (L17) also refuses a path that is tripped or carries a fee.

#### Sizes
- Not measured on this commit (Solar only): `ImdBridge` grew (two mappings, the execute checks). See "Structure pass" for
  the last solc sizes.

### Known issues after the structure pass (the fifteenth commit)

Current, except where the wave-8b list above changes a line: where a line below (any list) repeats or changes one of these, this one stands. The lists below
this one describe the code as it stood when each was written; the lines on code the structure pass removed are listed
at the end of this subsection and no longer apply.

#### Governance (one Timelock per chain)
- **Only the Safe lands a change, and only by two transactions**: queue, then execute 48 h to 9 days later. A change not
  executed within `EXPIRY` (7 days after its ETA) is dead and must be queued again (another 48 h): a Safe unavailable for
  that week loses it (liveness). Contradictory changes can wait side by side; the Safe picks the order. The Timelock has no
  upgrade path; `DELAY` and `EXPIRY` are constants.
- **`Timelock.execute(id)` lands whatever operation has that id** (stated, no code change): the Safe's execute
  files predict the id when built. If queue files are executed in another order than simulated, or another queue lands
  first on the same Timelock (Ethereum's serves the core, the house and every spoke), a signed execute lands a different
  queued change than its file names. Nothing unvalidated lands (the other operation was queued by the Safe and is
  validated again), but not the change the signers meant at that moment. Operator rule: sign an execute only after its
  `Queued` event shows that id, target and payload.
- **A fully signed Safe transaction can be relayed by anyone, later** (stated): "only the Safe executes" fixes
  WHO, not WHEN, once every signature exists (signatures are often public in the Safe transaction service). So a searcher
  can land a signed `Timelock.execute(payout)` one transaction ahead of a liquidation that books bad debt (the case goal
  audit 2 TGE-1 closed): the Treasury payout guard reads only bad debt already booked. Operator rule: the last signer sends
  a Treasury payout's execute at once and never leaves it fully signed in the service.
- **Instant acts withdraw nothing queued**: the Safe's incident batch starts with `timelock.cancelAll(target)` (or
  `cancel(id)`). `cancelAll` kills every operation queued for that contract before it, unrelated ones included (queue
  those again). A forgotten cancel is not a hole by itself (nobody else can execute), but the stale change must never be
  executed later without reading the state again.
- **Hub reserve mark per operation**: SET_EXOTIC_CAP and RELEASE_RESERVE are judged at execute on min(the reserve at
  THEIR queue less every outflow since, the reserve now) (`reserveLowOf(id)`); a cancelled or expired operation leaves one
  dead storage word. "The hub's low-water mark falls by gross outflow" (goal audit) holds per operation.
- **`lowerCap`'s unit guard reads the cap STANDING** (`capBeforeRaise` removed, core and house): refused iff the figure is
  0 or under 1/100 of the cap in force. After the Safe's OWN executed raise a halt figure built against the old cap can be
  refused; the halt then lands in steps of at most 100x (one batch). With no cap standing any non-zero figure lands.
- **Treasury payouts of ANY asset** need the Safe's execute (was: imdUSD only); owed collateral likewise.
- **`StockOracle.forceRelease` was the one permissionless apply left** (no longer: governor-only since wave 8b M1): its
  governor proposes a release of one freeze; 48 h later only the governor lands it. It is outside the Timelock by design (it only ends a freeze the Safe chose to end).

#### Bridge
- **`refuse` covers one nonce** (stated): a forgery the Safe answers with `refuse` instead of `voidPayload` can be replayed
  at another nonce and run there; a replay of an honest payload whose twin has not run yet can be replayed at many nonces
  (one `refuse` each) while the DVNs are compromised (`pause` covers them meanwhile; once the twin runs, one `voidPayload`
  covers all). The watcher alerts critically on a refused payload that matches no `Sent` and names `voidPayload(hash)`;
  the operator runbook says which act is for which case. Not guarded in code.
- **A dead required DVN stops the path for at least 48 h** (stated): with SKIP gone, a packet nobody verifies blocks the
  later nonces of its path until the DVN signs late or a 48 h SET_CONFIG names a set that will. (SKIP would not have helped
  before the config change either.) Nobody can skip, nilify, burn or clear our packets.
- **Reopen spacing** (fixed in the fifteenth commit): UNPAUSE lands only `REOPEN_GAP` (48 h) after the path's last path / library /
  config change and never while one is still queued, so the void sweep has 48 h after a DVN fix and an inbound lower keeps
  the path closed >= 96 h (`_setLimit`'s bound). A SET_CONFIG of a SEND library counts as a path change too. A queued
  SET_DELAY or RESET_BREAKER (acts that need the path paused) blocks a separate UNPAUSE of its eid until it is executed,
  cancelled or expired (two queued reopen BATCHes for one eid therefore block each other until one is cancelled). The bridge
  reads `Timelock.isLive(id)` for the ids it noted for that eid (no payload read), so an executed, cancelled, `cancelAll`-killed
  or expired one never blocks; the list is never pruned, so UNPAUSE costs about 8k gas per id ever noted for that eid
  (~2,000 before a block's gas cap).
- **A shorter delay only on a paused path** (wave-7 C14, kept): `claim` reads D at claim time and the forger chooses when
  claims queue, so a shortening executed on an open path would free claims queued while the signers signed.
- **Re-proposals and the Safe's own order**: UNVOID / UNREFUSE take any payload (on one not refused they only make it
  queue), UNCANCEL any existing claim (a stranger's `claim` in front of `[cancelClaim, queue(UNCANCEL)]` must not revert
  the batch), a library already pinned is a no-op, UNPAUSE of an open path is a no-op at execute. SET_CONFIG on a library
  not pinned (pins in the same BATCH count; the old receive library in its grace counts) is refused at queue and at
  execute: build it against the pins standing. A RESET_BREAKER (now `(14, eid)`) needs a paused path; an UNPAUSE cannot be
  queued during a receive-library grace. A RESET_BREAKER after a SET_DELAY that trips the path in the same BATCH resets
  that trip (the Safe's own BATCH; not guarded).
- **A stale SET_DELAY** (no settings version any more; restated in the wave-8b list, L14): a SET_DELAY queued before a
  `tighten` and executed after it undoes the tightening (since wave 8b only on a path paused for 48 h); the incident batch's `cancelAll(bridge)` kills it, and the Safe never executes a stale SET_DELAY.

#### Stable module (stateless vault path)
- **A vault loss reaches the hub only by the Safe's `reportLoss`**: between a vault loss and that report the hub's brake
  does not see it (the leg itself closes mints per call while R < minted and exits pay at feeMax). No vault on day 1.
- **An exit past idle reverts while the vault does not pay**: `quoteRedeem` / `maxRedeem` assume the vault releases what
  it says; integrators retry or ask for what idle covers (`stable.balanceOf(module)`).
- **SET_YIELD to no adapter writes the booked position off**; if that vault later pays, the value is reachable only by
  listing the same adapter again, and then only under the harvest rate cap. Dust under one unit booked is dropped by a
  switch.
- **A vault whose `liquid()` over-states** makes idle exits cheaper by at most feeMax - feeMin and makes the emptying
  `rebalance` revert while it lasts; one that reads fine and releases nothing closes the leg's mints while it lasts.

#### One Ledger: differences kept
- **The house has no owed-collateral route** (unchanged, stated before as FR2-D4): a collateral token that refuses the
  house Treasury stops house liquidations, harvests and write-offs of its type; the core keeps it as owed. Listing rule:
  no blocklistable or issuer-pausable house collateral (day 1: sIMD, seats).
- **Dead house parameters**: house storage and kinds nothing in the house reads (`setGenesisSavings`, `setGenesisNotes`,
  OPEN_NOTE_SERIES, SET_SAVINGS_SHARE) land and do nothing. The house borrow's brake is judged after its other bounds (the
  core's before the upfront fee): only which error a doubly refused borrow shows differs.

#### Removed by the structure pass (these lines below no longer apply)
- Goal-audit list: "Endpoint acts are decided at apply", "DROP closes any held nonce", "One pending slot", the old
  "Re-proposals land in every order" and `_setLimit` lines (restated above), `lowerCap`'s `capBeforeRaise`, "House
  Allocator lowers" (the house Allocator is removed), "every other asset still applies by anyone" (Treasury payout).
- Wave-7 list: stable "A refused exit returns 0", "PULL_GAS", "A vault whose withdraw a stranger's outer frame can make
  revert", "abandonVault names the vault it drops", "The frozen exit path" (its halt), "SET_YIELD's apply and a one-block
  dip"; fixed loans "A second matured change can undo an affirm once" and "FL file" (`lowerAndAffirm`); bridge "DROP on a
  never-held nonce", "hold binds NIL", "Counters", "Re-proposals inside an incident batch"; every line saying a change is
  applied "by anyone", "at a moment anyone picks" or "eta to eta + 14 days" (now: the Safe executes, within 7 days).
- Earlier lists: every hold, RELEASE / DROP, NIL-hold, `HOLD_TIME` and ENDPOINT_* line, `cancel(kind)` / SeveralPending,
  "an instant act drops the pending proposal" (core, house, hub, lender, stable module, fixed loans, calendar), the
  stable module's halt-on-refusal, share cut and `abandonVault` lines, "A one-block dip of a listed vault".

### Known issues after the goal audit (the fourteenth commit)

Current, except where the wave-8b or structure-pass lists above change or remove a line: where a line repeats or changes one of
the earlier lists below, this one stands. Each
names the goal-audit finding it answers (job `92cb2435`) or, tagged "goal audit 2", the goal audit 2 finding (job
`003a4a61`); FR2-# lines answer the internal review of the goal-2 fixes.

#### Liquidation and governed changes
- **Versioned liquidation record** (GLP-1/2/3): a position stays on the version of its type's liquidation record it last
  took on risk under. A change harsher in any field (a higher mat, chop, skew, yieldFee or dust; a larger non-zero target
  buffer, or a buffer of 0 = close in full) binds `RISK_GRACE` (7 days) after it is applied, whoever applies it; a change no
  harsher in any field binds at once. A borrow, a withdraw or any other risk-increasing act rebinds the position to the
  newest version (also one still inside its grace); a repair (deposit, repay) keeps the old one. A mixed change waits as a
  whole (the Safe can split it). Not versioned, by design: `cut` and `chip` (they split the penalty; the borrower gives up
  the same collateral, and the payer bounds its receipt with `minPaid`) and every borrow-side number (`line`, `rateFloor`,
  `cap`, `pegFloor`): a skew raise reaches BORROWING at once and liquidation after the grace (the yield any harvest
  settles is priced at the bound skew too).
- **liquidate(id, minPaid, maxRepaid)**: on the caller path the payer receives at least `minPaid` collateral and repays at
  most `maxRepaid` imdUSD, or the call reverts. The standing bid does not read them (the caller pays nothing there, `paid`
  is 0). `liquidate(id)` / `bite(id)` remain and are unguarded. Keepers and the site use the three-argument form, by
  private send.
- **A yieldFee raise is retroactive after its grace**: the harvest that runs after the raise binds charges the new fee on
  ALL yield since the position's last harvest, earned before the raise too. The keeper harvests the type inside the 7-day
  grace (operator rule); a position nobody harvests pays the new fee on its older yield.
- **SeatJoin's reward credit reads the stored yieldFee** (not the bound record): a raise reaches seat reward credit at once.
  Not a liquidation read.
- **House `lift` is instant**: a raised rate floor (48 h timelock) moves house positions under it to the floor at once
  (anyone's `lift(id)` after the apply): faster interest from then on, no debt added and no health change at that moment.
  It is NOT inside RISK_GRACE: a position within (MAX_RATE_FLOOR - its rate) x 7 days of debt of its line (at most about
  0.94% of debt) can become liquidatable inside the week a harsher liquidation record would have given it (goal audit 2
  LRH-2; the rate floor is unversioned by design). In the core and, since goal audit 2, the house, a borrow on a position
  under the floor in force moves it to the floor (no premium, the cooldown untouched; XRR-1). A signed `borrowFor` moves the
  rate the same way (PSM-1: the NatSpec said it kept it).
- **Edge split settles first** (goal audit 2 LRH-1): `lowerEdgePremium`, the ADD_SLEEVE_ILK apply and
  `setGenesisEdgeIlk` accrue the type(s) before the edge/Treasury interest split changes, so interest booked before the
  change is split at the old terms whoever applies it.
- **House grace and `maxLull`** (GLP-6): a running grace ends at the end stored at the mark; a lowered `maxLull` reaches
  only later marks.
- **Read at once, not versioned** (goal audit 2 M14-2): the hub's per-spoke reserve share (`reserveShareBps`, class 4, at
  most 50%) is read live by every house `_collect`, so a change splits interest booked BEFORE it too between the hub
  reserve and the Treasury (two protocol sinks; the borrower's repay, seizure, penalty and health do not move). Also read at
  once on the house liquidation path: the ADD_SLEEVE_ILK `edgeIlk` flip (the Liquidator's edge capacity and sleeve choice)
  and RETIRE_SLEEVE_TOKEN (the sleeve's `nav`, so its `bidRoom`).
- **`liquidationNeed` is the debt a liquidation CLOSES** (goal audit 2 LRC-2): repaid + bad. For a position worth less than
  its debt at the price it reads, that is the whole debt, while the liquidation repays the collateral's worth and books the
  rest as bad debt; the standing-bid gate (`bidRoom >= need`) therefore skips a sleeve whose room covers the real repay
  (conservative: the caller path runs).

#### Treasury, brake, fee base and the hub
- **Treasury imdUSD payout guard** (CBS-1, core and house): `retireReserve`, `payNote` and the Safe's timelocked payout of
  imdUSD revert `BadDebtOutstanding` while any bad debt is booked, and the payout reverts `NotesShort` (the retire is cut)
  past the fee notes' outstanding face. Core `coverBadDebt` is anyone's and covers what the balance allows at once, so
  booked bad debt holds the payout only while the Treasury has no imdUSD. In the house, bad debt on an edge type stays
  booked during an in-kind first-loss wait, so house Treasury imdUSD payouts wait with it. Since goal audit 2 (TGE-1) the
  imdUSD payout lands only when the governor executes it, and since the structure pass every payout of every asset does
  (the guard reads only bad debt already booked; a fully signed execute can still be relayed later: structure-pass list). `payNote` keeps the booked-only guard: a matured note's
  redemption ordered ahead of such a liquidation in the same block is not held (it is the holder's claim, bounded by the
  notes' outstanding face). 
- **The fee base has a third gas-only route** (BFB-1, stated): the Morpho lender's allocator (`MorphoLender.withdraw`
  burns, `supply` mints) can split a round trip over two transactions for gas, up to the lender's principal and each
  market's idle liquidity, at most its hub row cap. It lowers `feeBase()` (brakes sooner, redemption fees higher) for 1-2 h
  and never raises it. The allocator is our keeper key or the Safe, and the keeper never cycles a row (operator rule).
- **A later zero supply is a fee-base record** (BFB-2): after launch, a supply of 0 standing at a transaction's start
  (every unit has left a spoke chain) is kept like any other low: until a mint has stood across a bucket boundary
  `feeBase()` reads 0, so the brake allows no unbacked supply and a redemption pays the capped fee. Only a chain's first
  mint or burn ever opens the launch window.
- **The hub's low-water mark falls by gross outflow** (hub F1, liveness only, stated): the mark never rises, so an
  unfrozen spoke's `reportLoss` -> `restore` round trip leaves the reserve as it was and the mark lower, for gas; looped,
  it zeroes the mark and every queued RELEASE_RESERVE / SET_EXOTIC_CAP then reverts `BadConfig` at execute, again after each re-queue
  (the mark is per queued operation since the structure pass). No imdUSD moves. `freeze(row)` stops the round trip (a frozen row's restore mints nothing back), not a
  first report: a frozen row's `reportLoss` still burns reserve to cover its loss (real, up to its outstanding) and lowers
  the mark with it, so each refill of the reserve can be followed by one more such report and a re-proposed
  RELEASE_RESERVE / SET_EXOTIC_CAP can revert again (goal audit 2 M3; liveness only, no imdUSD leaves the system; the
  reserve burned stays in `covered` until RELEASE_COVERED / `repayReserve`). Our spokes do not loop it. Wording (hub F2): a spoke's own mint parked before a SET_EXOTIC_CAP is
  proposed lifts the exotic ceiling by at most its room x `reserveMultiple`.
- **Redemption while an issuer pauses or blocklists** (core-redeemer F1, stated): the payout is a plain `Join.exit` to the
  caller, so while the collateral's issuer pauses the token, or blocklists the caller, the whole redemption reverts with the
  token's error (nothing moves; that type's floor is shut for the pause). Every position of a type pays in the same token.
- **Harvest order** (core-yield-harvest F2, stated): a visited position whose own harvest pays all its debt is skipped but
  counts against `maxPositions`: a prior harvest can change how much a small `maxPositions` fills, never the price or fee.
- **An oracle-sourced RateFeed** (core-yield-harvest F1; Base wstETH): a negative answer is unpriced; a spike inside the
  growth cap is accepted. The headroom is NOT reset by a poke (goal audit 2 FG-2): `highRate` survives it, so a wrong-high
  answer in any later block, the poke's own included, reads up to a ratcheted `highRate`; the take above the real rate stays
  at most one unpoked day's headroom (about 0.09% of the rate at 0.1%/day, of which the borrower loses the yieldFee), not
  cap x time since the last poke. The keeper still pokes daily. A position's yield mark starts at max(rate, `highRate`) on
  every route that marks shares (a new or emptied position, a debt-free one, a deposit's blend; goal audit 2 FG-3): a return
  from a dip below the high is never harvested as yield; after a REAL loss nothing is harvested until the rate passes the
  old high again.
- **A type's yield source must answer `highRate()`** (a review of the goal-2 fixes, FR2-D2; fixed in code): every harvest
  reads it (the first mark is max(rate, `highRate`), FG-3), so a source without it would revert deposit, repay, borrow and
  liquidation of its type. ADD_ILK (at propose and again at apply) and the genesis `addGenesisIlk` refuse (`BadConfig`) a
  yield source whose static `highRate()` call fails or returns under 32 bytes (core and house). Every day-1 yield source is
  a RateFeed.
- **Dust reference before a feed's death** (CBS-2 residual, core and house Backstop): the dust rule's reference
  (`lastHigh`) is refreshed on every conversion step (deposit, cancel, realize, request, bid). A re-price with no such step
  between it and a feed's death still reads the older price, so a holding under DUST_VALUE at that price counts as 0: at
  most DUST_VALUE x (price at death / `lastHigh`) moves between the converting buckets. `closeBid` prices from the oracle
  itself and only writes `lastHigh` (goal audit 2 C3).
- **`lowerCap` reads no price** (GIA-1): see the structure-pass list (the guard reads the cap standing; `capBeforeRaise`,
  goal audit 2 M1 / FR2-1, is removed with the stranger's apply it answered). A figure too low only tightens (borrows and
  plain withdrawals of indebted positions on that type wait) until SET_CAP lifts it in 48 h. The Safe's files check the
  unit (operator rule).
- **The deployer before the seal** (GIA-2, stated; the deployer key is an attacker until sealed): the governor's instant
  lowers already land before `seal`, but the wirer's genesis setters write the same numbers directly, so the wirer can undo
  such a lower with no proposal. The Safe treats a pre-seal lower as void and repeats it after the seal.
  `setGenesisTarget` is refused once the type has debt (goal audit 2 LRC-1: it rewrote the buffer of the record open
  positions are bound to, in place, with no new version and no grace); `Ledger.open` has no seal gate, so positions can
  exist before the seal.

#### Stable module and peg toll
- **Path-averaged peg toll** (peg-toll-hook F1; REPLACES every earlier line saying a split push pays about a third of the
  toll, an overshoot past $1 is tolled on its whole amount, or an exact-output swap pays about 4% less): each slice of a
  swap pays the rate at the price where the pool traded that slice, so a swap pays the rate's amount-weighted average over
  its own path, from where the previous swap left the pool. A push split into any number of swaps, in one transaction or
  over several blocks, pays what one swap would, as long as nothing moves the price back between the
  pieces (within one unit per swap: since goal audit 2 F1 the early return tests the rate in the path's own FINE units, so
  a piece ending in the sub-pip sliver past +-0.25% no longer skips it). A swap that crosses $1 pays only on its slice past the band; an exact-output swap pays the average rate on its
  input as settled. A single large sell pays LESS than the old end-price rule charged: the -1% wall's 5% applies only to
  the slice past -1%, so one dump can print below $0.99 for a block. The toll prices pushing; it is not the floor:
  redemption and the stable module are. Gas: the walk adds about 5.2-5.5k per initialized tick crossed (warm) on top of the
  pool's own ~16k; anyone can place one-tick positions (liquidity 1, ~0 capital) across the band to raise every tolled
  sell's gas, and a single tolled sell then fits EIP-7825's 2^24 per-transaction cap only up to about 770 crossed
  initialized ticks (measured: 800 ticks 17.35-17.55M gas, the same ticks crossed with no walk 13.0-13.4M; goal audit 2 F2;
  the walk is kept). A larger dump must be split, which the path rule makes toll-neutral (only the extra base gas); swaps
  toward $1 never walk.
- **A band closed by SET_BAND emits `BandSet`, not `BandClosed`** (SRBG-1): a `SET_BAND` to a new feed closes the band;
  the reopen delay counts from the FIRST good poke on the new feed after the apply, not from the apply, so it takes two
  pokes at least `reopenDelay` apart (goal audit 2 SM-E2): the keeper pokes in the apply's block (whoever applies, up to 14
  days after maturity) and again after the delay; watchers read `BandSet` with a new feed as a close.
- **rebalance after a deposit** (SDC-1): the deposit must be released now (1 ppm) or `rebalance` reverts `Impaired`; a
  stranger draining the vault's liquidity in front can make one `rebalance` revert, not the leg. The check is point in
  time (goal audit 2 SM-E3): at a lending-type vault a borrower can take the cash one block after a deposit that passed,
  and while he holds it the leg's minting is closed (`Impaired`) and exits price on idle only; nothing is halted and
  minting reopens when the cash returns. SET_YIELD listing rule (governance): no vault whose withdrawals depend on
  third-party cash. Day 1 lists sUSDS only.
- **Who sweeps the toll first moves the module's price** (goal audit 2 XPMF-1): `PegHook.sweep` is anyone's, and pending
  toll swept into a leg raises the liquid reserve the exit and mint fees are priced on. An exiter who sweeps first exits
  cheaper; a minter who mints before anyone sweeps mints cheaper. The gain is at most (feeMax - feeMin) x the pending toll
  per exit (0.4% at deploy, at most MAX_EXIT_FEE 1% on a governed curve), taken from fee income the leg's owned value would
  have earned, never from users or from R >= minted. Measured: +11.50 USDC on a 15,000 exit with 4,824 USDC pending.
- **The daily mint bucket can be used up for the fee** (goal audit 2 SM-E4; as for fixed loans' opening, under "Known
  issues of the day-1 build"): a same-block mint and full exit spends a leg's daily bucket and gives nothing back. On the
  launch USDS leg (daily 12,500, fees 0.1% / 0.1-0.5%) it costs about 53 USDS from an empty leg (about 25 once the reserve
  is above the target), paid to the leg as fees; repeated as the bucket refills it keeps the leg's 1:1 mint shut. Exits
  and the cap are untouched. The keeper alerts on a full bucket.
- **An exit under an issuer freeze can be refused for the vault's rounding** (goal audit 2 SM-M1): under a freeze the exit
  is paid straight from the vault after the P1 trim, so `redeem` now re-reads the reserve after the pull and reverts
  `WouldShort` if the vault's withdraw rounding (up to one share's value) would leave R < minted: the rounding is the
  exiter's, never the leg's. With any fee on the curve the exit's own fee covers it; on a 0-fee curve with no owned value
  left the frozen exit is refused until owned value arrives. Not reachable on day 1 (USDC is idle-only, USDS has no freeze).

#### House feeds and seats
- **Swarm-leaf bounds, restated** (HPL-F1, house-swarmfeed F1; the per-epoch anchor design is kept): "within one cap of a
  value held" is not "within one cap of every value held". Two values a carrying leaf (NHI) holds less than one maxAge
  apart can differ by two caps, (1 - c)^2 down / (1 + c)^2 up (NHI 0.85 -> 0.5667, mat 1.7 -> 2.0, between reads 86,399 s
  apart), and the carry ends at exactly maxAge since the stored value last moved. On every other leaf one attestation, in
  one second, can put the stored value two caps from a value a consumer held (the last of one epoch, the first of the
  next): size every consumer margin on the two-cap figure. Who: the attester key or a wrong majority, each step within its
  per-epoch cap.
- **First-relayer reversal** (house-swarmfeed F2, restated): "a full allowance toward the target per epoch" holds only
  while no adversary relays in that epoch. A relayer landing first (or last) in every epoch with an in-cap value of its
  choice holds an honest reversal to (1 + c)(1 - c) = 0.96x per epoch at c = 20% (0.849 after 4 epochs), for as long as it
  keeps relaying. No on-chain rule meets this and the per-epoch bound against a key at once; the response is the
  operator's relays and, for a suspected attester compromise, `lowerLine(ilk, 0)`.
- **SeatFeed bounds** (HS-2, FR-1): every live accepted median is a recorded one or at most 20% under it, in every order of
  attestations and pokes. The 20% fall bound is rounded UP (goal audit 2 SFJ-2: rounded down, a figure of 4 fell to 3 and 1
  to 0, which unpriced the type): a figure of 4 or less no longer falls by attestation at all (one seat is more than 20% of
  it), so once a type's figure reaches 1-4 its liquidity term stays there until sales rise; the median likewise never falls
  more than 20% to the wei; a live rise counts only once a `poke` records it (the keeper pokes after every relay; with
  nothing recorded the type prices at 0). The figure (distinct seats sold) rises at most 25% (+1) over the accepted figure
  before an attestation time, a ceiling fixed when the time moves, so equal-time replacements cannot ratchet it; the
  median base can rise through equal-time replacements, never past the highest value attested.
- **Seat claim window** (HS-3): for `SALE_CLAIM_WINDOW` (2 days) after a forced sale (`take`, `takeFloor`) the seat's
  arrivals are the borrower's, the buyer's own included. A second forced sale of the same seat inside an open window keeps
  the EARLIEST unexpired record (goal audit 2 SFJ-1: it overwrote it, so the first borrower's pending reward went to the
  first buyer, profitably above about $112 of pending reward). Every arrival reported inside the earliest window is that
  borrower's, the later borrower's own included, and the later borrower's sale opens no window of its own: after the
  earliest window ends, arrivals follow the usual rule (the holder, or the seat's last holder while it is out of the join).
- **A rate source that reverts WITH data on an unknown selector** (goal audit 2 M14-1): a core `RateFeed` answers
  `converged()` by reading its rate source's trait; a source whose fallback reverts with data makes that read revert
  `TraitUnreadable`, so a house quote over such a composite reverts (neither priced nor unpriced). Every day-1 rate source
  (wstETH, sUSDS, Steakhouse, sIMD; read on mainnet) reverts EMPTY on an unknown selector, and the house deploys its own
  RateFeeds. Listing rule (SET_* of a rate source): the source answers `converged()` or reverts with empty data.
- **Remote-leaf clock** (goal audit 2 FG-1): see "Remote clock" under the wave-3 Known issues (restated there).

#### House first loss and governance
- **The first-loss wait is tracked at sleeve level** (goal audit 2 M05-1/2/3; rewrites the wave-7 "In-kind first loss can
  wait" window, under House): see that line.
- **The house has no owed-collateral route** (a review of the goal-2 fixes, FR2-D4): house LedgerSettlement and LedgerBase
  send collateral to the house Treasury directly (liquidation cut, harvest fee, write-off), with no `owedToTreasury`
  fallback as the core has. No day-1 house type can blocklist (sIMD, seats, the edge listing rule). Listing rule: no
  blocklistable or issuer-pausable token is listed as house collateral; one would let its issuer stop house liquidations
  and harvests of its type by blocking the house Treasury.

#### Bridge
- **Re-proposals** (BIA-F2): see "Re-proposals and the Safe's own order" in the structure-pass list.
- **`_setLimit`'s bound across a lower** (corrected comment): the rule L x (1 + 4 days / W) <= B on both sides does NOT bound
  what one breaker window admits across a lower that raises the rate (a shorter window): 63,636 / 7 d -> 1,030 / 1 h gives
  63,636 + 1,030 x 96 = 162,516 > 100,000. No trip follows only because an inbound lower needs a PAUSED path at queue and
  at execute and its reopening lands `REOPEN_GAP` after it (structure-pass list): at least 96 h closed.
- **A receive library's config after its grace** (residual): SET_CONFIG on an old receive library after its grace is not
  an incident path and is not checked against LzPaths.

#### Morpho lender and stocks
- **Unpriced after a multiplier change** (SMF-1, goal audit 2 SO-1): nothing prices until the feed prints a round after
  max(the token's `effectiveAt()`, `syncedAt`, `heldAt`) (`NotYet`). A change that is pending (scheduled, not yet in force)
  is no longer refused by `sync`: `sync` records `heldAt` and the oracle is frozen while `effectiveAt` is still to come, so
  an A -> B -> A correction nobody synced no longer lets B-unit rounds price after the return (it priced at 2x until a 1x
  round). The keeper syncs once per pending change, keyed by `effectiveAt` (every pass
  only while `effectiveAt` is unreadable). An unreadable `effectiveAt` fails closed since wave 8b (L2): the market reads
  frozen. A market waits for the next 0.5% move or the 24 h heartbeat (measured over 5 months: about 3.6 h per SGOV
  dividend). A round the feed prints after `sync` still in the old unit is trusted. A
  late `sync` also discards new-unit rounds printed before it: the keeper syncs promptly.
- **The issuer can keep a stock unpriced** (a review of the goal-2 fixes, FR2-D1): `StockOracle.price` refuses any round at
  or before max(`effectiveAt`, `syncedAt`, `heldAt`), so an issuer that schedules a multiplier change with `effectiveAt` far
  in the future, or repeats same-value `updateMultiplier(m)` calls, keeps that stock unpriced (borrows and liquidations on
  its market wait) for as long as it likes. The Safe cannot override it: `forceRelease` needs a settled multiplier. Same
  trust class as the issuer's pause (the issuer can already freeze its token): accepted, not a stranger's power.
- **SESSION_WAIT** (SOS-1): SESSION_ROUNDS (CRCL, MSTR) binds only in the first 30 minutes of a session; after it the
  SESSION_ROUNDS-off rule applies, so a quiet tape is bounded by the heartbeat.
- **The StockLiquidator float shares the F7 loss** (SL-1, stated; a keeper rule, no contract change): the keeper passes
  `maxRepaid` at most the seized stock's value at min(the feed's latest answer, its reference price) and sends nothing while
  the two differ by more than the market's JUMP or no reference is set. Under F7 (two consecutive wrong rounds within JUMP
  price any level) the float shares the loss up to that gate: a wrong level within JUMP of the reference, or any level
  while the reference is wrong too. Without the keeper rule an operator call at an F7 price pays the F7 price. With no
  configured reference the keeper uses the previous session's last answer, so on a gap day past JUMP the float holds all
  session (Morpho's own liquidators remain).
- **`MorphoLender.refuse(id)`** (GLP-4): the Safe's instant stop freezes a listed row (cap 0) and never reverts; it drops
  nothing queued: the batch is `[timelock.cancelAll(lender), refuse(id)]`.
- **SET_OFFSETS names what it keeps** (GLP-5): the proposal carries `keptOffsets()`, checked at propose and at apply. A
  proposal made while a stored future entry's day falls inside its 48 h timelock can never be executed: queue it again after that day
  (liveness only; DST entries are sparse).
- **Calendar wording** (stock-calendar F2): `MarketCalendar2` NatSpec states the offset rule as built; F1 (`openTime`
  counted an overlap twice) is fixed.

#### Signatures and sizes
- **Signatures bind the transfer epoch** (TA-1): `PermitOperator`, `BorrowFor` and `OpenFor` carry `epochOf[id]` (last
  field; the all-positions grant `id == 0` signs epoch 0). Every off-chain signer (the site, any SDK) reads `epochOf` first.
- **Sizes**: see "Structure pass" (house Ledger 387 B left; not re-measured on this snapshot).

### Known issues after the seventh public audit (wave 7) and the internal review that followed

Current, except where the goal-audit list above changes them: where a line repeats or changes one of the earlier lists
below, this one stands. Lines
from wave 7 cite the claim of the wave-7 objective that carries them (panel, claim).

#### Hub and core brake
- **Reserve low-water mark** (claim 1-C1): (Since the structure pass: per queued operation, from ITS queue; see the structure-pass list.) SET_EXOTIC_CAP and
  RELEASE_RESERVE are judged at apply on the lowest reserve since the first of them was proposed. A spoke's OWN mint parked in the reserve from BEFORE the propose until the apply still lifts
  the exotic ceiling, by at most the spoke's room x `reserveMultiple` (parked after the propose it lifts nothing). The mark is the reserve at the
  propose less EVERY outflow since (a release, a cover), so imdUSD parked inside the applying transaction hides nothing (wave 7);
  an honest inflow after the propose never counts, so a matured apply may revert after a cover (re-propose). The keeper does
  not read `reserveLow`. The mark never rises: see "The hub's low-water mark falls by gross outflow" (goal audit).
- **An exotic spoke's own loss can move a non-exotic loss under the exotic margin** (1-C10): an exotic spoke that pays its own
  fresh mint into the reserve and then reports it as its own loss makes the reserve cover a non-exotic row's loss first (the
  reserve order) and leaves an exotic loss the core's exotic margin forgives: the core brake reads up to min(exoticMargin, the
  spoke's room + its reserve-covered loss) less, for good (`restore` mints the covered part back into the reserve with no
  room). This is inside the spoke trust model; our spokes never do it. Once the Safe FREEZES the row, `restore` mints nothing
  back (only its bad returns to outstanding) and the bound is 0: a frozen row clears covered loss by `repayReserve` or
  RELEASE_COVERED.
- **Brake and fee base** (1-C4, 1-C5; REPLACES the wave-6 line "a repay and re-borrow raises other redeemers' fees for up to
  2 h"): `feeBase()` = min(circulating(), the lowest supply standing at the start of a minting or burning transaction in the
  current or previous hour bucket). Supply added in the bucket (a refill of a fall too) counts only after it stood across a
  bucket edge; a fall counts from the next transaction (inside the burning transaction the base is still the supply at its
  start); a burn and re-mint inside one transaction leaves no trace. A round trip split over TWO transactions (one block)
  lowers the brake's and the Redeemer's base for 1-2 h; its cost is one upfront fee (7 days at the type's average rate; a
  repay is free) or the stable module's exit and mint fees, and GAS ONLY through three fee-free routes: the Migrator (`toV1`
  then `toV2`, up to its outstanding), a bridge path whose fee is 0 (send then claim, up to the path's limits; pinned on the
  real ImdBridge + ImdUSD: the fall equals the round trip and a send above the path's outbound room is refused,
  AuditW7JudgeBridgeFeeBase.t.sol) and the Morpho lender's allocator (goal audit BFB-1, below). With no genesis mint (seed
  0) the chain's first mint or burn ever stores no record: for the first 1-2 h of each chain's launch (Base and Robinhood
  Chain: from the first bridge claim) `feeBase()` equals `circulating()`, so a fresh mint counts at once. A later supply of
  0 IS a record (goal audit BFB-2, fixed in this snapshot; it used to reopen the launch window every time).
- **Savings uptake** (1-READERS): the savers' share of interest divides by `circulating()` (the supply at the transaction's
  start), not `feeBase()`: a burn one transaction earlier raises that share for the next accrual, capped by the savings share.
- **UNFREEZE after a reserve-paid loss** (1-C3): refused at propose while `covered != 0`: repayReserve or RELEASE_COVERED
  first (48 h + 48 h).
- **Standing bid gas** (1-C9, carried): `BidGasShort` (gasleft < g/32) is not a structural guarantee; liquidation's property
  holds while the caller path costs more than the 4.6-9% a starved self-call leaves.

#### Stable module
- **The issuer's pause is not the vault's refusal** (wave-7 judge L3, fixed in this snapshot): a failed pull first probes the
  stable with a 0-amount transfer to the module itself; if the STABLE refuses (an issuer pause, the module frozen under a flag
  the leg does not read as 1) the call reverts `VaultStuck` and nothing is written. A listed stable must accept that probe
  while not paused (USDC, USDS, USDG do).
- **rebalance guards the vault, not only the leg** (wave-7 judge M1, P4; fixed in this snapshot): it never deposits into a
  vault that holds part of the reserve and releases nothing now, or that reads more than 1 ppm under what was put in
  (`booked`), even while the leg's owned value keeps R >= minted. The withdraw branch stays open; a short vault is not halted
  by this (the Safe lowers the share, or abandons it). Completed in the goal-audit snapshot (SDC-1): the vault is also read
  AFTER the deposit, with nothing booked too, and must release the deposit now (1 ppm), else `Impaired`.
- **The harvest clock** (wave-7 judge L7, L8; fixed in this snapshot): a harvest moves the clock only on a read above
  `booked` (a one-block dip no longer throws the elapsed allowance away); SET_YIELD's apply harvests at the rate in force and
  restarts the clock (a raised `maxYieldBps` is never retroactive; at a dip that stretch is not recognised, safe side).
- **Adapter views are read raw** (wave-7 judge info, P8; fixed in this snapshot): an answer under 32 bytes (or an adapter
  without code) reads unreadable (the vault counts 0), never a revert of every exit.
- **VIEW_GAS 1,000,000** (2-C6): each adapter view read by the module gets 1M gas; a view that needs more reads unreadable
  (the keeper reads it the same way).
- **Restore on a halted leg** (2-C4): poke restores the row's loss from a leg's owned value while halted (by design), also
  another leg's loss, capped at the leg's cap room.
- **Seed 0 and the launch peg rule** (2-C12): every leg opens empty; the rule (borrowed <= 2.3 x module stables + 50,000; the launch
  `borrowedCaps` of EthConfig.get / RobinhoodConfig.launch / BaseConfig.launch total 50,000) is a Safe cap procedure and a
  keeper alert, no contract, and the keeper counts the module's hub outstanding (the sum of the legs' `minted`) as its
  stables. That figure is not the stables an exit can be paid from: it reads HIGH by a vault fall not yet poked, a vault the
  module cannot read (poke skips the report; only `abandonVault` settles it), an issuer freeze, and the vault part not
  releasable now; LOW by the module's owned value and by mints served from held imdUSD. A deposit parked over the Safe's cap
  raise and redeemed after moves it both ways for the mint + exit fee (<= 0.1% + 0.5% at the launch curve). The stables
  actually held are the legs' idle + min(booked, vault) (a frozen idle as 0), as `SafeBatch.liquidReserve` reads them.
- **Removed views** (2-C9): `liquid(stable)`, `reserve(stable)`, `settleLoss()` and the `Empty` error are gone (size): read
  them off chain as `_snap` does (formula in IStableModule); `poke(stable)` settles. `maxMint(stable)` left too (size: formula in IStableModule).
- **The launch peg rule's module stables** (wave-7 judge info C12): the keeper now counts, per leg, min(minted, liquid) (idle
  unless frozen, plus what the vault releases), not hub outstanding, where it knows the module; the Safe judges a cap raise on
  the LOWEST such value seen from propose to apply (a deposit parked over its read buys room for ~0.27% and leaves after).

#### Fixed loans
- **Every applied change closes NEW loans until a fresh affirm** (3-C3): `affirm(configHash())` binds lend price, terms and
  limits; affirm the hash read after the Safe's execute. A signed FL
  file stays executable by anyone holding the signatures while its Safe nonce is unused: void it by a transaction at its nonce.
  A signed affirm is executable by anyone too: a borrower who must not get numbers she was not quoted uses
  `open(shares, minOut, configHash())` / `extend(id, maxPay, extendHash())` (revert `ConfigChanged`); the two-argument forms
  take whatever is in force.
- **Extensions go on while an affirm is pending** (3-C12): an applied change never closes `extend`. Until the last affirm +
  its affirmEvery, an extension runs on the more conservative of the last affirmed numbers and the current ones
  (`extendTerms()`): the lower lend price, the higher fee and minimum debt, the lower maxExtensions, and the affirmed term,
  grace and sale curve (so the extension window moves only at an affirm). An apply in front of an extension can make it cost
  more (within the caller's maxPay) or refuse it for the numbers it brings, as the affirm would; `pause` stops extensions.
  The minimum is judged against each set WHOLE (refused only if the last affirmed numbers or the numbers in force refuse it);
  the loan keeps the higher minimum, never above its own debt.
- **FL file** (3-C4; changed by the structure pass): two transactions `[lowerLendPrice(p), affirm(configHash)]`
  (`lowerAndAffirm` is removed). Built before the Safe executes a queued SET_TERMS / SET_LIMITS and sent after it, the
  file reverts whole, the lower included: the Safe orders its own executes first.
- **One more extension after a widened term** (3-C5): after the Safe affirms a widened term, a loan already in the new window
  may extend once more (affirmed price, fee paid), in the SAME transaction if the borrower executes the Safe's signed affirm
  between her two extends: bounded as one extension under the new term (time left at most the new term + its window), and
  only from a term under 3 days.
- **Partial repayment is the borrower's** (3-C2): anyone still repays in full.
- Docs-only (wave-6 judge infos): a 1-share take in front reverts a partial take sized to the 10% rest (take-all always runs);
  the lot price is within 3.3e-26 of the formula plus 1 wei.

#### House
- **In-kind first loss can wait** (3-C7; REPLACES "an in-kind token that cannot be priced is skipped" where it concerns a
  PRICED token): a held token whose type is priced but which the oracle refuses (one leg above: a pushed proof or a genuine
  rally past skew) makes the loss report wait (`FirstLossOwed`) for hours to days: edge-sleeve withdrawals locked, the house
  brake on; one such token blocks in-kind payment from every other held token; a stranger can re-push a proof to prolong it at
  the manipulation cost each time. While it waits, edge-sleeve withdrawals, conversions and the standing bid on that token
  wait too. That is not all: the booked loss (`totalBadDebt`) also brakes every house borrow and charged rate change and
  freezes the house Treasury's imdUSD exits (`retireReserve`, `payNote`, the payout) until it is paid, and the owed amount
  cuts every edge type's bid room and capacity (the wait is tracked at SLEEVE level since goal audit 2, M05-1/2/3: it opens when
  `owedBadDebt()` rises from 0 and closes when it returns to 0, whoever moves it: a report, anyone's cover, a write-off, a
  liquidation, a listing change; `Backstop.noteOwed()` is the one writer, permissionless and idempotent, and the house
  Ledger and the sleeve call it after every such change. Waits that begin less than 2 days after the last one ended form
  one chain kept from its earliest start; a zero-length wait (a liquidation's own report) is dropped. A request a chain
  held, matured inside it, stays claimable for 2 days after the chain ends; one that matured after it keeps its own window.
  Before, one global pair of timestamps written only inside `reportLoss` let a second wait, a cover by anyone or a second
  edge type expire requests that a wait had held). The
  liquidation itself always settles. A composite price leg too large to compute (a pool pushed to its bound) reads as no value,
  never a revert, so the first loss is paid or waits, never skipped. In kind is paid only up to what a cover collects (the
  house's hub outstanding): bad debt above it is booked interest the report cancels.
- **Unpriced or unsendable in-kind tokens** (3-C9; changed by the goal audit, HEFL-2): a held token with NO price now makes
  the report wait too, unless it is retired or dust at its last good price (a refused but priced one: at the live price too, wave 8b L5); an unsendable one is skipped, that part never
  owed again.
- **sIMD's one-block hold travels** (wave-6 judge J2): every recipient of a payout from the house Join in a block in which the
  Join received sIMD (a 1-wei `addFor`) cannot redeem sIMD in that block; liquidate with inventory, redeem next block.
- **Deployer one-shot power** (3-C10): house `Treasury.wireNotes` is refused once the Ledger is wired (the house deploy stage
  refuses a peg quote: no fee notes in the house); between `new Treasury`
  and `wire(ledger)` the launch's prefix check (notes() is a plain getter) is the only catch. `Backstop.addIlk` /
  `disableIlk` and `PricerOracle.setIlk` are the deployer's until `seal`; SwarmFeed's first-value deployer gate is inert on
  Ethereum and on Robinhood Chain (its clock chain is the attestation chain; the house deploys on Ethereum only).
- **Edge sleeve listing rule** (3-C11): only tokens whose transfer calls nobody (day 1: sIMD).

#### Bridge
- **A raise is a temporary cut** (5-C1): a raised limit restarts its window full (no room until it refills at the new rate),
  applied at a moment anyone picks; outbound sends wait the same way. A raised instant cap (also a path's first settings)
  restarts the instant allowance empty.
- **"Empty" and "full" mean opposite things for the two meters** (5-C1, 5-C2): a Limit that restarts FULL has no room
  (`inFlight = limit`), and a path's first Limit has all room (`inFlight` 0); the instant allowance that restarts EMPTY has no
  room either (`used = cap`). In both cases "restarts" means nothing passes until it refills at the rate in force.
- **A matured delay shortening applies to claims already queued, at the moment anyone applies it** (5-C14): `claim` reads the
  path's delay D at claim time. A SET_DELAY that shortens D, once past its 48 h timelock, waits up to 14 days for any applier;
  when it lands, every claim queued within the old D becomes claimable at queuedAt + the new D, at once if that is past. So the
  Safe's window to stop a forged queued claim is the new D from the shortening's ETA, not D at queue time, and a queued claim's
  `Queued.claimableAt` shows the old time. The Safe's `tighten` refuses the pending shortening (version), and the Safe applies
  a matured shortening itself or cancels it (the operator runbook). FIXED IN THIS SNAPSHOT (wave-7 judge, bounded at L x (1 + D_old / W)
  = 56,250 per path, 112,500 into Ethereum, vs rule A's 15,000): a SET_DELAY that shortens D is accepted ONLY ON A PAUSED PATH,
  at propose and at apply (`PathOpen`), reopened by UNPAUSE or BATCH[SET_DELAY, UNPAUSE], so every claim it shortens was in
  front of the Safe for 48 h or more. Restoring D after a `tighten` lengthened it needs the pause too. Not covered by this
  check: a lifted or later cutoff (the operator runbook: cancel the forged claims under it first, then apply at ETA).
- **The no-action bound is tighter than 4C + B at the launch values** (5-C9, specialists' answer): the breaker counts only what
  passed the inbound limiter, so with no Safe action for 72 h a path passes at most L x (1 + 72 h / W) = 87,500 at 50,000 per
  4 days (175,000 into Ethereum), instant mints included; 4C + B binds only once L is raised against B.
- **DelaySet carries the pre-floor values** (5-C6): read `instantIn` / `breakers` (x 1e12) for what landed.
- **Void sweep timing** (5-C8, carried): the reopening file checks the sweep when written; UNPAUSE (and BATCH[RESET_BREAKER, UNPAUSE]) lands when the Safe executes it (eta to eta + 7 days, and `REOPEN_GAP` after the last path change), so a packet verified after the sweep runs at that moment (queued: the Safe has D from the reopening).
- **Glamsterdam** (5-C10): at the published repricing lzReceive needs ~653k gas: raise LZ_RECEIVE_GAS by SET_PATH first.
- **A forged stream at launch has no module stables behind it** (5-C13): every chain opens with an empty stable module and the bridge's launch rule is judged against the chain line
  only, so a forged stream caught within the 12 h delay can still mint up to 30,000 imdUSD into Ethereum (15,000 per spoke path)
  with no module stables behind it; the toll wall and redemption hold the price near $0.99 (accepted).
- **A lifted cutoff is a loosening too** (5-C14): a SET_DELAY that lifts the bulk-cancel cutoff (or moves it later), once executed by the Safe (eta to eta + 7 days), frees every claim queued under the cutoff and already
  matured under D can be claimed in that block (no window at all). The Safe executes it only after re-checking the queue, or cancels it.

#### Morpho lender and stock oracle (design S; replaces the wave-7 median-close lines above, which describe code no longer here)
- **Unpriced = frozen market.** Every failure reverts, never 0: Morpho refuses borrow, liquidate and withdrawCollateral with
  debt; repay, supply, supplyCollateral and a debt-free withdrawCollateral never read the oracle. Falls during unpriced time
  are not liquidated until a price returns.
- **The rule** (`StockOracle.price()`, NatSpec "THE RULE"): the price is min(latest answer, the round before it in the same
  proxy phase) x SCALE, only in a REGULAR session (09:30-16:00 New York, 13:00 on an early close), only while the two rounds
  differ by at most JUMP (5%; SGOV 2%), with both answers inside [MIN_ANSWER, MAX_ANSWER]; with SESSION_ROUNDS (CRCL, MSTR)
  both rounds must be of this session. Nothing prices off session: the off-market-hours pricing of earlier snapshots is gone.
- **F1, one wrong low round**: within JUMP of the round before it, it prices until the round AFTER the corrective one (min
  keeps it through the corrective round); that round needs another 0.5% move or the 24 h heartbeat, so on SPY, AAPL and SGOV a
  single wrong low can price for up to about a trading day. One further than JUMP is refused itself but can still price as
  the previous round once the next round lands within JUMP of it (100, 94 wrong, 98 -> 94). The price is never below the
  adjacent honest round x (1 - JUMP): a borrower within JUMP of the line can be liquidated wrongly. The lender loses nothing
  on a borrower HEALTHY at the honest round, because the config rule LLTV x LIF / (1 - JUMP) < 1 holds per market
  (`StocksConfigRules`, and MorphoLender's APPROVE). It does lose on a borrower already past LLTV but still solvent at the
  honest round (after any unpriced spell: a gap, a Jump wait, a Pulse grace): one wrong low within JUMP lets a liquidator
  seize all his collateral for less than his debt, and Morpho books the rest as the lender's bad debt, reported to the hub
  (measured at LLTV 62.5%: LTV 0.86 at the honest round, one low at 0.95 of it: 122 imdUSD of bad debt on 7,267 of
  collateral; at most about JUMP / LIF of such positions' collateral, within the market's cap).
- **F2**: never above the latest answer or the round before it; raising the price needs two consecutive wrong rounds within
  JUMP of each other.
- **F3**: with SESSION_ROUNDS off, a LOWER pre-market print within JUMP of the round before it can set the opening price.
- **F4, gaps**: a gap waits for the open. A real move past JUMP printed in one round is unpriced until the feed prints a round
  within JUMP of it: on a flat tape after the move, liquidations wait up to the 24 h heartbeat of open-market time (with
  SESSION_ROUNDS too: after SESSION_WAIT the SESSION_ROUNDS-off rule applies, goal audit SOS-1).
- **F5**: a dead feed (more than 49 h of open-market time), a proxy phase change (its first round), any issuer action or an
  answer outside [MIN_ANSWER, MAX_ANSWER] is unpriced.
- **F6**: at a fast open the price is the lower of the last two rounds: up to one round under the market.
- **F7, no bound against an older level**: two consecutive rounds within JUMP of each other price ANY level from MIN_ANSWER to
  MAX_ANSWER (a downward scale change, a persistent wrong low; the feeds changed scale once inside a phase, upward). MIN_ANSWER
  (immutable per oracle, a tenth of the level at deploy: PLACEHOLDER) is the floor: a fall below it, a real 90% fall included,
  fails closed as a dead feed. Between MIN_ANSWER and a wrong low, borrowers are liquidated and the lender can book its
  supply as bad debt, bounded by the market's cap and the lender's hub row; the keeper's reference-price page is the control.
- **F8, the sequencer grace**: each 4663 oracle reads the chain's Pulse; nothing prices while it reads a grace (a pending
  silence included, so a view fails closed before anyone pokes). Base deploys no stock market.
- **Multiplier step** (split or dividend): frozen from the block a change is scheduled until `sync` records it; a step of at
  most SMALL_STEP (1%) against the step base is released by `sync`; a larger one stays frozen until the Safe's 48 h
  forceRelease (bound to that freeze, and naming it since wave 8b L1). Quick small steps add up against the base (measured
  to each change's `effectiveAt` since wave 8b L4). After any change, recorded or pending,
  nothing prices until the feed prints a round after max(`effectiveAt`, `syncedAt`, `heldAt`) (`NotYet`, SMF-1 / goal audit
  2 SO-1). The step against the base is the exact ratio rounded up (goal audit 2 SO-3), saturating only when the ratio
  itself is out of range.
- **Calendar**: seeded to 2028, then fails open. `closeDay` (the Safe, instant) closes a weekday from today to 3 days ahead
  only while its regular session has NOT STARTED (refused at and after the open); a closed day unprices every stock market at
  once, so repeated `closeDay` before each open holds borrows and liquidations off (an accepted Safe power). It drops a
  pending SET_DAYS that would re-open the day.
- **Issuer**: pause / blocklist / oraclePaused: unpriced; an adminBurn of Morpho's balance is invisible to Morpho (the last
  withdrawer pays), bounded by the caps.
- **Lender**: 24 market rows for life; dead supply / borrow checked at propose only; a third party's bad debt is reported at
  the next settle; `assets()` counts claims only (a donation is stuck and counts for nothing); `cancel()` reverts
  SeveralPending while two kinds are pending: incident batches use `cancel(kind)`. APPROVE admits only a StockOracle of
  VERSION 2 whose `governor()` is the lender's governor, whose `calendar()` is the lender's `calendar` and whose JUMP keeps
  LLTV x LIF / (1 - JUMP) < 1, and whose `pulse()` is the lender's immutable `pulse` (goal audit 2 SO-2: a constructor
  argument, the chain's Pulse on 4663, zero on Base, nonzero exactly with a calendar), at propose and at apply.
- **StockLiquidator**: operator IMMUTABLE = the stocks keeper's liquidation key (PLACEHOLDER: an address nobody holds until
  set). Morpho's own `liquidate` and the lender's `settle` are anyone's. Only `seizedAssets` mode (`SharesMode`), as a maximum
  (the seize is what the position still holds, the allowance cut in proportion; capped by collateral, not by debt: wave 8b L3); `SettleGasShort` on a starved settle.
  `liquidate` runs only on a market the lender approved (`NotOurMarket`) and `take` hands out only an approved market's
  collateral token, never imdUSD (`NotCollateral`): the float leaves only by the Safe's `recover`, to the Treasury. A stolen
  operator key can still turn the float into seized stock by liquidating positions that are really liquidatable on our
  markets and take that stock: the float is kept at most a third of the largest market cap (operator rule). Under F7 the
  float shares the loss up to the keeper's reference gate (goal audit SL-1, in the goal-audit list).

#### Core, hub and stable module (the internal review after wave 7)
- **A collateral issuer blocklisting the Treasury** (REPLACES "If Circle blacklists the Treasury, liquidations of USDC types
  with a non-zero Treasury cut revert"): liquidations, redemptions and yield harvests of that type still settle (cbBTC on
  Ethereum and Base can blocklist). The Treasury's share stays in the type's Join as `Ledger.owedToTreasury(join)` (each Join
  holds its positions' collateral plus that); anyone pushes all of it to the Treasury once the token allows it
  (`Ledger.payOwed`), or the Safe pays it elsewhere by the Treasury's 48 h payout with the Join as the asset. A call that
  starves the Treasury transfer of gas also lands the share there (nothing lost). `treasury` stays immutable. The house keeps
  the old direct transfers (its day-1 collateral is sIMD, our own vault share).
- **The core brake depends on which spoke reported first** (stated, over-brakes only): an exotic report finds no non-exotic
  bad debt yet, so the reserve pays the exotic row; a non-exotic loss reported after finds the reserve empty and brakes the
  core in full. The other order reads the exotic loss inside the margin. Fail-safe (more braking, never less).
- **Exotic margin (`Parameters.exoticMargin`, PLACEHOLDER)**: Ethereum 1,000 (10% of its exotic rows in force: house 5,000,
  fixed loans 3,000, Migrator 2,000); Robinhood Chain 3,000 (60% of its 5,000 lender row; 10% would be 500: left for the caps
  round); Base 0. The Migrator is an exotic row: a v1 depeg it reports is read inside the margin.
- **Core `Treasury.wireNotes`** has no "refused once the Ledger is wired" guard (the core wires the Ledger before the notes);
  every day-1 launch config sets the notes at genesis, so the slot is spent. A config without notes would leave the deployer
  an untimelocked `payNote` of the Treasury's balance.
- **The hub's instant acts drop the undo**: `freeze(i)` and `markLoss(i)` also drop a pending RELEASE_COVERED of the row.
- **The stable module reads no Pulse (sequencer gap, stated, not built)**: "fresh" is the answer's `updatedAt`, which on an
  L2 is when it landed; after a Base or Robinhood Chain sequencer halt, a pre-halt answer (or one observed during the halt that
  lands dated after it) still reads fresh, so a depeg of the leg's stable during the halt can be minted against at $1 until
  the feed prints.
- **The stable module's views after a yield cut**: `quoteRedeem` / `maxRedeem` price a leg whose share is 0 as `redeem` does
  (the vault counts only for an exit idle covers); under an issuer freeze the vault counts (`redeem` pays from it).
- **A one-block dip of a listed vault** (latent): anyone's `poke` at such a dip books a hub loss and halts the leg for 48 h or
  more; the value comes back at the next poke's restore, the halt does not. sUSDS (the only day-1 vault) cannot dip; a vault
  whose `previewRedeem` can fall without a real loss is not listed (governance rule).
- **Sizes under solc** (REPLACED by the goal-audit list's sizes): ImdBridge then 8 B under EIP-170, StableModule 391 B.
- **Still open as recorded earlier**: a liquidation's pay against mainnet gas at the smallest positions; lifetime row slots
  (16 hub rows, 24 lender markets); `assets()` of the stable module reads an unreadable vault as 0.
- **Redemption in front of a Chainlink update** (core redemption): redemption pays at the Chainlink price, so a redeemer in
  front of a feed update gains the step less the 0.5% fee floor and the sale cost. Measured on mainnet (Alchemy archive,
  Ethereum block 26552986): the largest steps over the 30 days to 2026-12-03 were 2.15% ETH, 2.20% wstETH, 2.76% cbBTC and
  2.47% WBTC (61-166 steps past 0.6% per type), and at most 0.68% in the 2026-10-16..19 depeg window. The redeemed
  (lowest-rate) borrowers pay it; one actor's take is bounded by the base-rate rise each redemption adds. Worse than this
  (for example a larger take per volatile day than the base rate allows, or a route that avoids the fee) is a finding.

### Known issues added after the sixth public audit (wave 6)

Each line cites the claim of the wave-7 objective that carries it (panel, claim). Where a line replaces one of the
wave-6 list below, it says so; the rest of that list stands.

Hub and core brake (panel 1):

- **Reserve low-water mark** (1, C1). `SET_EXOTIC_CAP` and `RELEASE_RESERVE` are judged at apply on the lowest reserve
  since the first of them was proposed. A spoke's OWN mint parked in the reserve from BEFORE the propose until the apply
  still lifts the exotic ceiling, bounded by the spoke's room (parked after the propose it lifts nothing). The keeper does
  not read `reserveLow`: a matured apply may revert after a reserve dip (re-propose).
- **An exotic spoke's own loss can move a non-exotic loss under the exotic margin** (1, C10). An exotic spoke that pays
  its own fresh mint into the reserve and then reports it as its own loss makes the reserve cover a non-exotic row's loss
  first (the reserve order) and leaves an exotic loss the core's exotic margin forgives: the core brake reads up to
  min(exoticMargin, the spoke's room) less, for good. This is inside the spoke trust model (a spoke can always leave up to
  its room unbacked); our spokes never do it.
- **Brake and fee base** (1, C4 and C5; REPLACES the wave-3 line "a repay and re-borrow raises other redeemers' fees for
  up to 2 hours"). `feeBase()` = min(`circulating()`, the lowest supply standing at the start of a minting or burning
  transaction in the current or previous hour bucket). Supply added in the bucket (a refill of a fall too) counts only
  after it stood across a bucket edge; a fall counts from the next transaction (inside the burning transaction the base
  is still the supply at its start); a burn and re-mint inside one transaction leaves no trace. A round trip split over
  TWO transactions (one block) lowers the brake's and the Redeemer's base for 1-2 h; its cost is one upfront fee (7 days
  at the type's average rate; a repay is free) or the stable module's exit and mint fees. A record of 0 reads as no
  record: with no genesis mint (seed 0), for the first 1-2 h of each chain's launch (Base and Robinhood Chain: from the
  first bridge claim) `feeBase()` equals `circulating()`, so a fresh mint counts at once.
- **Savings uptake** (1, READERS). The savers' share of interest divides by `circulating()` (the supply at the
  transaction's start), not `feeBase()`: a burn one transaction earlier raises that share for the next accrual, capped by
  the savings share.
- **UNFREEZE after a reserve-paid loss** (1, C3). Refused at propose while `covered != 0`: `repayReserve` or
  `RELEASE_COVERED` first (48 h + 48 h).
- **Standing bid gas** (1, C9, carried). `BidGasShort` (gasleft < g/32) is not a structural guarantee; liquidation's
  property holds while the caller path costs more than the 4.6-9% a starved self-call leaves.

Stable module (panel 2, drafted):

- **A refused exit returns 0** (2, C3). After a vault refusal that idle cannot serve as asked, `redeem` returns 0 with
  nothing moved (no imdUSD taken, no stable sent) so the halt stands. Integrators must read `out == 0` as "not executed".
- **PULL_GAS 5,000,000** (2, C2). A failed vault pull with less gas left reverts `PullGas` (resend with more gas); an exit
  that meets a REAL refusal needs a gas limit above 5M for its 0-return. A vault that burns all gas in `withdraw` and its
  views can only leave by `abandonVault`. `SET_YIELD` lists only adapters whose honest withdraw is measured under ~4.9M
  gas and views under 1M (a governance rule, not on chain).
- **VIEW_GAS 1,000,000** (2, C6). Each adapter view read by the module gets 1M gas; a view that needs more reads
  unreadable (the keeper reads it the same way).
- **The frozen exit path** (2, C1). A pull refused during an issuer freeze reverts `VaultStuck` and its halt rolls back
  (minting is closed by the freeze; the next poke sees the vault as it is).
- **Restore on a halted leg** (2, C4). `poke` restores the row's loss from a leg's owned value while halted (by design),
  also another leg's loss, capped at the leg's cap room.
- **Removed views** (2, C9). `liquid(stable)`, `reserve(stable)`, `settleLoss()` and the `Empty` error are gone (size):
  read them off chain as `_snap` does (formula in `IStableModule`); `poke(stable)` settles.

Fixed loans (panel 3):

- **Every applied change closes NEW loans until a fresh affirm** (3, C3). `affirm(configHash())` binds lend price, terms
  and limits; affirm the hash read after the Safe's execute. A
  signed FL file stays executable by anyone holding the signatures while its Safe nonce is unused: void it by a
  transaction at its nonce.
- **Extensions go on while an affirm is pending** (3, C12). An applied change never closes `extend`. Until the last
  affirm + its affirmEvery, an extension runs on the more conservative of the last affirmed numbers and the current ones
  (`extendTerms()`): the lower lend price, the higher fee and minimum debt, the lower maxExtensions, and the affirmed
  term, grace and sale curve (so the extension window moves only at an affirm). An apply in front of an extension can
  make it cost more (within the caller's maxPay) or refuse it for the numbers it brings, as the affirm would; `pause`
  stops extensions.
- **A second matured change can undo an affirm once** (3, C12). With two matured proposals pending, an affirm built for
  the numbers after one of them is reverted (`ConfigChanged`) by a stranger applying the other in front, or new loans
  close again when it is applied after; at most once per pending proposal (one per kind). Apply every matured change,
  then affirm. New loans only: extensions are not affected.
- **FL file gate** (3, C4). The FL file is not built while a `SET_TERMS` or `SET_LIMITS` is pending (matured or not).
- **One more extension after a widened term** (3, C5). After the Safe affirms a widened term, a loan already in the new
  window may extend once more (later block, affirmed price, fee paid).
- **Partial repayment is the borrower's** (3, C2). Anyone still repays in full.
- Wave-6 infos, documented only: a 1-share take in front reverts a partial take sized to the 10% rest (take-all always
  runs); the lot price is within 3.3e-26 of the formula plus 1 wei.

House (panel 3):

- **In-kind first loss can wait** (3, C7; REPLACES the wave-6 line "a token that cannot be priced or sent is skipped"
  where it concerns a PRICED token). A held token whose type is priced but which the oracle refuses (one leg above: a
  pushed proof or a genuine rally past skew) makes the loss report wait (`FirstLossOwed`) for hours to days: edge-sleeve
  withdrawals locked, the house brake on; one such token blocks in-kind payment from every other held token; a stranger
  can re-push a proof to prolong it at the manipulation cost each time. While it waits, edge-sleeve withdrawals,
  conversions and the standing bid on that token wait too; a booked edge loss also brakes house borrowing and freezes the
  house Treasury's imdUSD exits (see the house line in "Known issues after the goal audit"). The liquidation itself always
  settles.
- **Unpriced or unsendable in-kind tokens** (3, C9, kept from wave 6). Skipped; that part is never owed again.
- **sIMD's one-block hold travels.** Every recipient of a payout from the house `Join` in a block in which the Join
  received sIMD (a 1-wei `addFor`) cannot redeem sIMD in that block; liquidate with inventory, redeem next block.
- **Deployer one-shot power** (3, C10). The house `Treasury.wireNotes` is refused once the Ledger is wired; between
  `new Treasury` and `wire(ledger)` the launch's prefix check (`notes()` is a plain getter) is the only catch.
  `Backstop.addIlk` / `disableIlk` and `PricerOracle.setIlk` are the deployer's until `seal`; SwarmFeed's first-value
  deployer gate is inert on Ethereum (its clock chain is the attestation chain).
- **Edge sleeve listing rule** (3, C11). Only tokens whose transfer calls nobody (day 1: sIMD).

Bridge (panel 5, drafted):

- **A raise is a temporary cut** (5, C1). A raised limit restarts its window full (no room until it refills at the new
  rate), applied at a moment anyone picks; outbound sends wait the same way. A raised instant cap (also a path's first
  settings) restarts the instant allowance empty.
- **DROP on a never-held nonce** (5, C3). Accepted (so a stranger's `lzReceive` cannot revert the Safe's incident batch);
  that nonce can never be held after, and a later message there runs as a claim. A DROP over a DROP closes the nonce
  until a RELEASE names the honest payload (5, C4).
- **DelaySet carries the pre-floor values** (5, C6). Read `instantIn` / `breakers` (x 1e12) for what landed.
- **Void sweep timing** (5, C8, carried). The reopening file checks the sweep when written, not when `UNPAUSE` applies
  48 h later.
- **Glamsterdam** (5, C10). At the published repricing `lzReceive` needs ~653k gas: raise `LZ_RECEIVE_GAS` by `SET_PATH`
  first.
- **A forged stream at launch has no module stables behind it** (to be carried as a claim of panel 5). Every chain opens
  with an empty stable module and the bridge's launch rule is judged against the chain line only, so a forged stream
  caught within the 12 h delay can still mint up to 30,000 imdUSD into Ethereum (15,000 per spoke path) with no module
  stables behind it; the toll wall and redemption hold the price near $0.99 (accepted).

Morpho lender and stock oracle (panel 4; first audited in wave 7):

- **Unpriced = frozen market.** Every failure reverts, never 0: Morpho refuses borrow, liquidate and
  `withdrawCollateral` with debt; repay, `supplyCollateral` and lender exits work. Falls during unpriced time are not
  liquidated: DOWN is sized wider than the fall each LLTV absorbs (`StocksConfigRules` R1).
- **Median close.** C = the median of the answers held at 7 instants 5 min apart over the last 30 min before the regular
  close (12:30-13:00 on an early close). One wrong round (up to 3 instants) cannot set it. Trade-off: a move printed in
  the last 15 min does not set C: a late rally is priced up to 3.3% under until the next open (SPCX replay), a late
  fall is lent against up to 0.6-1.8% over for up to HOLD.
- **Monday gap (measured).** Past DOWN overnight: 24-hour markets price again at the gap day's close (Sunday 20:00 ->
  Monday 16:00 = 20 h; 13:00 on an early close); regular-hours markets 5 min after the next open's first in-session
  round (open + 5 min with a print at 09:30, as measured: 24 h 5 min; up to 96 h before a holiday). Gap after the close
  (earnings): 24 h / 41.5 h. Gap printed inside the last 15 min: not C: 24 h 10 min / 41 h 45 min. CRCL / MSTR (SOFT
  35%, DOWN 60%): a -40% gap prices at Monday 09:35. `checkpoint` cannot end a gap; each `closeDay` of the gap day adds
  a trading day.
- **Soft line (CRCL, MSTR, SGOV).** Below C x (1 - SOFT) a drop prices only once held at 3 of 5 instants 75 s apart
  (from 150 s), at max(their median, the latest answer); one glitch round never prices. In a fall faster than the
  incentive covers (CRCL / MSTR over 13% in 150 s, SGOV over 4.2%) the price can sit above latest x LIF: liquidating at
  the oracle price then pays above market, so our backstop skips and alerts and outside liquidators wait
  (`StocksConfigRules` R4).
- **Rises count once held.** In session above the soft line the price is min(latest, the median of the 5 held samples,
  C x (1 + UP)): a real rise prices about 150 s late (replay: at most 2.8% under the latest, CRCL mid-session); one wrong
  high round never prices. Residual: in a real fall a wrong high round standing at the 2 newest instants prices the
  window's high (the answer of up to 300 s ago) for under 150 s. Every in-session price reads the last 5 min of rounds: a
  garbage round, a phase change or more than 128 rounds there leaves the market unpriced (fail closed) for up to 5 min.
- **Open.** Once a round prints at or after 09:30, no price (`OpenGrace`) until in-session rounds hold all 5 sample
  instants (that round + 300 s): a round printed before the open never sets the in-session price. Before the first
  in-session round the standing answer prices from 09:35, as before (quiet feeds: SGOV prints in session on almost no
  day; SPY's first in-session round comes a median 53 min after the open, then 300 s unpriced). Replay (2026-06-22 to
  2026-11-20): first priced after the open at a median 5 min 33 s to 5 min 54 s on the busy feeds, at most 9 min 57 s;
  a 300 s unpriced stretch later in the morning at the first in-session round on 76 (SPY), 85 (USO), 43 (AAPL) of 109
  days. Residual: a feed that does not print on a large open move prices its standing pre-open answer from 09:35 until
  it does (only Chainlink controls that, as for a dead feed).
- **Recovery across the soft line (CRCL, MSTR, SGOV).** After a drop held under the soft line, an answer back above it
  while the held median is still under it reverts `RiseNotHeld` until the recovery holds at 3 of 5 instants (150 s): up
  to 150 s unpriced per recovery (longer while it flickers across the line), never priced at the stale crash level. A
  wrong high round during a held crash is unpriced while it stands, so a real crash's liquidations wait as long (under
  150 s; held at 3 of 5 instants it is priced as a real move; only Chainlink controls it). Flicker: rounds that cross the
  soft line back and forth on purpose can keep a market priced only about 1/3 of the time, in priced windows of a few
  seconds (no unpriced stretch reaches 150 s); liquidators acting block by block still get in, our keeper polls every
  60 s.
- **Off-session lag.** Inside HOLD after a real fall the price sits above the market by up to BOUND (SPY 8% > its 7.4%
  Morpho incentive).
- **Dead feed.** Priced at its last answer for up to 49 h of open-market time; the keeper's silence alert is the control.
- **Walk limit.** More than 128 rounds inside a window: unpriced (fail closed); without a checkpoint a busy 24-hour
  market goes `NoClose` ~2.7 h after the close until anyone checkpoints (the keeper does at +30 s). A phase change
  inside a window waits it out (`PhaseTooYoung`).
- **Large multiplier step** (> 1%). Frozen until an answer after the next open within 0.4 x step (<= BOUND) of the last
  stored median close, or the Safe's 48 h `forceRelease`.
- **Issuer.** Pause / blocklist / oraclePaused: unpriced; `adminBurn` of Morpho's balance is invisible to Morpho (the
  last withdrawer pays), bounded by the caps.
- **Calendar.** Seeded to 2028, then fails open; repeated `closeDay` holds liquidations off (accepted Safe power).
- **Lender.** 24 market rows for life; dead supply / borrow checked at propose only; a third party's bad debt is
  reported at the next settle; `assets()` counts claims only (a donation is stuck and counts for nothing); `cancel()`
  reverts `SeveralPending` while two kinds are pending: incident batches use `cancel(kind)`.
- **StockLiquidator.** Operator IMMUTABLE = the stocks keeper's liquidation key (PLACEHOLDER: an address nobody holds
  until set; the launch refuses it). Morpho's own `liquidate` and the lender's `settle` are anyone's; outsiders need
  imdUSD on 4663.

### Known issues of the day-1 build (added for wave 6)

Hub and core:

- `ImdUSD.checkBridge` trusts the candidate's own views: a contract written to report the right wiring passes. It is
  caught only by reading the candidate during `SET_BRIDGE`'s 48 h.
- There is no instant way to lower a capped chain's line (only `SET_CHAIN_LINE`, 48 h).
- The hub has 16 rows for its life; a row is never reused.
- On the standing-bid (sleeve) path the liquidator is paid only the marker's chip (10% of the penalty), so on Ethereum
  at high gas small positions are left to the keeper (dust is 100 imdUSD).
- The mark quirk: covering a marked row's bad debt raises the braked amount by at most the reserve burned.
- `restore` is the spoke's own word: it turns its bad debt back into outstanding with no burn, and its covered loss
  back by a hub mint into the reserve of at most what the reserve burned for it.

Stable module and toll:

- The three wave-1 toll lows (job `561e7d5b-d64f-4233-9443-9761bd51546c`) are REPLACED by the path-averaged toll (goal
  audit, "Path-averaged peg toll" above): a split push pays what one swap pays; a swap that ends past $1 pays only on its
  slice past the band; an exact-output swap pays the path's average rate on its input as settled.
- An unreadable feed round (a new phase's first round, `updatedAt` 0) ends the round history the reopen delay reads.
- An unreadable vault makes a leg's reserve and `assets()` read idle only, with no flag.
- A listed adapter is trusted code: it may hold up to 80% of a leg's reserve.
- An exit reads no feed: the dearer stable's premium over $1 is not bounded by the module.
- A false `reportLoss` or `abandonVault` by the Safe spends hub reserve (and halts the leg).
- With two legs halted, one leg's loss blocks the other's REOPEN until it is settled or released.

IMD house:

- One wei of sIMD sent to the house `Join` in a block (`addFor`) makes that block's `viaAsset` unwraps revert (sIMD's
  one-block hold).
- In the in-kind first loss, a token that cannot be priced or sent is skipped, and that part is never owed by the
  sleeve again (the Treasury's imdUSD, the reserve and the hub take it in order). (Since wave 7 this holds only for a
  token with no price or that cannot be sent: a held token whose type is priced but refused makes the report wait; see
  "Known issues added after the sixth public audit".)
- House liquidation pay vs mainnet gas: on the standing-bid path the caller earns the chip (2% of the repay on SIMD),
  on the caller path about 10%; SIMD dust is 100 imdUSD, so in a crash with high gas small positions are left to the
  keeper.
- EDGE SLEEVE LISTING RULE (governance, not checkable on chain; `Backstop.addIlk`'s NatSpec and the operator runbook):
  the edge sleeve lists only collateral tokens whose transfer hands control to nobody (no hooks, callbacks or
  calling-out transfers). Day 1 lists sIMD only. Every in-kind reentrancy found so far needed a token that calls out.

Fixed loans:

- The protocol is short a put on sIMD (accepted), bounded by the spoke's hub cap.
- The borrower may buy her own lot.
- `lowerLendPrice(0)` is final: a raise is at most +25% of the price in force, which never leaves 0.
- Opening is not guaranteed: a stranger can use up the daily bucket and the surge limit for the fee.
- Operator duty (the operator runbook, not public): the Safe sells the unsold shares a lot sends to the Treasury and
  repays the reserve with `repayReserve`.

Bridge:

- The rule that in-limit traffic cannot trip a path (`L x (1 + 4 days / window) <= B`) lives in `script/LzPaths.sol`
  and the keeper, not in the contract: a `SET_PATH`, `SET_DELAY` or `tighten` can break it.
- Before `SET_BRIDGE` applies, inbound messages queue; an OPEN path's matured claims then all pay at `SET_BRIDGE` (the
  launch files keep every path paused until then).
- One pending proposal slot is shared by every path (a `tighten` fails a multi-path `SET_DELAY` BATCH).
- Raising a path's enforced `lzReceive` gas is a `SET_PATH` on a set path, which restarts the instant allowance empty:
  about a day of honest inbound transfers queue for the delay.
- The contract's confirmation floor (20 from chains other than Ethereum) is seconds on Base and 4663; the real figures
  (9,000 / 18,000) are only in `script/LzPaths.sol`, so a later `SET_CONFIG` between the two would pass the contract.
- A path opened at one end before the other strands senders until the far end's UNPAUSE applies (the two B3 files are
  applied together).

Launch: every launch number that governance still has to set is a `PLACEHOLDER` (see "Day 1"), and no day-1 rehearsal
has been run.

### Known issues of the core before day 1 (waves 1-5b)

- The unbacked-supply brake stops new debt but not the peg keeper's mint, which is bounded only by `keeperCap`.
- Governed raises of lines, depth and `mat` have no per-step size bound beyond the timelock; the migrator line is not
  bounded by v1 supply; re-registering a token as a new type is not refused. (changed: the depth used by the rule is now
  measured on chain, and a raise of the posted figure only raises its ceiling.)
- Migrator: no instant way to lower the migrator line and no v1 redemption path; the first deployment opens with the
  migrator line at 0.
- The sIMD live (redemption payout) leg can be pushed down toward the attested `high` inside a transaction.
- Seat prices rely on the oracle recipe's distinct-seat rule against wash trading; stronger buyer filters are an
  oracle-side change. When the median's fall cap binds, a seat auction's decay does not continue down to the raw spot.
- `setGenesisKeeper` does not check the keeper's stable token.
- One wei of sIMD sent to the shared `Join` in a block makes that block's `viaAsset` unwraps revert (sIMD's one-block
  hold); matters mainly once `LoopVault` is on.
- While a price is stale, borrowing up to the line can use the last attested `low` (bounded by the per-epoch cap).
- An honest large sIMD redemption can hold the sIMD redemption fee at its 5% cap for hours (by design). A type never
  redeemed starts its base rate at 0.5% (fee about 1% at the seal), decaying with a 12 h half-life.
- The redemption fee is sized on the requested amount while the base-rate rise uses the filled amount.
- `PegHook`'s quote feed and max age are immutable; a v4 protocol fee at or above the keeper margin would make small
  keeper trades revert.
- `RateFeed`'s growth cap is measured from the last poke, so headroom accrues while nobody pokes. (Stock types' RateFeeds
  are uncapped since wave 5b.) A negative oracle answer is unpriced (goal audit core-yield-harvest F1); a spike inside
  the cap is accepted: the keeper pokes an oracle-sourced RateFeed (Base wstETH) daily.
- The sIMD price legs bound ETH/USD staleness differently, which can briefly read unpriced.
- Swarm feeds admit two attestations with equal `issuedAt` in either order (bounded by the cap; under clamping the later
  relay is the target).
- (Replaced in the goal-audit snapshot: a Treasury the collateral's issuer blocklists is now paid later through
  `owedToTreasury`, see "Known issues after the seventh public audit".) If Circle blacklists the Treasury, liquidations of
  USDC types with a non-zero Treasury cut revert (`treasury` is immutable).
- `PegLPVault` has no deposit hold, so just-in-time deposits around known fee or donation arrivals are possible.
- DEX (round 2): IMD outputs require `hookData` naming the recipient; price limits are checked by the hook only;
  deposits and compounding can be delayed at a cost.
- Stock types are priced by a single leg.

### Known issues added 2026-11-07

- **An auction healed by the price alone stays open.** A repayment or deposit that heals a seat (or stock) position ends
  its auction in the same call. One healed by the price stays open until someone calls the permissionless `cancel`; if
  it dips again within the auction's life it sells at the auction's decayed price.
- **Value already in an empty sleeve is locked.** Premium that vested before anyone deposited, or what an exit left
  behind, belongs to the 1e6 offset shares minted to `0x…dEaD` at the first conversion. It stays in the pool and earns
  with it, and nobody can withdraw it.
- **A dead feed's edge mark stops counting after 7 days.** `Liquidator.releaseEdgeMark` drops a mark's debt from the
  edge capacity once its type has been unpriced 7 days (or the position has no debt). The debt itself still counts.
- **The Treasury covers edge bad debt only behind the sleeve.** `Treasury.coverBadDebt` falls through to its own balance
  only when the sleeve refuses with `UnknownIlk` (or covers nothing); any other sleeve revert reverts it, until the
  governor disables that sleeve listing.

### Known issues added in the 2026-11 internal review

Accepted after an internal adversarial review of this core. Dollar figures were measured on mainnet forks of the live
pools in early November 2026 (IMD/ETH v4 pool, sIMD line 24,333 imdUSD unless stated) and move with depth and prices.

**sIMD has no market check on its attested pair** (changed in wave 4: sIMD's spot leg is now the proven pool price, not
an attested leg, and while the two legs disagree the liquidation price is `max(median, spot)`; a wrong or compromised
median can no longer make a book that is healthy at the proven price liquidatable. What still holds below: a wrong NHI,
the live-pool push against the standing bid, and borrowing needs both legs to agree, so a wrong median still stops it.
The text is kept as written for the beta's earlier design.)

sIMD is priced by two attested legs (`low`, `high`) with the live pool in its `liveSpot` slot. The live leg sets the
redemption payout and `agree` only; `borrowable` and `low` do not read it.

- **A wrong pair is accepted.** A wrong attested pair, or a compromised attester key, moves sIMD up to 40% after a silence
  and 20% per epoch, and repeated pairs from a stolen key walk further until someone pauses. Measured at the 24,333 line:
  a -40% pair makes a book that is healthy at the market liquidatable, costing borrowers about $18k with about $15.7k to
  the caller; a +40% pair pays an attacker nothing. **Re-measure before any raise of the sIMD line.**
- **The guard** (REPLACED by the goal audit): `liquidate(id, minPaid, maxRepaid)` and `bite(id, minPaid, maxRepaid)`
  revert `PaidTooLow` / `RepaidTooHigh` if anything landing ahead of the caller (a price update, a matured governed change)
  shrinks what the payer receives or grows what it repays. The standing bid path ignores them, and the unguarded
  one-argument forms remain.
- **Pushing the live pool inside a transaction.** The standing bid buys only while the live pool is not below `low` by more
  than `skew`. With a fresh pair stale-high, one transaction can push the pool up into `skew` of the pair and force the bid
  above the market. A push down past `skew` instead sends the liquidation to the caller, who takes the penalty's value;
  the sleeve loses only that bonus. A charged rate change is refused with the pair above the pool; borrowing is not.
- **NHI has no market check.** NHI is attested only; a wrong NHI on an NHI-linked type is bounded by its feed's
  per-epoch cap and lifetime, not by a pool.
- `LoopVault` (off in the beta) reads `low` and `high`; it must be re-reviewed against this risk before it is turned on.

**Backstop sleeves**

- **Exits inside the claim window before a loss.** Holders whose withdrawal requests have matured can leave pro rata,
  inside the 2-day claim window, before a loss is booked (measured: 5,002 of 6,000 left). Queue designs have this; an
  exit is net of anything already booked.
- **`MAX_RATE` stop after repeated wipes.** After about 5 wipes of 1M each, the 6th recapitalisation's conversion waits
  forever (the share price falls under 1/`MAX_RATE` per wei). Deposits stay cancellable and new money is never lost; the
  sleeve then needs a replacement.
- **Cover gas.** A liquidation that books bad debt reverts `CoverGasShort` with under 2M gas left, so a caller cannot
  starve its cover; such a liquidation needs a gas limit above 2M. The cover stays best effort for other failures
  (mid-bid, an empty Treasury); `netVested` still nets the booked debt, and anyone can call the cover afterwards.
- **Booked loss above the room holds every bucket.** While booked bad debt exceeds what the sleeve can cover, every
  bucket waits and edge room stays shut, even for a small residual. Anyone can end it (fund the Treasury and call
  `coverBadDebt`, or call `Ledger.cover`); deposits can be cancelled in full. A deposit that waits past maturity holds a
  free option: it can cancel or convert when the hole closes.
- **Retire residual.** A `RETIRE_SLEEVE_TOKEN` applied at a stale read values that token at 0 for the next conversion:
  the converting deposit A gains `A x T / (C + A)` from the other holders (T the retired token's true value, C the
  sleeve's other value; measured: 10,000 became 13,133 and another holder lost 3,133). The Safe cancels a refused retire
  once the token is priced again, and `realize` clears the flag at the first good read.
- **Global brake beyond sleeve plus Treasury.** A liquidation covers edge bad debt in its own transaction, the edge
  sleeve first and then Treasury imdUSD. Whatever is left beyond both counts in the unbacked-supply brake, which is
  global: an edge loss larger than the sleeve plus the Treasury stops new debt on every type, not only on edge types,
  until someone covers it.

**Measured depth**

- **Depth reference (changed: wave 2 fixed the depth griefing).** The samplers' reference used to be the LIVE pool price,
  and a push, a sample and the push back in one transaction or bundle deflated a bucket for ~2% of the push. It is now
  pool 0xb07d's end-of-block price, proven from state, which nothing inside the sampling transaction can move: a push
  within `maxDeviationTicks` (400) leaves the reading unchanged (the walk counts positions around the reference), a larger
  one is refused `PoolOffReference`. What is left: (1) a push held across a block's END (the attacker exposed to every
  arbitrageur for a block, or one party building two consecutive blocks) is proven like an honest price; (2) the proof may
  be up to 6 hours old, so after a real move the band is measured around the older price (bounded by the 400-tick guard);
  anyone may prove a newer block, and the operator re-proves on drift; (3) a change of Ethereum's state trie
  (binary/Verkle) ends these proofs: the samplers then read stale (zero depth, fail closed) until the Safe swaps them;
  (4) a public sample can still be sandwiched to INFLATE a bucket (+L / sample / -L): the operator samples through private
  relays, an operational defence, not the contract's.
- **Keeper outage closes new sIMD borrowing.** If no sampler is sampled for about 6 hours of a 26-hour window, it reads 0
  depth and the 7-day low holds new sIMD borrowing at 0 for about 8 days. Existing positions are untouched. Fail-closed by
  design.

**PEG positions**

- **Own-USDC leverage.** Zero-USDC loops are gone (PEG collateral comes only through the zap, with real USDC), but real
  USDC equity levered through a USDC flash loan and a sale of the borrowed imdUSD still reaches about `mat`'s bound: at
  `mat` 125%, $1,000 of own USDC carries $3,901 of debt (3.9x debt over own USDC, 4.9x collateral over equity). It is
  solvent at par, a leveraged short of imdUSD, bounded by the PEG line and the two-sided range. Opening CRs inside the
  gate: 134.09% at the floor rate, 131.61% with the average rate at its maximum.
- **Idle imdUSD in the PEG gate.** Idle imdUSD in the vault counts in its value but not in the two-sided gate: in a vault
  one holder owns, 538 USDC backed 80.4k of debt at CR 126%. It needs 20% real equity and is solvent at par.
- **The PEG line can be filled cheaply:** anyone locking about 12.5k fills a 50k line. It uses only PEG's own line.
- **At-mat edge liquidation.** Levering to the limit at the gate's edge and the pool then returning to the centre reads
  124.93% at `mat` 125%: liquidatable at once (a liquidator nets about 268 on 10.7k). The same holds for an off-centre
  borrow at -49 ticks (CR 1.10009 reads 1.09943 at the centre). Both are a borrower's own choice of maximum debt.
- Zap opens are griefable for about $5 per block: a 12-tick push (toll-free) trips the vault's spot-versus-TWAP gate, and
  uncollected fees or donations above the 0.05% share margin make every open revert `Slippage` until someone compounds.

**Rates and governance**

- **Operator rate + 1 wei.** SET_RATE is the owner's grant of trust. An operator's rate change of any size (even 1 wei;
  a same-rate call changes nothing since the goal audit, CLP-1) restarts the 7-day cooldown, and the owner's next change then pays the premium (9.6 imdUSD on 10k measured).
  Grant it only to a manager you trust.
- A hostile `RateManager` key can front-run a member's own `setRate`, `leave` or `setLimits` with a free re-rate, so the
  member's change pays the cooldown premium.
- `RateManager.maxStep` limits the target per call, not a member's move: calls with no ids can walk the target across the
  whole range, then one call moves members by the full range.
- A 3-word `RETIRE_SLEEVE_TOKEN` payload passes `propose` and fails at apply; its slot holds until the governor cancels.

### Known issues added after the first public audit (wave 1, 2875ffb)

- **Seat swap during an auction.** A holder's seats are fungible: a borrower whose position is in auction can swap the
  pledged seat for another seat in the same block, and `take` delivers whichever seats remain. Seats are priced by the
  collection median, so the buyer pays the median-based price for any seat; trait premiums are not priced.
- **Peg TWAP one-block push.** One block with a pushed peg-pool price holds the Allocator's LP actions (spot more than 10
  ticks off the TWAP, keeper and rule-driven alike) and can hold `LoopVault.lever` for about 30 minutes. Griefing only.
- **Peg toll pricing** (REPLACED: the toll is priced on the swap's path since the goal audit; see "Path-averaged peg
  toll").
- **Backstop conversion moment.** A matured deposit bucket converts at the asset value of the first call after it matures
  (00:00 UTC of day + 2); anyone may call `realize` first.
- **Rate floor 0 + `borrowFor`.** `borrowFor` passes rate 0; on a type with `rateFloor` 0 a borrow on a position whose debt
  reached zero before inclusion would open at 0%. Unreachable in the beta (every floor >= 0.5%).
- **First swarm-feed value.** Nothing on chain checks a leaf's first relayed value; seeding and checking it is the
  operator's duty. (Since wave 4, on a remote chain with no block clock only the deployment may relay it.)
- **Edge bootstrap renewal.** The Safe can renew an edge type's 60-day bootstrap allowance by disabling it (instant) and
  re-listing it (48 h); while disabled, borrowing and the standing bid on it are off.
- **Redemptions ignore the Pulse. RESOLVED in wave 5:** the Redeemer refuses (`SequencerGrace`) while `Pulse.inGrace()`
  reads true, the same condition that holds liquidations.
- **Flash cap is per loan in flight, not per transaction.** Sequential flash loans in one transaction each get the full
  cap; `circulating()` stays correct.
- **`circulating()` and flash loans (superseded in wave 2: now the supply before the transaction's first mint or burn;
  and since wave 4 the redemption fee divides by `feeBase()`, see below).** Inside a native flash loan it reads at least the supply when the outermost loan
  began, so real burns inside the loan (a redemption split in chunks) also read against that supply: second order. The
  fix covers imdUSD's own flash mint only: imdUSD borrowed elsewhere to repay one's own debt, redeem and re-borrow still
  deflates the supply for the redemption, bounded by outside imdUSD liquidity, the upfront fee and the 5% fee cap.
- **The seat figure cap counts attestations, not time.** Each new attestation moves the figure at most -20% / +25% + 1;
  back-to-back attestations (one block apart, each poked) walk it further within minutes, as the median's cap does.
- **The PEG type on a deploy resume.** A resumed stage adopts PEG's registered pieces without comparing its risk, spot leg
  or peg aggregator with the config (the other types are compared).
- **Rule-driven Allocator actions (new since 2875ffb).** A caller picks the moment of each, and where rules share a token
  (the buffer's quote token, the LP vault's tokens and an auto vault's asset can all be USDC) which rule spends it first;
  value only moves between protocol addresses. The collateral auction's top is 103% of the sleeve's highest price
  (`max(low, high, payout)`; the payout follows the type's live pool), its floor 98% of `low`: a type with no live pool
  leg tops at its attested `high`, so in a rally the pair has not caught up with a buyer can pay under market. Anyone may
  restart a run once it reaches its floor (griefing: up to 2 hours per restart before the floor again), or once more than
  5% of the holding has arrived since it started (a buyer who can make the sleeve take 5% of its holding through
  liquidations can reset the run for the chop on that amount).
  `rebalanceVault` deposits at the vault's share price of that moment: only rate-based vaults (sUSDS-like) are meant for
  it; changing the auto vault leaves the old vault's shares to a keeper or the Safe. `rebalanceLp` exits with zero
  minimums behind the spot-versus-TWAP gate. Each is bounded by its bucket, and `freeze()` (the Safe) stops all of them.

### Known issues added after the second public audit (wave 2, 5de80a6)

- **SwarmFeed way back (trade-off). RESOLVED in wave 4:** price design C deleted the way back; see the wave-3 section.
  As written for 5de80a6: After an epoch expires, a value within the cap of the expired epoch's level, its
  anchor or the previous epoch's anchor is accepted in one step, whatever the last value was: a pushed or compromised
  attestation can move the feed back to within the cap of where it stood one to two lifetimes ago in one step (wave 1
  had bounded any one step at 2x the cap). In exchange three boundary-timed pushes (or two after a silence) no longer lock
  the honest level out. A lock-out still needs FOUR boundary-timed pushes in a row with no honest value between them
  (`test_fourBoundaryPushesInARowStillLockOut`); recovery is the Safe re-pointing the leaf (48 h).
- **BATCH proposals are dry-run at propose (changed in wave 4: one linear dry run that skips waiting items; see the
  wave-3 section for the case it does not catch).** An item that fails only because of an earlier item in the same batch is
  refused at propose; an item that would fail on its own (waiting on state: a retire before its feed stops, a line raise
  before depth) is still accepted and fails at apply if the state never arrives, as a single proposal does.
- **Seat auction clock needs both legs (extended in wave 4: also stopped while `SeatFeed` reads 0).** Priced time counts only seconds in which the median leaf and the ETH/USD leg
  were both fresh. ETH/USD fresh at the last tick and fresh now counts as fresh throughout (its heartbeat keeps it so); an
  ETH/USD gap that opened and closed between two ticks is not seen (the operator ticks an auction when its type goes
  unpriced). The median's reconstruction runs slow, never fast.
- **Gas-driven layout (new since 5de80a6).** `SortedPositions` keeps only each node's links: a node's rate is the
  position's recorded rate read from `Ledger.rateOf` (the Ledger lists, re-lists and removes with exactly that rate).
  A position's type is a 16-bit index in its own record (`ilkIndex`; `lastUpdate`/`lastRateChange` are uint40), and
  `ilkOf(id)` a view over it; the first position ever opened on a type registers its index (one-time cost). Samplers
  measure only the side `depth()` reports (the other reads 0) and store readings in whole USD, rounded down.
- **Sleeves hold up to 10 tokens** (was 6); the beta lists 6 on the blue sleeve.

### Known issues added after the third public audit (wave 3, c64ecee)

Residuals of the wave-3 fixes and of price design C. The design-C items are what the design panel of this round is
asked to refute or bound more tightly.

- **Last relayer of an epoch.** A relayer that always lands an attestation LAST in an epoch decides where the stored
  value ends that epoch, within the allowance, for as long as it keeps doing so (one allowance per epoch). Bounded by P1
  in `SwarmFeed`'s header; `testFuzz_residual_lastRelayerMovesOneAllowancePerEpoch`. (changed before wave 5b: the
  last relayer now lands within one cap of every value stored earlier in the epoch, and a FIRST relayer has a lever too;
  see the wave-5 section.)
- **An attack lasting k epochs takes about k epochs to undo.** A compromised attester, a wrong majority or pushed pool
  reads attested honestly move a leg one allowance per epoch while they last; honest attestations then bring it back at
  the same rate (`ceil(ln(ratio) / ln(1 + cap))` epochs). The way back undid it in one step; that speed needed memory,
  and the memory is what each earlier wave broke. The response to a suspected compromise is `lowerLine(ilk, 0)`.
- **Liquidation after a real fall waits for a proof.** For sIMD, after a genuine fall the median follows down at the
  allowance while the proven spot keeps the old level until a newer block is proved; with the legs apart `low = max(median,
  spot)` keeps an under-water loan healthy until then. Proving is permissionless (a liquidator proves, then bites), and
  the operator proves at once when the legs are apart. A proven spot pushed DOWN within `skew` lowers `low` by up to
  `skew` while that proof stands. (changed before wave 5b: liquidation now also waits for the median to come within one
  allowance of the market; see the wave-5 section.)
- **The proven spot is a borrowing dependency.** A proven price lives 6 hours: if nobody proves a newer block, sIMD
  borrowing stops (no agreement) and liquidation continues on the median.
- **Redemption fee base window.** `ImdUSD.feeBase()` is the lower of `circulating()` and the lowest supply in the current
  and the previous 1-hour bucket, so debt counts in a redemption's fee only once it has stood 1-2 hours. Debt held
  through the window is indistinguishable from honest debt: a diluter who holds it 1-2 hours pays only the upfront fee
  (7 days at the type's average rate) and the price exposure. Supply that FALLS counts at once: a repay and re-borrow
  raises other redeemers' fees for up to 2 hours (a fee rise, never a loss of funds). Before any supply is recorded the
  base is `circulating()` alone. (Replaced in wave 7: the base is now the lowest supply standing at the START of a
  transaction; see "Brake and fee base" under "Known issues added after the sixth public audit".)
- **The seat claim denylist is not an allowlist.** 13 more token-moving selectors are refused (41 in all), but no list
  can be complete: every `SET_SEAT_CLAIM` proposal must be reviewed against its target (Trust model).
- **Remote clock.** k validly signed, future-dated windows can still step a remote feed's clock k x `PARENT_SLACK`
  (bounded by the slow projection's `most`); each needs the attester's signature. Not reachable in the beta (mainnet
  feeds take the same-chain branch). Since the goal audit a remote leaf stores a window ahead of its clock as ending at the
  clock (proven-pool F1); that fixes only the FIRST refusal (`WindowNotAdvancing`). k >= 2 such windows relayed in one
  block move the clock k x `PARENT_SLACK` ahead, and the excess is recovered only at the slow projection's drift (~2% of
  slots), not at honest block progress: honest windows are refused (`WindowBehindClock`) for about 47 h at k = 2, 14 days
  at k = 9, 27 days at 200 (goal audit 2 FG-1), and the leaf reads stale (the type unpriced) meanwhile. Needs the attester
  key; not reachable on day 1 (mainnet feeds take the same-chain branch, 4663 has a block clock, the Base config has no
  swarm leaf).
- **Seat clock between ticks.** Since goal audit 2 (SFJ-2) a figure can reach 0 only as the FIRST attestation a SeatFeed
  records (a recorded figure never falls to 0 by attestation), so this applies only to a type whose first figure was 0. A
  stretch at a 0 figure that begins and ends between two ticks is counted as priced; the
  clock loses up to the time since the last tick when the type falls to 0 (the operator ticks a running auction hourly).
- **BATCH later item.** The propose dry run skips a waiting item, so a later item that only the waiting item (once it can
  apply) would break is not caught at propose: the apply reverts as a whole and the Safe cancels.
- **Wide band after a silence is one step.** The first attestation after a silence may move the value up to 2x the cap;
  the epoch then re-anchors at the stored value at the cap, whoever lands first. (changed before wave 5b: only spot and
  seat leaves widen; the price and NHI leaves move one cap after any silence.)
- **A clamped depth leg.** The swarm depth leg is clamped too, so its stored value may be one nobody attested; it is only
  ever min'd with the sampler sum, so it can lower depth, never raise it.

### Known issues added after the fourth public audit (wave 4, 67eadea)

Residuals of the wave-4 fixes and of the bridge hold design. The bridge items are what the bridge panel
was asked in wave 5 to refute or bound more tightly.

Bridge:
- **Response speed is the Safe's.** There is no guardian: every instant act (pause, hold, void) needs a 2-of-3 Safe
  signature round. Between a forgery verifying and the Safe acting, the inbound limit is the bound: about 2 x
  `IN_LIMIT` per window can be minted (10,000 per day each way at launch, so up to ~20,000 inside 24 h, within the
  4663 chain line of 30,000; `test/unit/AuditW4BridgeInLimitLine.t.sol` pins `2 x IN_LIMIT <= CHAIN_LINE`). (changed
  before wave 5: the limits are now 50,000 per day each way and the bound is the inbound delay; that test now pins the
  delay's bounds on the launch values. See the next section.)
- **A hold only helps a message still waiting at the endpoint.** `hold` binds a payload the endpoint stores at a nonce
  that has not executed. A forged message that executes in the block it is verified (inside the limit, path open) is
  minted before any hold; the inbound limit is then the bound. (changed before wave 5: only what fits the path's instant
  cap mints in that call; the rest queues for the delay, where the Safe pauses or cancels.)
- **A compromised DVN set** can still consume up to `2 x limit / MIN_AMOUNT` honest nonces per window (10,000 at the
  50,000 limits; a forged execution spends the nonce even when its claim is later cancelled) and overwrite an
  honest payload waiting at the same nonce, until the SOURCE path is paused; the user's burn on the source chain is then
  lost. A held honest payload overwritten during the hold never auto-releases: it waits for the DVNs to verify it back
  or for the timelock's RELEASE.
- **Detection is off chain and cross-chain.** `netMinted()` cannot show a forgery (the supply equation holds after one);
  the watcher matches `Received` nonces against the peer's `Sent` nonces. Paging the signers is off chain.
- **An honest payload voided by mistake** waits for UNVOID (48 h); the endpoint keeps its proof, so no DVN signs again.
  The timelocked `ENDPOINT_NILIFY` is a clean-up only: after an endpoint nilify every required DVN must sign again.
- **Limits.** Lowering an inbound limit needs a paused path (operator procedure: lower the peer's outbound first and let
  its in-flight land); the two chains are governed separately. Lowering to a tiny non-zero limit and raising it later
  (two 48 h proposals) still frees room. Nothing stops a later `SET_CHAIN_LINE` lowering the 4663 line below 2 x the
  live inbound limit. (changed before wave 5: the 2 x limit rule was replaced by the inbound delay's bounds; `tighten`
  does not lower a limit, so lowering one still needs a paused path.)
- **A library that rejects `setConfig`** (for example LayerZero's BlockedMessageLib) passes the proposal check and
  reverts at application; no value moves. An endpoint act (burn, skip, nilify) the endpoint refuses at application is a
  no-op since the goal audit (it used to revert the batch).
- **20 confirmations from 4663 are seconds** of one sequencer's soft confirmations; a deeper reorg after the DVNs sign
  leaves a mint on Ethereum whose burn is gone, bounded by Ethereum's inbound limit from 4663 (since the inbound delay,
  a transfer above the instant cap waits the delay first).
- **Native value** an executor forwards to `lzReceive` stays in the bridge (dust; `send` never spends it).

Price design:
- **The attested median lags a one-block fall** (a window median reads the pre-fall level for ~2 h): after a real fall
  `low` reaches the market once a median whose window is mostly past the fall is attested and relayed.
- **NHI moves one cap per day** (no wide step after a silence), which still moves mat by more than `skew` from some
  levels (from NHI 0.85 a 20% step moves mat 1.70 -> 1.90); a compromised key reaches about mat 2.0 in two days.
  The response is `lowerLine(ilk, 0)` and a re-point (48 h). (changed before wave 5: NHI is now bounded per window of
  time, not per epoch; see the next section.)
- **A prover chooses among the last 32 end-of-block prices** (`PROVE_WINDOW`), within `skew` of the median.
- **Conservative traits:** a product over a composite of attester-free feeds reads not proven (median rule); a feed whose
  fallback returns success with empty data reads as "absent".

Stock tokens:
- **The standing answer after 5 minutes.** From 09:35 New York a type with no in-session print (SGOV; SPY on quiet days)
  is priced from the overnight or heartbeat answer, trusted only through the feed's deviation trigger. Up to 5 minutes
  of each open are unpriced (no borrow, bite or take; repay and deposit unaffected). (changed before wave 5b: with the
  old 25 h max age a quiet type was unpriced all Monday after a missed Sunday heartbeat; every stock type now has a 6-day
  max age, see the wave-5 section.)
- **Stuck stock.** Stock sent to a `StockVault` outside a deposit (or a reissue above what was burned) is stuck; a
  partial burn with no reissue closes deposits to that type for good (withdrawals, liquidation and write-off keep working).
- **Auction clock bound.** Each span in which nobody could take costs at most `TICK_SPAN` (5 min) of descent; without
  ticks the price falls only 5 min past the last read (the keeper ticks live stock auctions every 5 min).
- **A multiplier step** freezes the type until someone calls `sync()` and the feed prints afterwards.
- **Calendar:** an unscheduled closure needs the Safe on the day (`closeDay`, instant, close only).
- **A real decimals change** of an aggregator leaves the type unpriced until the feed is redeployed.
- **SGOV's 49 h max age:** a dead SGOV feed prices up to 24 h longer than the other types (a T-bill fund moves ~0.02% a day
  against a 15% buffer). (changed before wave 5b: 6 days for every stock type; see the wave-5 section.)
- **After-hours design (the judge's information item):** stock types freeze outside the regular session and every gap
  is taken at the open; measured closed-market gaps Jun-Nov 2026 sit inside each type's buffer. No stricter ratio for
  new debt before long closures is built.

Robinhood configuration:
- **The 4663 IMD type opens at line 0.** Both IMD price legs on 4663 are swarm-attested (no proven leg there); the Safe
  raises the line to 3,000 (48 h) only after the 4663 IMD feeds have been seeded and compared with mainnet for some days.
  The IMD OFT on 4663 is owned by an EOA that can set peers (mint IMD on 4663 with no delay).
- **The 4663 governance Safe** is the mainnet Safe's address re-created on 4663 (`Safe4663.s.sol`); every 4663 deploy
  path refuses a governor with no code. Anyone may send its creation transaction (the result is the same Safe).

### Known issues of the changes made before wave 5 (since 67eadea)

The bridge's inbound delay and the other changes listed under "What changed since 67eadea" below, with what we accept.
Launch values per path: instant cap C 5,000 imdUSD per day, claim delay D 12 h, queue breaker B 50,000 over 4 UTC days,
limits 50,000 per day each way, 4663 chain line 30,000.

Bridge:
- **No action over a weekend can lose more than the 4663 line (ACCEPTED).** With no human action, a forged stream makes
  spendable on a path in any 72 h (`HOLD_TIME`) at most the instant part 4C plus B through claims: 20,000 + 50,000 =
  70,000, above the 4663 chain line (30,000). This is a decision (B was raised from 10,000 to 50,000 so large honest
  transfers are not tripped); `test/unit/AuditW4BridgeInLimitLine.t.sol` records it. The safety case is the Safe acting
  within D of the first forged `Queued`: pause the path, or `tighten` the cap to 0 with a cutoff at or before that
  `Queued`, cancels everything queued, leaving only the instant part C x (1 + D / 1 day) = 7,500. Paging the signers is
  off chain. (changed before wave 5b: the 7,500 holds across a reopening only with the void sweep; see the wave-5
  section's bound.)
- **A pending loosening applies by anyone.** Every timelocked bridge act (SET_DELAY, UNPAUSE, RESET_BREAKER, UNCANCEL,
  ...) may be applied by anyone once its 48 h has run. In an incident the Safe must also `cancel()` any pending proposal;
  `tighten` bumps the path's settings version, so a SET_DELAY proposed before it is refused when applied, but other kinds
  are not versioned. (changed before wave 5b: `cancel()` with nothing pending does nothing, and `tighten` clamps each field
  to the tighter value instead of reverting, so a stranger applying a matured proposal first cannot make the Safe's
  incident batch fail.)
- **The delay is read at claim time.** A claim is claimable at `queuedAt` + the path's delay WHEN CLAIMED: an instant
  lengthening applies to every pending claim, and a shortening (48 h, public) to claims already queued once it applies.
  The `Queued` event carries the claimable time as of queueing only.
- **The breaker window is 4 UTC days, not rolling.** More than B queued on a path within the current UTC day and the 3
  before trips it; claims (honest ones included) then wait for a timelocked RESET_BREAKER naming that trip. Nothing
  expires. Receipts, instant mints and queueing go on while tripped. (changed before wave 5b: a breaker lowered below what
  the window holds trips the path at once, and RESET_BREAKER is accepted only on a paused path.)
- **Bulk cancel is a cutoff, not a list.** `tighten(..., cancelFrom)` refuses at claim time every claim queued at or
  after the cutoff (honest ones too) until a timelocked SET_DELAY lifts or moves it; claims cancelled one by one stay
  cancelled until each UNCANCEL (48 h). A cancelled honest claim drops out of `queued` while its burn on the source
  stands, so the cross-chain sum is short until it is restored.
- **Honest users above the instant cap wait.** A transfer that does not fit the path's remaining instant allowance (any
  single transfer above C) waits D and someone must call `claim` (anyone may; the keeper claims matured, matched
  claims). A pause holds every claim on the path until the 48 h UNPAUSE.
- **Governable without a bound.** SET_DELAY (48 h) sets C and B to anything their 64-bit shared-decimals fields hold
  (~1.8e13 imdUSD) and D within [1 h, 7 days]; `MAX_LIMIT` is 250,000,000 imdUSD per window (so a message always fits a
  claim's 48-bit amount). A larger C or B, or a shorter D, widens both bounds above; that is the Safe's public decision
  48 h ahead and is not bounded against the line.
- **`SET_BRIDGE` trusts the candidate's views.** `ImdUSD.checkBridge` reads `token()`, `governor()`, `treasury()` and
  `endpoint()` from the candidate itself; a contract written to report this wiring passes. Its code can only be compared
  with an `ImdBridge` build during the 48 h before it applies. `SET_BRIDGE` is one-time.
- **Enforced `lzReceive` gas 250,000** covers every path today on the real EndpointV2 with the real ImdUSD (worst
  192,275: a path's first message on the token's first mint; `test/fork/AuditW4BridgeEndpoint.t.sol`; 192,299 after the
  wave-5 fixes). At the
  Glamsterdam gas prices as published (not final) a path's first messages need about 466,000-653,000 and a steady path
  about 262,000-270,000: the Safe raises it by SET_PATH (48 h) before that fork. A short message is not lost: it waits
  at the endpoint and anyone retries it with more gas.

Price:
- **NHI is bounded per window of time.** Over any window of one maxAge (1 day) every NHI value stays within one cap of a
  value held in the maxAge before it (an epoch opening less than maxAge after the last move also stays in the previous
  anchor's band). Within one epoch a compromised key can still swing NHI up a cap and back down; honest hourly relays
  after a gap follow at worst one cap per two epochs. (changed before wave 5b: one attestation moves NHI at most one cap
  from the value held; over a CLOSED day two caps, see the wave-5 section.)
- **The price legs keep wave 4's accepted sliding bound** (only NHI carries its anchor): over a closed maxAge a leg
  moves at most (1+c)^2-1, after a silence (1+2c)(1+c)^2-1. Accepted because sIMD has the proven twin; 4663's IMD type
  has no twin (line 0 at genesis, then 3,000). (changed before wave 5b: the price leaves no longer widen after a silence,
  and within an epoch every stored value stays within one cap of every other: (1+c)^2-1 over a closed maxAge from any
  value held.)

Robinhood Chain and stocks:
- **Censorship that still lets a poke through is not detected (ACCEPTED).** The Pulse sees only silence. A sequencer
  that censors borrowers or liquidators but includes one poke within every 15 min gap opens no grace, so borrowing,
  seizure and redemption run normally. Robinhood Chain has no sequencer-uptime feed.
- **New debt and write-offs wait out the grace.** A borrow refused in the first block after an outage reverts, so its
  own poke does not persist; the next poke (or any non-reverting action) opens the grace.
- **The USDG freeze stops the auction clock.** `StockJoin` reads USDG's `paused()` and `isFrozen` at the join and the
  Treasury; if they cannot be read the clock stops and a `tick` reverts. If Paxos removed those views, every auction
  clock would stop (takes only at the opening price until the auction lapses and is re-bitten): a halt, not a loss. A
  frozen taker or borrower is not a hold.
- **StockVault real shares.** A share is worth `totalAssets x shares / totalSupply` (no virtual shares), rounded against
  the caller. After large forfeits a share can be worth so much that a tiny deposit rounds to few or zero shares: the
  loss is the depositor's (at most one share's worth) and favours the holders who stay. The donation guard is
  `managedAssets` alone; an emptied vault restarts its count at the next deposit. (changed before wave 5b: a never-used
  vault's first deposit mints dead shares; see the wave-5 section.)

### Known issues added after the fifth public audit (wave 5, 422a337)

Residuals and trade-offs of the wave-5 fixes and of the review of those fixes that followed. Launch values as above.

Price:
- **The twin may lead the median by one allowance.** For sIMD with the legs apart, `low = max(spot, min(median,
  max(attestedMedian, median x (1 - TWIN_STEP))))`, `TWIN_STEP` 20% (a `Pricer` constant equal to the 2,000 bps cap of
  every shipped price leaf; a different sIMD median cap needs a new Pricer). Honest attestations of PUSHED pool reads plus
  one pushed proof, with no key, move `low` one allowance below the stored median at once and one allowance per epoch
  after, while the pushes last ((1 - c)^(k + 1) after k epochs). After a genuine fall larger than one allowance beyond
  the clamp, liquidation follows one allowance ahead of the median (k - 1 epochs where the median takes k), so it needs
  one honest median per epoch. A genuine fall and attested pushed reads plus a pushed proof are the same inputs; only the
  stored median's persistence separates them. `test/unit/AuditW5PriceTwinPush.t.sol` (T1-T5).
- **First relayer of an epoch (proven bound).** Within one epoch every stored value lies within one cap of every other
  (`epochRange()`). So a value relayed FIRST in an epoch holds later ones within a cap of it: an adversary relaying one
  value per epoch, first or last, with one honest delivery per epoch, holds a genuine move to (1 + c)(1 - c) = 0.96x per
  epoch (a 50% fall takes 12 epochs instead of 3; under the anchor-only rule a last relayer reversed it at +20% per
  epoch). Relaying several times per epoch ends within [0.96, 1.152] x the anchor. No rule on stored values can let an
  honest reversal of a first relay through while refusing the same reversal by a key after an honest move: the two
  sequences are identical. An honest reversal more than one cap from the epoch's extreme finishes in the next epoch.
  `testFuzz_oneRelayAdversaryHoldsAtMostFourPercentPerEpoch`, `test_T5_upFirstScheduleIsBoundedNotStopped`.
- **`PricerOracle` refuses sIMD past `skew` in a rally.** While sIMD's legs disagree and the proven spot is above
  `median x (1 + skew)`, `PricerOracle` reports sIMD unpriced: edge-sleeve conversions wait (`nav()` fails closed while the
  sleeve holds sIMD), sIMD sales and auctions revert (`BadPrice`, `StaleFeed`) and `Backstop.retire` refuses
  (`StillPriced`). Liquidation is unaffected. In a genuine rally the median lags (the Treasury does not pay for rises);
  one pushed-up proof (no key) does the same until a newer block is proved. It ends when a median within `skew` is
  relayed or a newer, unpushed block is proved.
- **The price leaves do not widen after a silence.** sIMD's median and Robinhood Chain's IMD/ETH leg move one cap after
  any silence (the first delivery after a silence takes `low` to 0.64x of the held level, was 0.48x; a large gap takes one
  more epoch; on 4663 a stale IMD leg catches a big move one epoch later). Spot and seat leaves keep the 2x step.
- **NHI over a closed day.** The carried anchor lapses at exactly maxAge, so over a CLOSED day (a window of exactly
  maxAge) NHI can move two caps (0.85 -> 0.68 -> 0.544: mat 1.70 -> 2.00 within one maxAge, with the key); the per-window
  bound holds for half-open windows.
- **`RateFeed.isStale()` reads only the underlying feed**, not a swarm rate source (no shipped feed has one; the launch
  check refuses a swarm-sourced rate node). `SeatSpotLeg.converged()` calls the seat feed directly rather than through
  `FeedTraits`, so an out-of-gas inside `SeatFeed` could read as "absent"; by analysis the quote cannot then complete. Not
  changed.

Bridge:
- **Every reopening starts the instant allowance empty.** After an UNPAUSE, a SET_DELAY that raises C, or ANY SET_PATH
  on a set path (outbound-only changes included; changed before wave 5b, it was only a peer change or a raised inbound
  limit), the path's instant allowance restarts EMPTY and refills at C per day: honest transfers above the refill queue
  for D (12 h) and need a claim, for up to a day after the change. A cap raise restarts the allowance empty rather than
  adding only its headroom. UNPAUSE on an open path is a no-op (since wave 7; it was refused, `PathOpen`).
- **Held and voided payloads always queue (since wave 5b).** A payload the Safe held (at its expiry or RELEASE) or
  voided and then UNVOIDed never mints at once: it queues for D, honest ones too. A hold is therefore a DELAY, not a
  void: the claim a held forgery becomes must be cancelled within D. A hold placed by mistake costs the user D plus a
  claim (anyone, or the keeper, claims).
- **The loss bound across a reopening needs the VOID SWEEP (corrected before wave 5b).** On chain a stockpile verified
  while the path was closed cannot be told from honest packets (lzReceive does not know when a packet was verified), so
  no code rule queues exactly those. The incident rule: before ANY reopening (UNPAUSE, a SET_PATH, a SET_DELAY raising
  C, and `SET_BRIDGE`, the launch opening), after the DVN fix has applied, the Safe compares every payload the endpoint
  stores for the path (the nonces above `lazyInboundNonce`, plus any the watcher saw verified) with the peer's `Sent` AT
  ITS NONCE; a payload that differs is refused PER NONCE: `voidPayload` if its hash equals no honest `Sent` at all, or
  `hold` + RELEASE with hash 0 (a DROP) if it equals an honest `Sent` at another nonce (a replay; a void would refuse the
  honest twin). Since wave 5b the instant meter also starts EMPTY only once the token's `bridge()` names this bridge
  (`SET_BRIDGE` applied), and before that every inbound message queues (visible as `Queued`; its claim reverts in the
  mint until `SET_BRIDGE`), whichever of `SET_BRIDGE` and the path comes first. At the launch values (C 5,000/day,
  D 12 h, B 50,000):

  | The Safe | Forged mints at most |
  |---|---|
  | acts within D (pause, or C 0 with a cutoff at or before the first forged `Queued`) AND sweeps before every reopening | C x (1 + D / 1 day) = 7,500, across any number of reopenings |
  | acts within D but does not sweep | 7,500 plus C x (1 + D' / 1 day) per reopening (D' = its time to answer the first forged instant `Received` after it; e.g. a 20,000 stockpile drains at <= C per day past 7,500) |
  | takes no action at all | 4C + B = 70,000 in any 72 h (above the 4663 line of 30,000, accepted) |

  The pieces that run without the sweep are instant `Received` with no `Queued`; the watcher's Received-vs-Sent rule
  names each. Residual of the sweep: a packet the endpoint refused (hash replaced, lower nonce unverified) and later
  re-verified is a new verification after the sweep. `test/unit/AuditW5BridgeIncidentBound.t.sol`,
  `test/unit/AuditW5BridgeUnblockClass.t.sol`.
- **RESET_BREAKER only on a paused path.** It is accepted only on a paused path, at proposal and at application, so
  releasing a trip also stops sends and receipts on that path until the BATCH [RESET_BREAKER, UNPAUSE] applies (48 h).
- **Incident acts are silent no-ops on a stale target.** `hold` (nonce executed, empty, NIL or held before),
  `cancelClaim` (claim no longer pending) and `cancel()` (nothing pending; shared by every `Governed` contract, so
  `Treasury` and `MarketCalendar` too) return without a revert, and `tighten` replaces an argument looser than what stands
  without a revert (it reverts `NotTighter` only on a path never set). A wrong nonce, GUID or argument therefore passes
  silently: read the events (`HoldPlaced`, `ClaimCancelled`, `DelaySet`). A hold is still never renewed.
- **The breaker window counts cancelled claims.** A cancel refunds nothing (like the inbound limit), so a B lowered by
  `tighten` may trip the path at once on claims the Safe has already cancelled.
- **A void is by hash on every path and nonce; a replay is DROPPED per nonce (changed in wave 5b).** A forged REPLAY of
  an honest (GUID, message) at another nonce has the honest message's hash, so voiding it would refuse the honest one too.
  The response is `hold` the forged nonce, then RELEASE that nonce with payload hash 0, a DROP: only the held payload is
  refused at that nonce, for good, and the honest peer's next message verified there runs (as a claim, since the nonce
  was held) with no further Safe act; the honest twin at its own nonce mints at once when it fits. The RELEASE must be
  proposed within 24 h of the hold (72 h less the 48 h timelock) with the proposal slot free; if the hold ends first the
  replay runs as a claim, to be cancelled within D (`test/unit/AuditW5BridgeVoidReplay.t.sol`). RELEASE(0) is a new
  meaning of RELEASE: the watcher and the Safe's procedure must use it for a replay. (Before wave 5b the procedure was a
  RELEASE to a junk hash, which bound the nonce to the junk and left the next honest message there waiting for another
  48 h RELEASE.)
- **31 constant getters are internal.** To fit EIP-170, the 15 governance kind constants (SET_PATH ... SET_DELAY) and 16
  other constants nothing outside reads (MIN_WINDOW, MAX_WINDOW, MIN_AMOUNT, MAX_RECEIVE_GRACE, SHARED_DECIMALS,
  MAX_FEE_BPS, MIN_CONFIRMATIONS_FROM_ETHEREUM, ETHEREUM_EID, INSTANT_WINDOW, BREAKER_DAYS, CONVERSION,
  MIN_CONFIRMATIONS_FROM_OTHER, and since wave 5b HOLD_TIME, MIN_DELAY, MAX_DELAY, MAX_LIMIT) have no public getter (the
  token check `_accepted` is the bridge's only inline assembly); integrations use the literal kinds (1-15, listed in the NatSpec).
  `sharedDecimals()` still answers. Enforced `lzReceive` gas stays 250,000 (worst measured under solc 198,721 since wave
  5b, was 192,299; the first message after `SET_BRIDGE`, which reads `bridge()`, starts the meter and queues, 157,537;
  about 659,621 at the published Glamsterdam prices, so the Safe raises it before that fork).

Stock tokens:
- **Dead shares.** The first deposit into a never-used `StockVault` mints `DEAD_SHARES` (10^12, 10^6 wei of stock at the
  opening rate) to `0x…dEaD`, paid by that depositor; the supply never falls below it again. An EMPTIED vault (dead
  shares only) restarts exactly like a never-used one: the restarting depositor pays the dead shares again (they are
  re-backed, none minted), and a restart under 10^6 + 1 wei reverts `NoShares`. (changed before wave 5b: a 1 wei deposit
  into an emptied vault pinned its share rate at 10^-6 of the opening rate.) The dead shares are a holder
  like any other: they keep DEAD_SHARES / supply of a forfeited reissue (about 10^-14 for real positions).
- **Write-off needs chained readings.** `writeOff` arms at the first worthless reading; readings at most `WRITEOFF_STEP`
  (15 min) apart write the type off at the first reading at or after `worthlessSince + WRITEOFF_DELAY` (1 h); a longer
  gap re-arms (one more hour). A reissue that lasts under `WRITEOFF_STEP` between two readings stays unseen. Keepers read
  a worthless type every <= 10 minutes (`worthlessSince` and `worthlessLast` are public). A Pulse grace holds the seizing
  reading and records nothing, so a grace running about 15 minutes past the hour re-arms.
- **Worthless means under 10^-6.** `StockVault.worthless()` is true while the vault holds under 1/10^6 of the stock its
  shares claim; such a type is unpriced (no new debt, liquidation or take) and can only be written off, and a write-off
  seizes a position whose custody holds less than that. A donation of at least 10^-6 of the claim keeps a hollowed type
  priced at that value, on the liquidation path: the griefing costs that donation.
- **Stock RateFeeds are uncapped.** A stock type's share rate follows the vault's live rate (`RateFeed.UNCAPPED`): on a
  `StockVault` nothing but a reissue or a forfeit moves the rate (true since wave 5b's restart fix; before it, a 1 wei
  restart of an emptied vault also moved it), so the growth cap protected nothing and withheld a
  forfeited reissue from the holders who stayed. A deploy-config choice, not a contract change.
- **Every stock type's max age is 6 days (since wave 5b; was SGOV only, the other 8 at 25 h).** Measured on 4663: the
  price feeds' heartbeat is a 24 h timer that fires only inside Robinhood's 24/5 session (20:00 New York on the eve of a
  trading day to 20:00 on it), plus a print when that session opens, never over a weekend or holiday, so a quiet
  ticker's standing answer before a closure is at worst the eve's 20:00 print (deviation prints only shorten ages). A
  calendar walk of that schedule over the config calendar 2026-11-20..2027-12-31 gives a worst in-session age with one
  heartbeat missed of 115.9 h (Mon 2026-12-28 15:55, priced from Wed 12-23 20:00: the Monday after the Christmas Friday;
  New Year, Good Friday, July 5 and Labor Day 2027 have the same shape); measured 2026-06-21..11-20: SGOV 115.9 h, SPY
  100.7 h, AAPL 70.4 h. At 25 h a quiet ticker was unpriced all Monday after a missed Sunday heartbeat. `STOCK_MAX_AGE`
  6 days (144 h) clears the one-missed worst by 28 h, more than a heartbeat; two missed (139.9 h) still price. TRADE-OFF:
  max age only detects a DEAD feed (a live one is held within 0.5% by its deviation trigger), and a dead feed prices up
  to 6 days on every ticker. Max age is therefore not the dead-feed control: the keeper's per-ticker calendar-time
  silence alert (critical well before 6 days) is; on a volatile ticker (MSTR, CRCL, TSLA) an unalerted dead feed could
  miss a move beyond the mat's buffer. `CL_MAX_AGE` (25 h) stays for the non-stock feeds (the peg quote feed and the
  other Chainlink nodes).

### What changed since the structure-pass snapshot (3756d88)

See "Wave 8b fixes" at the top.

### What changed since the goal-audit-2 fixes snapshot (71c3edf)

See "Structure pass" and "Bridge re-proposal fix" at the top.

### What changed since the goal-audit-2 snapshot (619ffff)

See "Goal-audit-2 fixes" at the top.

### What changed since the goal-audit snapshot (ff1c192)

See "Goal-audit fixes" at the top (the twelfth commit) and "Goal audit 2" (the thirteenth: its framing sheets and the
harvest fixes found while framing it).

### What changed since the wave-7 snapshot (ab136ba)

The eleventh commit of this repository: see "Goal audit" at the top (every change by area). Removed from the snapshot: the
wave-7 stock oracle's tests (`StockOracle{MedianClose,MondayGap,OpenPrint,RecoveryCrossing,RiseHold,SoftLine,
W7Recheckpoint}`, `FixReview2StockMedian`) and the `CRCL24` / `MSTR24` fixtures. New: the goal's framing sheets
(`audit/goal/*.md`), the tests `AuditW7Judge*`, `AuditS12*`, `FR*`, `FramingR1StableExit`, `FixReviewW7House`,
`test/utils/ReachGate.sol`, and the mutation runner and lists `test/fixtures/{mutlib.py,mutlib_selftest.py,core,bridge,
house-backstop,reach-gate}`.

### What changed since the wave-6 snapshot (5719b27)

The tenth commit of this repository: see "Wave 7" at the top (every change by panel, each with the property it is for).
Removed from the snapshot: `script/house/{Deploy,DeployBeta,DeployChain,DeployRobinhood}.s.sol` (old house deploy scripts
that wired the Ledger before `wireNotes`; `script/house/deploy/*` stays). New: `script/launch/FlGate.sol` and the tests
`AuditW6Judge*`, `FixReview*`, `FramingR1HubBrake`, `FixedLoansDecision14`, `StockOracle{MedianClose,MondayGap,SoftLine,
RiseHold,RecoveryCrossing,OpenPrint,W7Recheckpoint}`, `StocksConfigRules`; the stock-oracle fixtures were regenerated.

### What changed since the wave-5b snapshot (07b1a00)

The ninth commit of this repository is the day-1 build (see "Day 1"). Briefly: the core was stripped to blue chips and
its swarm, depth, seat, stock, edge-sleeve, Allocator and PEG mechanisms moved with the audited code into `src/house/`
(an exotic hub spoke); new `src/hub/` (MinterHub), `src/peg/StableModule.sol` + `ERC4626Adapter.sol`, a fee-only
`PegHook`, `src/spokes/FixedLoans.sol`, `src/morpho/` + `src/stocks/StockOracle.sol` / `MarketCalendar2.sol` (not in
wave 6); `ImdUSD` minters are Ledger, hub and one bridge, with an immutable `lzEndpoint`; the bridge serves several
paths, declared in `script/LzPaths.sol` (a star on Ethereum), with launch values raised per path; Base is a third
chain; the compiler is solc 0.8.38 (v4-core's `PoolManager.sol` pragma widened to `^0.8.26`, lib/v4-core/PROVENANCE.md).
Removed from the snapshot with the old layout: `script/launch/Safe4663.s.sol` (the Safe on 4663 is now created by the
launch tooling, not public). Every fix from two internal reviews and from the framing reviews before wave 6 is in, each
with a test (`AuditD1*`, `AuditW6*`, `ConfirmR*`; mutation checks under `test/fixtures/*/mutants.py`).

### What changed since the seventh commit (0a471c8)

For the re-check: the eighth commit of this repository is the whole delta, from a second review before wave 5b. Bridge:
`SET_BRIDGE` is a reopening too. A path's instant meter that has not started counts as EMPTY, and it STARTS, empty, at the
first act or message after the token's `bridge()` names this bridge (`_accepted`, a 4-byte staticcall in assembly; a
token without `bridge()` counts as accepted); until then every inbound message queues and its claim reverts in the mint.
RELEASE with payload hash 0 is a DROP (`until = 2`): only the held payload is refused at that nonce, any other verified
there runs as a claim. The void sweep is per nonce (header and `voidPayload` NatSpec). HOLD_TIME, MIN_DELAY, MAX_DELAY and
MAX_LIMIT made internal (31 in all) for EIP-170. `BridgeBatch.s.sol`: file B2 pauses the path in the same Safe
transaction before the path BATCH (and requires it paused in the simulation); new file B3 (`BridgeBatch.open()`) proposes
UNPAUSE and refuses unless `SET_BRIDGE` has applied on that chain, the path is set and paused, and `LAUNCH_SWEEP_DONE=yes`.
Stocks: `RobinhoodConfig.STOCK_MAX_AGE` 6 days for every stock type (the calendar walk above). Tests:
`AuditW5BridgeLaunchOrder` (either order of `SET_BRIDGE` and the path, fuzzed over the gap), the rewritten
`AuditW5BridgeVoidReplay` (the drop, and the honest peer's next message at the forged nonce), `AuditW5bStockMaxAge`
(every holiday shape to 2027 with the reopening heartbeat missed, and maxAge over the one-missed worst by at least 24 h),
`test/invariant/BridgeInvariants.t.sol` (the 4663 token is not the bridge's minter at the start; `setBridge` and a DROP
are handler actions), and on the real EndpointV2 the first message after `SET_BRIDGE`
(`test_fork_lzReceiveGasFirstMessageAfterSetBridge`); the bridge test harnesses start from a path that has run for a
day; the dead-feed tests wait a full week. Each new property test fails on 0a471c8.

### What changed since the sixth commit (4fa4530)

For the re-check: the seventh commit of this repository is the whole delta, from a review of the wave-5 fixes before
wave 5b. Bridge: the unblock CLASS, derived from `lzReceive`'s revert reasons. At the path level every timelocked act
that lifts a block restarts the instant allowance empty: UNPAUSE, ANY SET_PATH on a set path (replacing the peer /
inbound-limit comparison; a shortened inbound window and an outbound-only change included), a SET_DELAY raising C. At
the payload level a payload the Safe blocked always queues for D when it runs: a held nonce at its expiry or RELEASE
(`until != 0`), and a payload UNVOIDed (new internal `unvoided[hash]`, set by UNVOID). The VOID SWEEP before any
reopening is documented as the incident rule in `ImdBridge`'s header, with the loss bound above. Stocks: an emptied
`StockVault` restarts like a never-used one (`previewDeposit`/`previewMint` charge `DEAD_SHARES` whenever supply <=
`DEAD_SHARES`); every stock type's max age 5 days (`RobinhoodConfig.STOCK_MAX_AGE`). Tests:
`AuditW5BridgeUnblockClass` (fuzz over six unblocking routes), `AuditW5BridgeIncidentBound` (the bound with and without
the sweep), `test/invariant/BridgeInvariants.t.sol` (`invariant_unblockedPacketWithinTheRate` replaces
`invariant_reopeningStartsEmpty`: a packet is "unblocked" when the harness finds a packet that reverted executable,
whatever act or time did it; new handler actions for voids, holds, UNVOID, RELEASE, UNPAUSE and window changes),
`AuditW5bStockMaxAge`, and the restart cases in `AuditW5StockFirstMint` (the share RATE, not only the value) and
`AuditW4StockVault`; held and unvoided payloads now run as claims in `BridgeHold`, `AuditW4BridgeNilifyReverify` and
`test/fork/AuditW4BridgeEndpoint.t.sol`; the `RobinhoodStocks` auction fork tests size their debt from the fork block's
SPY answer (they no longer depend on the market); `lzReceive` gas comments updated. Each new property test fails on
4fa4530.

### What changed since the fifth public audit (422a337)

For the re-check: the sixth commit of this repository is the whole delta. Price (wave-5 price panel: 1 high, 2 medium,
1 low): the twin rule counts the attested median at most `TWIN_STEP` (one allowance) under the stored median
(`Pricer`); `PricerOracle` reports a value only one leg shows above `median x (1 + skew)` as unpriced, returning the
refused quote's `(low, high, false)`, and `Backstop.retire` refuses while the type has any price (`StillPriced`);
`SwarmFeed` bounds each step by the epoch's stored range as well as its anchor (`_epochLow`/`_epochHigh`, new view
`epochRange()`; `followOf` mirrors it); `RateFeed.proven()`/`converged()` read the rate source too. Then the price
leaves never widen after a silence (`SwarmPricePolicy._staleMultiple() = 1`). Bridge (wave-5 bridge panel: 2 medium,
6 low): `tighten` clamps each field to the tighter of its argument and what stands, and `Governed.cancel()` does
nothing when nothing is pending; nothing reopens the instant allowance at once (UNPAUSE, a SET_DELAY raising C, and
then a SET_PATH changing the peer or raising the inbound limit restart it empty; one `_meter` helper); the instant meter
is checkpointed on every cap change; a breaker lowered below the window trips the path; UNCANCEL restores a claim once
(a repeat in one BATCH is a no-op); RESET_BREAKER and UNPAUSE only on a paused path; `tighten` refused on a path never
set; `hold` and `cancelClaim` are no-ops on a stale target (errors `AlreadyHeld`, `NotHoldable` removed); the
nonce-scoped response to a replayed payload documented on `voidPayload`; 27 constants made internal for EIP-170.
Stocks (wave-5 stocks panel: 3 medium, 3 low): `StockVault` dead shares; `writeOff` needs readings chained within
`WRITEOFF_STEP` (`worthlessLast`, public) and judges worthlessness by `StockVault.worthless()` (under 10^-6 of the claim)
through the new `IStockCustody` interface; `MarketHoursFeed` reads a worthless custody as frozen (unpriced); stock
RateFeeds uncapped in `RobinhoodConfig`; SGOV max age 5 days; a staged resume adopts a `MarketCalendar` only if it was
seeded from the config's closed days (`StageChain`, and the launch stage check). Each fix has a test named
`AuditW5Bridge*`, `AuditW5Price*` or `AuditW5Stock*` (the judges' proofs, adapted, plus a property test that fails on
`422a337`); the review's cases are in `AuditW5BridgeReopenRoutes`, `AuditW5BridgeIncidentBatch`,
`AuditW5BridgeUnpauseOpen`, `AuditW5StockHollowPriced` and the extended `AuditW5PriceTwinPush`, `AuditW5PriceEpochRange`,
`AuditW5PriceTwinUpValue` and `test/invariant/BridgeInvariants.t.sol` (`invariant_reopeningStartsEmpty`); the fork
suites follow on the real EndpointV2 and the real stocks (`AuditW4BridgeEndpoint`, `BridgeInboundDelayEndpoint`,
`RobinhoodStocks`).

### What changed since the fourth public audit (67eadea)

For the re-check: the fifth commit of this repository is the whole delta. Bridge (wave-4 bridge panel, 2 high, 1 medium,
9 low, 2 info): a path carries value only while both libraries are pinned and hold this OApp's own floor-checked ULN
config (`configured[lib][eid]`; SET_PATH and pins refused otherwise; `send`/`lzReceive` revert `Unconfigured`); a
minimum transfer of 10 imdUSD (`MIN_AMOUNT`), every message metered at no less than it (at most 2 x limit / MIN_AMOUNT
nonces per window); a void is the bridge's
own (`voided[hash]`), never undone by a re-verify, lifted only by UNVOID; endpoint burn/skip checked against EndpointV2's
rules at proposal and application; optional-DVN count NIL accepted and 0 refused; receive-library grace bounded and
UNPAUSE refused while an old library can verify; one SET_PATH/pin per eid in a BATCH and a closed path keeps its
in-flight; an inbound limit lowered only on a paused path; re-pinning the current library refused; `IN_LIMIT` into 4663
10,000 (was 50,000; since back to 50,000 with the inbound delay, below); `Sent`/`Received` carry the path nonce. THE HOLD DESIGN: the guardian is removed (constructor
`(endpoint, token, governor, treasury)`); the instant `nilify` is removed; new governor-instant `hold(srcEid, nonce)`
(72 h, once per nonce) and `voidPayload(hash)`; new timelocked `RELEASE`; `UNPAUSE` may not share a BATCH with a path,
library or config change for that eid. Enforced `lzReceive` gas 250,000 on both paths (`RobinhoodConfig.enforcedOptions`).
Price (wave-4 price panel): the twin rule reads the median's ATTESTED value (`FeedTraits.attested`) when the median is
clamped above it; NHI never widens after a silence (one cap per epoch); the P1 sliding-window bound corrected in
`SwarmFeed`'s header; a trait read that fails below a composite reverts `TraitUnreadable`; `ProductFeed.proven()` needs
one proven input and the other attester-free (and `DeployBase` mirrors it); `ProvenPoolPrice.prove` accepts only the last
`PROVE_WINDOW` (32) blocks. Stocks (wave-4 stocks panel): `MarketHoursFeed` prices the session only from an in-session
answer, or the standing one after `OPEN_GRACE` (5 min); `StockVault` counts `managedAssets` and closes deposits while
impaired; `StockJoin.take` uses the Ledger's own bonus; the auction clock runs on takeable time (`tick`, `TICK_SPAN`);
multiplier freeze keyed on the multiplier itself with `sync()`; `MarketCalendar.closeDay` (instant, close only) and
weekend days refused at propose; `ChainlinkFeed` re-reads decimals; SGOV max age 49 h. 12-07 additions: the Redeemer
respects the Pulse grace; the 4663 IMD line is 0 at genesis (`RobinhoodConfig.imdLineRaise` builds the Safe's raise);
a governor with no code is refused on every 4663 deploy path (`StageCore`); `RobinhoodConfig.GOVERNANCE_SAFE` = the
mainnet Safe's address; `StageChain` (Pulse, ImdBridge and the stock module as resumable deploy steps, shared by
`DeployChain`); the bridge Safe batches (`BridgeBatch.s.sol`, `Safe4663.s.sol`). Each wave-4 fix has a test named
`AuditW4*` (the judges' proofs, adapted, plus a property test that fails on 67eadea); the hold design is tested in
`test/unit/BridgeHold.t.sol` (H1-H4) and `test/invariant/BridgeInvariants.t.sol`; the endpoint facts it relies on are
proven on the real EndpointV2 in `test/fork/AuditW4BridgeEndpoint.t.sol`; the Pulse rule in
`test/unit/RedeemSequencerGrace.t.sol`.

Before wave 5, after the wave-4 fixes. BRIDGE INBOUND DELAY (after Wormhole Governor's large-transfer delay): per
path, an inbound transfer mints at once only within the path's INSTANT CAP (`instantIn`, decaying per day: C + C x t / 1
day over any interval t); anything else is metered against the inbound limit and QUEUED as a claim keyed by its origin's
GUID (`claims[srcEid][guid]`, event `Queued`), claimable by ANYONE for the recipient once the path's delay has run since
it queued (read at claim time), forever (no expiry); `received` counts at claim, `queued` holds what is pending. The Safe
cancels one claim instantly (`cancelClaim`; UNCANCEL restores it, 48 h) or every claim queued since a cutoff in one act
(`tighten(srcEid, cap, delay, breaker, cancelFrom)`, instant, only tighter: lower cap or breaker, longer delay, earlier
cutoff; it bumps the path's settings version); a paused path refuses claims. QUEUE BREAKER: more than B queued on a path
within its 4-UTC-day window trips it (claims stop, nothing lost) until a timelocked RESET_BREAKER (kind 14) naming the
trip; the Safe may also trip it instantly (`tripBreaker`). GOVERNABLE: C, D and B are per path, written at a path's first
SET_PATH (`DEFAULT_INSTANT_CAP` 5,000, `DEFAULT_DELAY` 12 h, `DEFAULT_QUEUE_BREAKER` 50,000) and changed by SET_DELAY
(kind 15, 48 h; names the settings version it was proposed on; also lifts or moves the cutoff); D within [`MIN_DELAY`
1 h, `MAX_DELAY` 7 days]. `MAX_LIMIT` 10,000,000 -> 250,000,000 per window. Path limits 50,000 per day both ways
(`RobinhoodConfig.IN_LIMIT` = `OUT_LIMIT`); the launch BATCH also sets the delay values explicitly
(`RobinhoodConfig.INSTANT_CAP`, `CLAIM_DELAY`, `QUEUE_BREAKER`), and `BridgeBatch` builds its signer text from the
payload. SET_BRIDGE: `ImdUSD.checkBridge` (at propose in `ParametersRules` and at apply in `setBridge`) refuses a
candidate not wired to this chain's imdUSD, EndpointV2, Safe and Treasury. Gas: the enforced 250,000 re-measured with
the real ImdUSD (worst 192,275). Price: NHI bounded per window of time (`SwarmFeed._carriesAnchor`, opted in by the NHI
leaf only). Robinhood: new debt (`LedgerBase._quote` sets `borrowable` false in the grace) and `writeOff`'s seizure wait
out the Pulse grace. Stocks: `StockJoin`'s auction clock runs only while USDG can settle (not paused, not frozen at the
join or the Treasury; unreadable = stopped, `tick` reverts `SettlementUnreadable`); `StockVault` values shares with real
shares only (no virtual offset), rounding against the caller, and an emptied vault restarts its count at the next deposit.
Tests: `AuditW5NhiWindow`, `AuditW5StockUsdgFreeze`, `AuditW5SetBridge`, `AuditW5BorrowGrace`, `AuditW5WriteOffGrace`,
`AuditW5BridgeInboundResponse`, `AuditW5BridgeDelayProps` (D1, D5, D6), `AuditW5BridgeDelayLine`,
`AuditW5BridgeBreakerProps`, `AuditW5BridgeBulkCancel`, `AuditW5BridgeGovernableDelay`, `BridgeInboundDelay`,
`BridgeBreaker`, the extended `test/invariant/BridgeInvariants.t.sol`, the StockVault regressions in
`AuditW4StockVault`, and on the real EndpointV2 `test/fork/BridgeInboundDelayEndpoint.t.sol`; the real-USDG freeze in
`test/fork/RobinhoodStocks.t.sol`. Each property test failed on the code before its change.

### What changed since the third public audit (c64ecee)

For the re-check: the fourth commit of this repository is the whole delta. Wave-3 fixes: the redemption fee base
(`ImdUSD.feeBase()`, 1-hour buckets, used by the Redeemer's ramp and base-rate rise); the seat auction clock does not
count while `SeatFeed` reads 0 (`zeroAtTick`); 13 more token-moving claim selectors refused; a remote feed with no block
clock takes its first value from the deployment only, and one window moves its clock at most `PARENT_SLACK` past the
slow projection; the BATCH propose dry run is one linear pass (it re-ran per item: 17M gas for 8 items, now about 6M);
resume guards (Parameters is wired to one ImdDepth once; a recorded live-pool feed must not be a `ProvenPoolPrice`);
`ProvenPoolPrice.prove` of a block no newer than the held one is a no-op returning the held value (was `NotNewer`);
`Position.version` moved into slot 2 (an open creates 7 slots whatever the risk version); `ParametersRules` and
`LedgerSettlement` deployed separately, before their parents, which check them. PRICE DESIGN C: `SwarmFeed` clamps toward
each attestation instead of rejecting it; the way back (`_returnAnchor` and its memory) is removed; the wide band after
a silence is one step; new views `attested()`, `converged()`, `followOf()`; `FeedTraits` carries `converged` and `proven`
through the composites; in the Pricer a non-converged leg does not agree and, where the spot is proven, `low = agree ?
min : max`; sIMD's spot is the proven pool price (the swarm spot leaf and its product are gone: 23 mainnet feed nodes).
Each wave-3 fix has a test named `AuditW3*` (the auditors' proofs, adapted, plus a property test that fails on the
earlier code); design C is tested in `test/unit/SwarmFeedProperties.t.sol` (P1-P3, P5 and the residual as fuzz and
invariant runs), `test/unit/PricerTwin.t.sol` (P4) and the ported `AuditW1WayBack`, `AuditW2Ratchet` and `AuditW3WayBack`
suites; `test/unit/SwarmFeedGas.t.sol` measures an accepted attestation.

### What changed since the second public audit (5de80a6)

For the re-check: the third commit of this repository is the whole delta. Fixes: `SwarmFeed` way back two epochs deep
with no step bound from the last value, and a remote window's upper bound measured from the first value's fixed origin;
the Allocator's auction keyed on `Backstop.collIn` (arrivals, not the holding an in-kind exit lowers) with a 5% restart
threshold; `ImdUSD.circulating()` = supply before the transaction's first mint or burn; the seat auction clock stops while
ETH/USD is stale; claim rules refuse ERC-4626 redeem/withdraw, burn and burnFrom (the denylist is a packed byte scan);
`retireReserve` governor only; a never-redeemed type's base rate starts at 0.5%; `lowerOtherImdLines` removed;
ADD_DEPTH_SAMPLER and SET_DEPTH_LEG checked at propose as at apply; BATCH dry-run at propose; a resumed stage 4 keeps
recorded samplers and stops if ImdDepth lists others. New: the proven depth reference (`ProvenPoolPrice` + vendored
trie/RLP), 10-token sleeves, and a gas review (one-sided samplers with packed buckets; an open creates 7 storage slots,
not 9). Each fix has a test named `AuditW2*` (the auditors' proofs, adapted and made strict) or sits in the existing
suites; `test/fork/GasPaths.fork.t.sol` and `test/unit/GasSlots.t.sol` measure the gas changes.

### What changed since the first public audit (2875ffb)

For the re-check: the second commit of this repository is the whole delta. Fixes: health and liquidation on the
post-harvest state; `circulating()` held at the outermost flash loan's start; the seat auction clock counts from
max(signed, relayed); the seat figure capped per attestation and `SeatFeed` priced 0 until its first poke; deploy resume
compares every kept piece with the config; USDC/USDS feeds 25 h; malformed BATCH items refused at propose; seat-sale bad
debt covered in the same transaction; bounded way-back and remote clock in `SwarmFeed`; `RateFeed` high-water; instant
lowers that could raise refused; the way back after a silence bounded by 2x the cap from the last value as well as the
cap from the level (bounding it to values between the two instead locked out an honest fall for two hours); `Backstop.deposit` for others only into today's slot; `payNote` waits while bad debt is
booked and `retireReserve` keeps notes' face; ledger premium and risk-version lows; `SET_KEEPER`/`SET_BRIDGE` and a full
sleeve refused at propose; `SeatAccount.sync` refuses the seat and its join; two more approval selectors denied. New: the
rule-driven Allocator actions and the Safe as freezer from genesis. Each fix has a test named `AuditW1*` (the auditors'
proofs, adapted) or sits in the existing suites.

## Reporting findings

Report privately to **admin@imdusd.com**; do not open public issues. Include
the affected contract and function, the impact, and a Foundry test that reproduces it (the suites in `test/unit/` show
the set-up helpers in `test/utils/`).
