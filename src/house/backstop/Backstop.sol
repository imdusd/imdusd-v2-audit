// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BackstopCommon} from "../../common/BackstopCommon.sol";
import {IBackstop, IBackstopOracle, ILedgerCover, IBackstopSeller} from "./IBackstop.sol";

/// @title The house's Backstop sleeve: BackstopCommon plus the edge types' first loss, the withdrawal wait and the sale path.
/// @notice Two instances of this contract
/// may exist per chain: `blue` (ETH, BTC, staked stables) and `edge` (sIMD, and later fungible edge types). Seat and stock
/// types sell by Dutch auction: no sleeve can list them (ADD_SLEEVE_ILK refuses an auction type), so they have no standing
/// bid and no first loss, and their bad debt goes to the Treasury. The edge sleeve also burns its
/// imdUSD against edge types' bad debt before the Treasury does (`coverBadDebt`), earns a premium (a share of edge
/// interest, minted here by the Ledger and streamed), and bounds edge lines (`edgeCapacity`).
///
/// ONE CONTRACT PER SLEEVE (not two share classes in one): independent accounting, a share token per risk, a smaller
/// contract and no path by which one sleeve's loss can touch the other's assets.
///
/// WITHDRAWALS. A request held by a first-loss wait stays claimable for CLAIM_WINDOW after the wait ended, however it ended
/// (wave-7 judge L6, goal-2 M05).
///
/// BOOKED LOSSES FIRST. On the edge sleeve, bad debt the Ledger has booked on a listed edge type but nobody has yet
/// covered (`owedBadDebt`) is netted out of the imdUSD used to price conversions, pay exits, bid and size edge lines, up
/// to the room a cover could take. An exit before the cover therefore takes its share of the loss, and a bucket that
/// converts while a loss is booked does not buy into it. While the booked loss EXCEEDS that room (`_lossBlocks`, the
/// Treasury has yet to pay the rest) buckets wait: a conversion would put new money where the next cover burns it. Waiting
/// deposits are not bid room or capacity and can be cancelled in full; they convert once the loss fits the room.
///
/// A cover, like a bid, never spends below MIN_RESIDUE; what it cannot take stays bad debt for the Treasury.
contract Backstop is BackstopCommon, IBackstop {
    using SafeERC20 for IERC20;

    uint256 public constant BOOTSTRAP = 60 days;
    uint256 public constant EDGE_MULTIPLE = 3;
    uint256 public constant MAX_SALE_SLIPPAGE_BPS = 200; // a sale returns >= 98% of the collateral's low price
    uint256 private constant T_SALE = 0x8a3b1f1c4b5e8f6c0d2a7e9b3c5d1f0e2a4b6c8d0e1f3a5b7c9d1e3f5a7b9c05; // sale in progress

    struct Ilk {
        address token; // the collateral a liquidation of this type pays out
        uint64 listedAt;
        uint128 genesisLine; // edge: the bootstrap allowance at listing
        bool on;
    }

    struct Limit {
        uint128 max; // most collateral (raw units) the seller may take at once
        uint128 slope; // refill per second
        uint128 level; // available at `at`
        uint64 at;
    }

    ILedgerCover public immutable ledger;
    bool public immutable edge;

    address public seller;

    mapping(bytes32 ilk => Ilk) public ilks;
    /// @notice Every unit of `token` the standing bid has ever credited: only rises. The Allocator's auction compares it
    /// with the run's start to see new collateral; `coll` cannot tell, since an in-kind exit lowers it (audit wave 2).
    mapping(address token => uint256) public collIn;
    mapping(address token => Limit) public saleLimit;
    /// @notice THE FIRST-LOSS WAIT, at sleeve level (goal-2 M05-1/2/3). A wait is an interval in which
    /// `owedBadDebt()` is non-zero (every withdrawal reverts FirstLossOwed), whatever booked it (a liquidation, a write-off,
    /// a re-listing of a type with bad debt) and whatever ended it (a report, the sleeve's or the Treasury's cover, anyone's
    /// `Ledger.cover`, the Safe's instant disable). Every writer of what `owedBadDebt` reads calls `noteOwed` in the same
    /// transaction (the Ledger after each bad-debt change, this sleeve on listing changes), so the records below are exact.
    /// A wait that began and ended at the same timestamp (a liquidation's own report) held nobody and is not recorded.
    /// `owedSince`: when the wait now open began (0: none open).
    uint64 public owedSince;
    /// @notice The end of the last recorded wait (when `owedBadDebt` returned to 0).
    uint64 public owedEndedAt;
    /// @notice The start of the CHAIN of waits that ends at `owedEndedAt`: waits each beginning less than CLAIM_WINDOW after
    /// the previous one ended run into each other, and the chain keeps the earliest unbroken start. A request is held by the
    /// chain (and may be claimed for CLAIM_WINDOW after `owedEndedAt`) exactly when some wait of the chain overlapped its own
    /// claim period [maturity, maturity + CLAIM_WINDOW): a request still claimable when a wait began, or one that matured
    /// during it, keeps its claim window, and the windows of earlier waits it was held by carry it into the next one. A
    /// request that had lapsed before the chain began is never revived (a lapse takes CLAIM_WINDOW, longer than any gap
    /// inside a chain).
    uint64 public owedStartedAt;
    event BadDebtCovered(bytes32 indexed ilk, uint256 amount);
    event FirstLossInKind(bytes32 indexed ilk, address indexed token, uint256 amount, uint256 value);
    event Sold(address indexed token, uint256 amount, uint256 imdUSDIn);
    event IlkListed(bytes32 indexed ilk, address token, uint256 genesisLine);

    error SaleLimit();
    error SaleShort();
    /// @notice The sleeve's first loss is owed in kind but a held, still-priced token is refused by the oracle (one leg above
    /// the other: a pushed proof, or a genuine rally past `skew` while the median lags): the loss report waits (wave-6 house
    /// J0; a review before wave 7: possibly hours to days, see `coverBadDebt`). Also: a withdrawal while first loss is owed.
    error FirstLossOwed();

    constructor(IERC20 imdUSD_, ILedgerCover ledger_, IBackstopOracle oracle_, bool edge_, string memory name_, string memory symbol_)
        BackstopCommon(imdUSD_, oracle_, name_, symbol_)
    {
        ledger = ledger_;
        edge = edge_;
        imdUSD_.forceApprove(address(ledger_), type(uint256).max); // HOUSE: the Ledger collects bid and cover payments
    }

    // ================================================================ setup

    /// @notice Deployer, once: the Liquidator (bids), Parameters (listing after seal) and the seller (may be zero).
    function wire(address liquidator_, address params_, address seller_) external {
        _wire(liquidator_, params_);
        seller = seller_;
    }

    /// @notice List a type: the deployer before `seal`, then only Parameters. `genesisLine` is the edge bootstrap
    /// allowance (ignored on the blue sleeve). The sale limit bounds the seller per collateral token. A type disabled
    /// earlier may be listed again with the same token (disabling is not final); its listing restarts, `listedAt`
    /// and `genesisLine` included, so a re-listing opens a fresh 60-day bootstrap allowance (a governance power: the
    /// Safe's instant disable plus a 48h ADD_SLEEVE_ILK can keep edge capacity above what vested imdUSD supports).
    /// LISTING RULE (a review before wave 6, governance, not checkable on chain): the edge sleeve lists only collateral tokens
    /// whose `transfer` hands control to nobody (no hooks, callbacks, or upgradeable owner that could add one). Every
    /// reentrancy found in the in-kind leg needed such a token; the guards stay, the rule closes the class. Day 1: sIMD only.
    function addIlk(bytes32 ilk, address token, uint128 genesisLine, uint128 saleMax, uint128 saleSlope) external onlyLister {
        Ilk storage k = ilks[ilk];
        if (!edge) genesisLine = 0;
        if (k.token != address(0)) {
            if (k.on || k.token != token) revert Exists();
            k.on = true;
            k.listedAt = uint64(block.timestamp);
            k.genesisLine = genesisLine;
        } else {
            if (_register(ilk, token)) {
                saleLimit[token] = Limit({max: saleMax, slope: saleSlope, level: saleMax, at: uint64(block.timestamp)});
            }
            ilks[ilk] = Ilk({token: token, listedAt: uint64(block.timestamp), genesisLine: genesisLine, on: true});
        }
        emit IlkListed(ilk, token, genesisLine);
        noteOwed(); // goal-2 M05: a (re-)listed type with booked bad debt opens a wait
    }

    // ================================================================ views

    /// @notice Edge sleeve: bad debt booked on its live types that a cover would take now (0 on the blue sleeve).
    function owedBadDebt() public view returns (uint256 owed) {
        if (!edge) return 0;
        for (uint256 i; i < ilkList.length; ++i) {
            bytes32 ilk = ilkList[i];
            if (!ilks[ilk].on) continue; // a disabled type's losses are the Treasury's (coverBadDebt refuses it)
            (,,,, uint128 bad) = ledger.ilkState(ilk);
            owed += bad;
        }
    }

    /// @notice Vested imdUSD less the booked, uncovered edge bad debt a cover would burn (never below the floor's
    /// residue): the figure conversions, exits, bids and edge lines use (M2). Wave 8b L6: a cover burns at most the hub
    /// outstanding (`collectable()`; the rest is booked interest the report cancels), so only that much is netted.
    function netVested() public view returns (uint256 a) {
        a = vested();
        uint256 f = floor();
        if (a <= f) return a;
        uint256 owed = _burnable();
        a -= Math.min(owed, a - f);
    }

    /// @notice The edge bootstrap allowance for `ilk`: its genesis line, falling linearly to zero over 60 days.
    function bootstrap(bytes32 ilk) public view returns (uint256) {
        Ilk memory k = ilks[ilk];
        uint256 elapsed = block.timestamp - k.listedAt;
        if (elapsed >= BOOTSTRAP) return 0;
        return Math.mulDiv(k.genesisLine, BOOTSTRAP - elapsed, BOOTSTRAP);
    }

    function edgeCapacity(bytes32 ilk, uint256 inAuction) external view returns (uint256) {
        if (!edge || !ilks[ilk].on) return 0;
        uint256 c = Math.max(EDGE_MULTIPLE * netVested(), bootstrap(ilk));
        return c > inAuction ? c - inAuction : 0;
    }

    // ================================================================ edge first loss

    function coverBadDebt(bytes32 ilk) external nonReentrant notInBid returns (uint256 covered) {
        if (!edge || !ilks[ilk].on) revert UnknownIlk();
        sync();
        (,,,, uint128 bad) = ledger.ilkState(ilk);
        uint256 a = vested();
        uint256 f = floor();
        uint256 room = a > f ? a - f : 0;
        uint256 amount = Math.min(bad, room);
        if (amount != 0) {
            uint256 before = imdUSD.balanceOf(address(this));
            ledger.cover(ilk, amount);
            covered = before - imdUSD.balanceOf(address(this));
            if (covered > amount) revert OverRoom();
            tracked -= covered;
            emit BadDebtCovered(ilk, covered);
        }
        // the first loss is the sleeve's in full, not only up to the imdUSD it holds. With no seller, its standing
        // bids turned imdUSD into collateral for good; the rest of the loss is paid IN KIND, collateral worth it at the
        // oracle's low (rounded up), to the house Treasury, which turns it back into imdUSD (a timelocked Safe sale) and
        // covers at the hub. The loss still leaves these books as before (Treasury, then the hub); what changes is that the
        // sleeve's depositors cannot exit with collateral that should have paid it. A token that cannot be priced or sent
        // stays (the hub carries that part, as before).
        // a review before wave 6: what is still owed is the type's bad debt AFTER the cover, re-read: `Ledger.cover` clears the
        // whole amount but collects only up to the hub outstanding (the rest is booked interest it cancels), so `bad - covered`
        // would make the sleeve pay in kind for bad debt its imdUSD already cleared.
        // a review before wave 6: in kind only inside Ledger.reportLoss, which clears the bad debt in the same call; otherwise a
        // booked, unreported loss would be paid in kind again on every call.
        if (!ledger.reporting()) return covered;
        // The wait's end is recorded by the Ledger's `noteOwed` call when the report clears the bad debt (goal-2 M05: one
        // writer for every route that ends a wait, report or cover alike).
        (,,,, uint128 rest_) = ledger.ilkState(ilk);
        uint256 rest = rest_;
        // wave-7 panel 3 judge L5 (P7): in kind only for what a cover would collect (the hub outstanding); bad debt above it is
        // booked interest the report cancels, which nobody bears, so the sleeve's depositors do not pay collateral for it
        uint256 c_ = ledger.collectable();
        if (rest > c_) rest = c_;
        address to = ledger.treasury();
        for (uint256 i; i < tokens.length && rest != 0; ++i) {
            address t = tokens[i];
            uint256 c = coll[t];
            if (c == 0) continue;
            (uint256 low, uint256 high, bool ok) = oracle.priceOf(t);
            // Wave-6 house J0: a HELD token whose type is still priced but which the oracle refuses (the one-leg-above shape
            // a pushed-up proof makes, no key needed) is not skipped: the report waits (Treasury.coverBadDebt reverts
            // EdgeCoverFailed, Ledger.reportLoss reverts, the liquidation still settles with its bad debt booked) until a newer
            // proof brings the legs together. Skipping would pass the sleeve's first loss to the Treasury and the hub for good.
            // A token with no price at all (dead feed, unmapped: low 0) waits too unless retired or dust (HEFL-2 below).
            // A review before wave 7 (CLAIM, a design choice): the same one-leg-above shape also comes from a GENUINE rally past `skew`
            // while the median lags (it moves one TWIN_STEP per epoch), not only from a pushed proof. The report then waits
            // for hours to days: edge-sleeve withdrawals stay locked (`owedBadDebt`), the house brake stays on the booked bad
            // debt, and one such held token blocks the in-kind payment from EVERY other held token, even ones that would cover
            // the loss. A stranger can re-push a proof to prolong the wait, at the pool-manipulation cost each time. The
            // liquidation itself is never blocked (Liquidator `try ledger.reportLoss`).
            // Goal audit HEFL-2: a token with NO price now is no longer skipped as such: whoever held a wait (above) until a
            // leg went stale turned it into the skip, and the first loss passed to the Treasury and the hub for good. It is
            // skipped only when the Safe has retired it (RETIRE_SLEEVE_TOKEN, 48 h; `retire` refuses a priced token) or it is
            // dust at its last good price (the conversions' M4 rules); otherwise the report waits for a price, like a refusal.
            // Wave 8b L5: a refused but PRICED token is judged dust at max(the high just read, lastHigh): `lastHigh` cannot
            // refresh while the refusal stands, so on its own it skipped a material holding as dust.
            if (!ok || low == 0) {
                uint256 ref = high > lastHigh[t] ? high : lastHigh[t];
                if (_stillRetired(t) || Math.mulDiv(c, ref, 1e18) < DUST_VALUE) continue;
                revert FirstLossOwed();
            }
            uint256 give = Math.mulDiv(rest, 1e18, low, Math.Rounding.Ceil);
            if (give > c) give = c;
            if (!_trySend(t, to, give)) continue;
            coll[t] = c - give;
            uint256 value = Math.mulDiv(give, low, 1e18);
            rest = value < rest ? rest - value : 0;
            emit FirstLossInKind(ilk, t, give, value);
        }
    }

    /// @notice Record a change in `owedBadDebt()` (goal-2 M05-1/2/3): open a wait when it rose from 0, close it when it
    /// returned to 0. Permissionless and idempotent: it only writes what it reads now, so a call can never move a wait;
    /// the Ledger calls it after every bad-debt change and this sleeve after every listing change, so no change goes
    /// unrecorded. A wait closed at the timestamp it opened held nobody: dropped. A wait that opens less than CLAIM_WINDOW
    /// after the last one ended joins its chain (keeps `owedStartedAt`); otherwise it starts a new chain.
    function noteOwed() public {
        uint256 since = owedSince;
        if (owedBadDebt() != 0) {
            if (since == 0) owedSince = uint64(block.timestamp);
            return;
        }
        if (since == 0) return;
        owedSince = 0;
        if (since == block.timestamp) return;
        if (since >= uint256(owedEndedAt) + CLAIM_WINDOW) owedStartedAt = uint64(since);
        owedEndedAt = uint64(block.timestamp);
    }

    // ================================================================ sale path (the allocator)

    /// @notice The allowlisted seller takes `amount` of held collateral and must pay at least `minOut` imdUSD (and at
    /// least 98% of its low price) back in the same call. Rate-limited per token.
    function sell(address token, uint256 amount, uint256 minOut, bytes calldata data)
        external
        nonReentrant
        notInBid
        returns (uint256 got)
    {
        if (msg.sender != seller || seller == address(0)) revert Unauthorized();
        if (amount == 0 || amount > coll[token]) revert ZeroAmount();
        Limit storage l = saleLimit[token];
        uint256 level = Math.min(uint256(l.max), uint256(l.level) + uint256(l.slope) * (block.timestamp - l.at));
        if (amount > level) revert SaleLimit();
        l.level = uint128(level - amount);
        l.at = uint64(block.timestamp);
        (uint256 low, uint256 high, bool ok) = oracle.priceOf(token);
        if (!ok) revert BadPrice();
        if (high != 0) lastHigh[token] = high;
        uint256 floorOut = Math.mulDiv(Math.mulDiv(amount, low, 1e18), 10_000 - MAX_SALE_SLIPPAGE_BPS, 10_000);
        sync();
        uint256 before = imdUSD.balanceOf(address(this));
        coll[token] -= amount;
        assembly ("memory-safe") {
            tstore(T_SALE, 1)
        }
        IERC20(token).safeTransfer(msg.sender, amount);
        IBackstopSeller(msg.sender).onBackstopSell(token, amount, data);
        assembly ("memory-safe") {
            tstore(T_SALE, 0)
        }
        got = imdUSD.balanceOf(address(this)) - before;
        if (got < minOut || got < floorOut) revert SaleShort();
        tracked += got; // replaces the collateral's value at once: not an arrival
        emit Sold(token, amount, got);
    }

    // ================================================================ hooks

    function _ilk(bytes32 ilk) internal view override returns (address, bool) {
        Ilk storage k = ilks[ilk];
        return (k.token, k.on);
    }

    function _switchOff(bytes32 ilk) internal override {
        ilks[ilk].on = false;
    }

    /// @dev Goal-2 M05: a disabled type's bad debt is the Treasury's: it no longer holds withdrawals.
    function _listingChanged() internal override {
        noteOwed();
    }

    function _spendable() internal view override returns (uint256) {
        return netVested();
    }

    /// @dev True while booked edge bad debt is more than a cover could take from the pool (a conversion now would be burned).
    function _lossBlocks() internal view override returns (bool) {
        uint256 a = vested();
        uint256 f = floor();
        return _burnable() > (a > f ? a - f : 0);
    }

    /// @dev The booked edge bad debt a cover would burn: at most the hub outstanding (wave 8b L6).
    function _burnable() internal view returns (uint256) {
        uint256 owed = owedBadDebt();
        if (owed == 0) return 0;
        uint256 c = ledger.collectable();
        return owed < c ? owed : c;
    }

    /// @dev A withdrawal waits out a first loss, and is not lapsed by the wait.
    function _claimEnd(uint256 matured) internal view override returns (uint256 end) {
        // a review before wave 6: `netVested` nets a booked first loss from the imdUSD only. While edge bad debt is booked and not
        // yet covered (a report that did not land), a withdrawal waits: anyone's `Ledger.reportLoss(ilk)` takes the first loss
        // (imdUSD, then in kind) first, so no depositor leaves with collateral that owes it.
        if (owedBadDebt() != 0) revert FirstLossOwed();
        // Wave-7 panel 3 judge L6 (C7): a request does not lapse during that wait: one the last chain of waits held may be
        // claimed for a whole CLAIM_WINDOW after the chain ended (the lock is the wait itself, not the wait + a new queue).
        // Held = matured by the chain's end and still claimable when the chain began (goal audit HEFL-1: a request that had
        // lapsed before is not revived); the chain carries a request from one wait into the next (goal-2 M05-1/2/3).
        end = matured + CLAIM_WINDOW;
        uint256 ended = owedEndedAt;
        if (ended >= matured && owedStartedAt < end && ended + CLAIM_WINDOW > end) end = ended + CLAIM_WINDOW;
    }

    function _credited(address token, uint256 received) internal override {
        collIn[token] += received;
    }

    /// @dev L-1: a sale counts what arrives in it, once.
    function _busy() internal view override returns (bool) {
        uint256 inSale;
        assembly ("memory-safe") {
            inSale := tload(T_SALE)
        }
        return inSale != 0 || super._busy();
    }
}
