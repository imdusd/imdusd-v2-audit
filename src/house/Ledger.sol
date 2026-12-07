// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "../ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {IERC4626Min} from "./interfaces/IERC4626Min.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {Adjust, IHolderJoin} from "./interfaces/IPositions.sol";
import {LedgerBase, IAuctionJoin, IPulse, IRateSource, ISavingsAssets, IRevenueMeter} from "./LedgerBase.sol";
import {LedgerSettlement} from "./LedgerSettlement.sol";
import {IMinterHub} from "../hub/IMinterHub.sol";

/// @dev HOUSE: the Treasury's waterfall (edge sleeve first, then its own imdUSD), run before a loss reaches the hub.
interface IHouseTreasury {
    function coverBadDebt(bytes32 ilk) external;
}

/// @dev HOUSE: the hub's row reads (src/hub/MinterHub.sol) for this spoke's outstanding.
interface IHubRows {
    function indexOf(address spoke) external view returns (uint256);
    function usedOf(uint256 index) external view returns (uint256);
}

/// @notice Positions by id: collateral of one type, debt, a borrower-set rate. Mints and burns imdUSD.
/// The Redeemer and Liquidator act on positions only through the module functions here.
///
/// POSITIONS ARE ACCOUNTS. Each position is an ERC-721 of `nft` (PositionNFT), any number per owner and type, its whole
/// state under its id (a transfer carries the rate, cooldown and premium rate). Ids are counterfactual:
/// `positionId(owner, ilk, salt)` is known before the position exists, so a batch (EIP-5792), a signature or a contract can
/// name it in advance; `open` creates it on first use (for the caller), `PositionNFT.openFor` for a signer. The owner can do anything;
/// an operator only what the owner granted on the NFT (ADD, REPAY, SET_RATE, WITHDRAW / BORROW to the owner, WITHDRAW_ANY /
/// BORROW_ANY to any address). Anyone may add collateral to (`addFor`) or repay (`repayFor`) any position.
/// HOLDER-BOUND TYPES (a join that is its own token: seats). Their units follow the seats' holder, so collateral of such a
/// position comes only from its owner and leaves only to its owner, and a transfer moves the seats (`IHolderJoin`).
///
/// INTEREST. Each position accrues simple interest at its own annual rate on its recorded
/// debt since its last touch. The type keeps `weighted = Σ debt_i * rate_i`, so the interest the whole
/// type has accrued is `weighted * dt` and is minted to the Treasury on every touch without visiting
/// each position (Liquity v2's aggregate pattern). The aggregate rounds UP and each position rounds
/// down, so the type's recorded debt is never below the sum of its positions'.
///
/// SUPPLY (invariant): at rest,
///   token.totalSupply() == Σ ilk.debt + Σ ilk.badDebt + reserveBacked + hub.totalUsed − hub.totalCovered (Σ used − covered)
///                          + bridge.received − bridge.sent   (ImdBridge's cumulative mints and burns on this chain)
/// Every function below moves the two sides together.
///
/// YIELD. For a type with a `yieldRate`, a position with debt pays down that debt from its
/// collateral's yield: on every touch (and on `harvest`) the shares that are pure yield since the last
/// harvest, measured at the CAPPED share rate, move to the Treasury; 1 - yieldFee of their value is
/// credited against the debt. The debt so cancelled is now backed by the Treasury's shares instead of a
/// position, which is `reserveBacked`. A position with no debt keeps its yield (its high-water mark just
/// follows the rate), so no yield is ever taken from a period with nothing to repay.
contract Ledger is LedgerBase {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @notice The settlement module this Ledger delegate-calls (fixed).
    address public immutable settlement;

    error BadSettlement();

    /// @param settlement_ The LedgerSettlement module, deployed beforehand by the deployer for this Ledger's address and its
    /// SortedPositions' (audit wave 3: deployed here it put its whole creation code in this contract's init code). Its
    /// immutables must be this Ledger's: the ones fixed by arguments are checked here; `ledger` and `sorted` depend on this
    /// contract's address, so the deployment checks them (DeployBase), and a module made for another Ledger refuses every
    /// call (`onlyLedger`: DirectCall) and another list refuses its writes (SortedPositions is this Ledger's only).
    constructor(
        ImdUSD token_,
        Parameters params_,
        Pricer pricer_,
        address treasury_,
        address wirer_,
        IPulse pulse_,
        PositionNFT nft_,
        LedgerSettlement settlement_
    )
        LedgerBase(
            token_,
            params_,
            pricer_,
            treasury_,
            wirer_,
            pulse_,
            new SortedPositions(address(this)),
            nft_
        )
    {
        LedgerSettlement m = settlement_;
        if (
            address(m).code.length == 0 || m.token() != token_ || m.params() != params_ || m.pricer() != pricer_
                || m.treasury() != treasury_ || m.wirer() != wirer_ || m.pulse() != pulse_ || m.nft() != nft_
        ) revert BadSettlement();
        settlement = address(m);
    }

    /// @dev HOUSE: no Redeemer (non-redeemable), so the "already wired" flag is the Liquidator itself (the old
    /// flag, `redeemer != 0`, would never set and the wirer could replace the Liquidator). A zero Liquidator is refused.
    function wire(address liquidator_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (liquidator != address(0) || liquidator_ == address(0)) revert AlreadyWired();
        if (nft.ledger() != address(this)) revert Unauthorized(); // the NFT must be bound to this Ledger first
        liquidator = liquidator_;
    }

    // ================================================================ positions

    /// @notice The id of `owner`'s position number `salt` in `ilk`, before or after it exists.
    function positionId(address owner, bytes32 ilk, uint256 salt) public pure returns (uint256) {
        return uint256(keccak256(abi.encode(owner, ilk, salt)));
    }

    /// @notice Open your position `positionId(msg.sender, ilk, salt)` if it does not exist yet, then change it by `a`.
    /// On an existing id (even one you no longer own) it is `adjust`.
    function open(bytes32 ilk, uint256 salt, Adjust calldata a) external nonReentrant returns (uint256 id) {
        id = _create(msg.sender, ilk, salt);
        _adjust(id, a, msg.sender, false);
    }

    /// @notice Change a position: as its owner, or as an operator with the rights the change needs.
    function adjust(uint256 id, Adjust calldata a) external nonReentrant {
        _adjust(id, a, msg.sender, false);
    }

    /// @notice PositionNFT only, after verifying the owner's signature (`openFor`, `borrowFor`): change position `id` (or,
    /// with `id == 0`, `owner`'s position `positionId(owner, ilk, salt)`, created if new) by `a` on `actor`'s funds. The
    /// signature covers the change, so no rights are needed; the owner must own the position.
    function execute(address owner, bytes32 ilk, uint256 salt, uint256 id, Adjust calldata a, address actor)
        external
        nonReentrant
        returns (uint256)
    {
        if (msg.sender != address(nft)) revert Unauthorized();
        if (id == 0) id = _create(owner, ilk, salt);
        if (nft.ownerOf(id) != owner) revert NotOwner();
        _adjust(id, a, actor, true);
        return id;
    }

    /// @notice Add collateral to any position (anyone may make a position safer). Not on holder-bound types.
    function addFor(uint256 id, uint256 amount, bool viaAsset) external nonReentrant {
        Adjust memory a;
        a.dCollateral = amount.toInt256();
        a.viaAsset = viaAsset;
        _adjust(id, a, msg.sender, true);
    }

    /// @notice Repay someone else's debt (anyone may make a position safer).
    function repayFor(uint256 id, uint256 amount) external nonReentrant {
        Adjust memory a;
        // Any amount at or above int256 max means "all of it"; the repayment clamps to the debt in _adjust
        a.dDebt = amount >= uint256(type(int256).max) ? -type(int256).max : -amount.toInt256();
        _adjust(id, a, msg.sender, true);
    }

    /// @notice Change a position's rate (its owner, or an operator with SET_RATE). A change within RATE_COOLDOWN of this
    /// position's last change adds RATE_COOLDOWN of interest at the old rate to the debt (only the owner may pay it); after
    /// the cooldown it is free. The cooldown is per id: a fresh position is not bound by it (see RATE_COOLDOWN)
    /// (LedgerSettlement.setRate: moved out for size, audit wave 1).
    function setRate(uint256, uint64, uint256, uint256) external {
        _settle();
    }

    /// @notice Harvest yield into debt for a batch of positions of one type. Permissionless; also runs on every touch.
    function harvest(bytes32 ilk, uint256[] calldata ids) external nonReentrant {
        ParametersBase.Config memory c = _config(ilk);
        if (c.yieldRate == address(0)) revert NotYieldBearing();
        Pricer.Quote memory q = _quote(ilk);
        IlkState storage s = ilkState[ilk];
        _accrue(ilk, s);
        for (uint256 i; i < ids.length; ++i) {
            if (ilkOf(ids[i]) != ilk) revert WrongType();
            Position storage p = _positions[ids[i]];
            uint256 debt = _debtOf(p);
            uint256 oldDebt = p.debt;
            uint256 newDebt = _harvest(ilk, ids[i], c, q, s, p, debt);
            if (newDebt != debt) {
                _record(s, p, oldDebt, p.rate, newDebt, p.rate);
                if (c.redeemable) _relist(ilk, ids[i], oldDebt != 0, newDebt != 0, false, 0, 0);
            }
        }
    }

    /// @notice PositionNFT only: a position changed hands. Holder-bound custody (seats) moves with it, and no position can
    /// change hands in the middle of a Ledger call.
    function onTransfer(uint256 id, address from, address to) external nonReentrant {
        if (msg.sender != address(nft)) revert Unauthorized();
        ParametersBase.Config memory c = params.config(ilkOf(id));
        if (c.token == c.join) IHolderJoin(c.join).onPositionTransfer(from, to, _positions[id].collateral);
    }

    /// @dev One change to position `id` by `actor`. `authorized`: a signature by the owner covers it (openFor, borrowFor),
    /// or the change only makes the position safer (addFor, repayFor); otherwise the actor is the owner or holds the rights.
    function _adjust(uint256 id, Adjust memory a, address actor, bool authorized) private {
        bytes32 ilk = _ilkOf(id);
        address owner = nft.ownerOf(id);
        address to = a.to == address(0) ? owner : a.to;
        ParametersBase.Config memory c = _config(ilk);
        bool self = actor == owner || authorized;
        if (!self) nft.checkRights(id, actor, _rightsFor(a, to == owner));
        // Holder-bound units (seats) belong to their holder: in only from the owner, out only to the owner.
        if (c.token == c.join && ((a.dCollateral > 0 && actor != owner) || (a.dCollateral < 0 && to != owner))) {
            revert HolderBound();
        }
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        // Read only by the harvest (yield types) and by the health check below: a deposit or a repay on another type needs no price.
        Pricer.Quote memory q;
        if (c.yieldRate != address(0) || a.dDebt > 0 || a.dCollateral < 0) q = _quote(ilk);
        Position storage p = _positions[id];
        IlkState storage s = ilkState[ilk];

        _accrue(ilk, s);
        // Listed in the redemption order exactly while the RECORDED debt is non-zero: read it before the
        // harvest, which may pay the debt off entirely.
        uint256 oldDebt = p.debt;
        uint64 oldRate = p.rate;
        uint256 debt = _harvest(ilk, id, c, q, s, p, _debtOf(p));
        bool hadDebt = debt != 0;

        // collateral in
        if (a.dCollateral > 0) {
            uint256 amount = uint256(a.dCollateral);
            if (a.viaAsset) {
                IERC20(IERC4626Min(c.token).asset()).safeTransferFrom(actor, c.join, amount);
                amount = Join(c.join).wrap(amount);
            } else {
                IERC20(c.token).safeTransferFrom(actor, c.join, amount);
            }
            if (c.yieldRate != address(0)) _blendMark(c.yieldRate, p, amount);
            p.collateral += amount.toUint128();
            s.collateral += amount.toUint128();
        }

        // debt
        if (a.dDebt > 0) {
            uint256 amount = uint256(a.dDebt);
            // F1 (Liquity v2): every debt increase pays RATE_COOLDOWN of interest on the amount at the TYPE'S average rate,
            // read before this borrow; on an empty type, at the borrower's own rate. A rate drop through a fresh position
            // (repay, move the collateral, reborrow lower) therefore costs 7 days at the market's average rate, not at the old
            // rate; on a type where the borrower is (nearly) alone that average is the new rate he chose.
            {
                uint256 fee = _upfrontFee(s, amount, hadDebt ? p.rate : a.rate, _debtOf(p) - debt);
                if (fee > a.maxUpfrontFee) revert UpfrontFeeTooHigh(fee);
                if (fee != 0) {
                    debt += fee;
                    s.debt += fee.toUint128();
                    _mintInterest(ilk, fee); // line + health are checked below, with the borrow
                    emit UpfrontFee(id, ilk, fee);
                }
            }
            if (hadDebt) {
                // Goal-2 XRR-1 (the core's GLP-7): new debt is never issued below the floor in force. A position
                // under a raised floor is moved to it when it borrows more (no premium, the cooldown untouched: the `lift`
                // rule); an untouched position keeps its rate until `lift` or its next borrow.
                if (p.rate < r.rateFloor) {
                    p.rate = r.rateFloor;
                    emit RateSet(id, ilk, r.rateFloor, 0);
                }
            } else {
                if (a.rate < r.rateFloor || a.rate > MAX_RATE) revert RateOutOfRange();
                // Reopening: the kept rate (0 if the position never had debt, or was liquidated) is the "old rate" of
                // setRate. Another rate inside the cooldown is a charged change (either direction): the old rate
                // becomes `premiumRate` and the cooldown restarts; after the cooldown the change is free and leaves none.
                if (a.rate != oldRate) {
                    // Choosing the rate is a rate change: an operator needs SET_RATE for it too.
                    if (!self) nft.checkRights(id, actor, RIGHT_SET_RATE);
                    bool charged = oldRate != 0 && block.timestamp < p.lastRateChange + RATE_COOLDOWN;
                    p.premiumRate = charged ? (p.premiumRate != 0 ? p.premiumRate : oldRate) : 0; // first of a chain
                    p.lastRateChange = uint40(block.timestamp);
                }
                p.rate = a.rate;
            }
            // C2: every debt added inside the cooldown of a charged rate change (a reopen or a top-up alike) pays
            // RATE_COOLDOWN of interest on it at the rate before that change, so a dust reopen followed by a top-up,
            // or a repay-to-zero and same-rate reopen, costs what one reopen of the whole amount does.
            uint256 premium;
            if (p.premiumRate != 0 && block.timestamp < p.lastRateChange + RATE_COOLDOWN) {
                premium = _premium(amount, p.premiumRate);
            }
            if (premium != 0) {
                debt += premium;
                s.debt += premium.toUint128();
                _mintInterest(ilk, premium); // line + health are checked below, with the borrow
                emit RateSet(id, ilk, p.rate, premium);
            }
            debt += amount;
            s.debt += amount.toUint128();
            // F3: bad debt keeps its room in the type's line (a hole never re-lends), and new debt stops on every type
            // while the system's unbacked supply is past the brake.
            if (uint256(s.debt) + s.badDebt > params.risk(ilk).line) revert CeilingExceeded(); // `r` is the stored risk: the depth rule binds here
            _checkLines(ilk);
            _checkEdge(ilk);
            _checkBrake();
            _hub().mint(to, amount); // HOUSE: the only hub mint (B2); over the cap or frozen, only this borrow fails
        } else if (a.dDebt < 0) {
            uint256 amount = uint256(-a.dDebt);
            if (amount > debt) amount = debt; // repay-all clamps (no race with accrual or a 1-wei repayFor)
            debt -= amount;
            s.debt -= amount.toUint128();
            _collect(ilk, actor, amount);
        }
        // Only a call that moves debt is held to the minimum: harvested yield may legitimately leave a
        // position under dust, and its owner must still be able to add collateral.
        if (a.dDebt != 0 && debt != 0 && debt < r.dust) revert DustDebt();

        // collateral out
        if (a.dCollateral < 0) {
            uint256 amount = uint256(-a.dCollateral);
            if (amount > p.collateral) revert InsufficientCollateral();
            p.collateral -= amount.toUint128();
            s.collateral -= amount.toUint128();
            if (a.viaAsset) Join(c.join).unwrap(to, amount);
            else Join(c.join).exit(to, amount);
        }

        // Anything that could make the position less safe is measured at the borrow price (low, under the type's cap);
        // A withdrawal that repays enough not to lower the ratio is de-risking, and the cap does not stop it.
        if (debt != 0 && (a.dDebt > 0 || a.dCollateral < 0)) {
            if (!q.borrowable) revert NotPriced();
            if (!_healthy(p.collateral, debt, _adjustPrice(a, p.collateral, debt, q), q.mat)) revert Unhealthy();
            // A risk-increasing action rebinds to the newest version; a de-risking repay-and-withdraw does not (audit wave 1: it
            // bound the position to a version still in its grace, while an untouched one kept the week to repair).
            if (!_deRisking(a, p.collateral, debt)) p.version = uint32(params.riskVersion(ilk));
        }

        _record(s, p, oldDebt, oldRate, debt, p.rate);
        if (c.redeemable) _relist(ilk, id, oldDebt != 0, debt != 0, p.rate != oldRate, a.prevHint, a.nextHint);
        // A borrower who heals the position must not stay for sale at the old auction's decayed price if it dips again. The
        // join's `cancel` refuses unless the position is healthy, so a repayment that leaves it unhealthy cannot reset the sale.
        if (c.auction && (a.dDebt < 0 || a.dCollateral > 0)) {
            try IAuctionJoin(c.join).cancel(id) {} catch {}
        }
        emit Adjusted(id, ilk, a.dCollateral, a.dDebt, debt);
    }

    /// @dev The price an adjust is measured at, from the position's state after it: the cap applies unless the call only
    /// shrinks the position (repays and withdraws) and leaves collateral/debt no lower than before.
    function _adjustPrice(Adjust memory a, uint256 collateral, uint256 debt, Pricer.Quote memory q)
        private
        pure
        returns (uint256)
    {
        return _deRisking(a, collateral, debt) ? q.low : q.borrow;
    }

    /// @dev A repay-and-withdraw that does not lower the collateral ratio.
    function _deRisking(Adjust memory a, uint256 collateral, uint256 debt) private pure returns (bool) {
        if (a.dDebt >= 0 || a.dCollateral >= 0) return false;
        uint256 before = collateral + uint256(-a.dCollateral);
        return collateral * (debt + uint256(-a.dDebt)) >= before * debt;
    }

    /// @dev The rights an operator needs for `a`; withdrawals and borrows to the owner need the narrower right.
    function _rightsFor(Adjust memory a, bool toOwner) private pure returns (uint8 need) {
        if (a.dCollateral > 0) need |= RIGHT_ADD;
        if (a.dCollateral < 0) need |= toOwner ? RIGHT_WITHDRAW : RIGHT_WITHDRAW_ANY;
        if (a.dDebt > 0) need |= toOwner ? RIGHT_BORROW : RIGHT_BORROW_ANY;
        if (a.dDebt < 0) need |= RIGHT_REPAY;
    }

    /// @dev Create `positionId(owner, ilk, salt)` if it does not exist yet.
    function _create(address owner, bytes32 ilk, uint256 salt) private returns (uint256 id) {
        id = positionId(owner, ilk, salt);
        if (_positions[id].ilkIndex == 0) {
            _config(ilk);
            uint16 i = _ilkIndex[ilk];
            if (i == 0) {
                _ilkList.push(ilk);
                i = uint16(_ilkList.length);
                _ilkIndex[ilk] = i;
            }
            _positions[id].ilkIndex = i;
            nft.mint(owner, id);
            emit Opened(id, ilk, owner, salt);
        }
    }

    // ================================================================ system

    /// @notice Burn your imdUSD (an allowance to this Ledger) against a type's bad debt. The Treasury's `cover` calls this.
    function cover(bytes32 ilk, uint256 amount) external nonReentrant {
        IlkState storage s = ilkState[ilk];
        if (amount > s.badDebt) amount = s.badDebt;
        s.badDebt -= amount.toUint128();
        totalBadDebt -= amount;
        _burnAgainst(msg.sender, amount);
        _noteOwed(); // goal-2 M05-3: a cover (anyone's) that clears the last bad debt ends the wait
        emit Covered(ilk, amount);
    }

    /// @notice Burn your imdUSD (an allowance to this Ledger) against `reserveBacked` (the reserve's burn path).
    function retire(uint256 amount) external nonReentrant {
        if (amount > reserveBacked) amount = reserveBacked;
        reserveBacked -= amount;
        _burnAgainst(msg.sender, amount);
        emit Retired(amount);
    }

    /// @notice HOUSE (B7): realise a type's bad debt. Permissionless. The edge sleeve covers first, then the
    /// Treasury (`Treasury.coverBadDebt`: a sleeve mid-bid reverts it, so no report can jump the order); what is left leaves
    /// these books into the hub (`hub.reportLoss`: its reserve burns against it, the rest is `hub.unbacked()` and brakes new
    /// debt here, B8). A part above the hub's outstanding is booked interest that was never supply: it is cancelled.
    function reportLoss(bytes32 ilk) external {
        // a review before wave 6: the edge sleeve pays first loss IN KIND only inside this call, where `_report` then
        // clears the bad debt it paid for in the same transaction (or everything reverts together). Outside it, a booked
        // but unreported loss could be paid in kind again on every permissionless coverBadDebt.
        // a review before wave 6: a nested report (a hooked collateral transfer inside the cover) must not clear the outer one's flag:
        // restore the value found on entry.
        uint256 was;
        assembly ("memory-safe") {
            was := tload(T_REPORTING)
            tstore(T_REPORTING, 1)
        }
        IHouseTreasury(treasury).coverBadDebt(ilk);
        assembly ("memory-safe") {
            tstore(T_REPORTING, was)
        }
        _report(ilk);
    }

    /// @notice True only while `reportLoss` runs the cover (the edge sleeve's in-kind leg reads it).
    function reporting() external view returns (bool r) {
        assembly ("memory-safe") {
            r := tload(T_REPORTING)
        }
    }

    function _report(bytes32 ilk) private nonReentrant {
        IlkState storage s = ilkState[ilk];
        uint256 left = s.badDebt;
        if (left == 0) return;
        s.badDebt = 0;
        totalBadDebt -= left;
        uint256 gone = left - _hub().reportLoss(left);
        _cancel(gone);
        _noteOwed(); // goal-2 M05
        emit LossReported(ilk, left, gone);
    }

    /// @dev HOUSE: `cover` and `retire` BURN what they are paid against the hole (no interest is collected from them: a
    /// sleeve's first loss and the Treasury's cover go to the burn, so the waterfall order B7 holds in imdUSD), through
    /// `hub.burn`, at most the hub's outstanding for this spoke. A part above it is booked interest that was never supply:
    /// it is cancelled and not taken from the payer (identity B6).
    /// @notice What a cover or retire can collect now: this spoke's hub outstanding (used less its reported loss). Bad debt
    /// above it is booked interest that was never supply: a cover cancels it (`_cancel`). The edge sleeve's in-kind first loss
    /// is capped by it too (wave-7 panel 3 judge L5).
    function collectable() public view returns (uint256) {
        IMinterHub hub = _hub();
        (uint256 bad,) = hub.lossOf(address(this));
        return IHubRows(address(hub)).usedOf(IHubRows(address(hub)).indexOf(address(this)) - 1) - bad;
    }

    function _burnAgainst(address from, uint256 amount) private {
        uint256 b = Math.min(amount, collectable());
        _cancel(amount - b);
        if (b == 0) return;
        IERC20(address(token)).safeTransferFrom(from, address(this), b);
        _hub().burn(b);
    }

    /// @dev Cancel `x` of booked interest (the Treasury's first, then the edge sleeve's), saturating.
    function _cancel(uint256 x) private {
        uint256 t = Math.min(x, bookedTreasury);
        bookedTreasury -= t;
        bookedEdge -= Math.min(x - t, bookedEdge);
    }

    /// @notice Settle a type's interest into the Treasury. Permissionless.
    function accrue(bytes32 ilk) external nonReentrant {
        _accrue(ilk, ilkState[ilk]);
    }

    // ================================================================ module actions (in LedgerSettlement)

    /// @notice HOUSE (O2, B10): raise a position's rate to its type's floor (LedgerSettlement.lift). Permissionless.
    function lift(uint256) external {
        _settle();
    }

    /// @notice Liquidator: close this position (LedgerSettlement.liquidatePosition).
    function liquidatePosition(uint256, uint256, address, address, bool)
        external
        returns (uint256, uint256, uint256, uint256)
    {
        _settle();
    }

    /// @notice Realise a position whose collateral its issuer has destroyed (LedgerSettlement.writeOff). Permissionless.
    function writeOff(uint256) external {
        _settle();
    }

    /// @dev Run this call in LedgerSettlement on this contract's storage and return (or revert) exactly what it did.
    function _settle() private {
        address m = settlement;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            calldatacopy(ptr, 0, calldatasize())
            let ok := delegatecall(gas(), m, ptr, calldatasize(), 0, 0)
            let n := returndatasize()
            returndatacopy(ptr, 0, n)
            if iszero(ok) { revert(ptr, n) }
            return(ptr, n)
        }
    }

    // ================================================================ views

    /// @notice HOUSE (hub obligation d): this spoke's own estimate of what backs its hub `used`, Σ debt − Σ bad debt. For the
    /// keeper only; never read on chain.
    function assets() external view returns (uint256 a) {
        for (uint256 i; i < _ilkList.length; ++i) a += ilkState[_ilkList[i]].debt;
        return a > totalBadDebt ? a - totalBadDebt : 0;
    }

    /// @notice A position's recorded rate: what SortedPositions orders it by (the list keeps no copy: gas review).
    function rateOf(uint256 id) external view returns (uint64) {
        return _positions[id].rate;
    }

    function position(uint256 id) external view returns (Position memory) {
        return _positions[id];
    }

    /// @notice Current debt including interest accrued since the last touch (before any pending harvest).
    function debtOf(uint256 id) external view returns (uint256) {
        return _debtOf(_positions[id]);
    }

    /// @notice The upfront fee a borrow of `amount` would pay now, for a new position opening at `rate` (an existing
    /// position's own rate only matters on an empty type). Add a margin before passing it as `maxUpfrontFee`.
    function upfrontFeeFor(bytes32 ilk, uint256 amount, uint64 rate) external view returns (uint256) {
        return _upfrontFee(ilkState[ilk], amount, rate, 0);
    }

    /// @notice A type's debt including interest not yet minted.
    function ilkDebt(bytes32 ilk) external view returns (uint256) {
        IlkState storage s = ilkState[ilk];
        return s.debt + Math.mulDiv(s.weighted, block.timestamp - s.lastAccrual, YEAR * 1e18, Math.Rounding.Ceil);
    }

    /// @notice The debt one liquidation of `id` at `price` would repay now: the whole debt on a type that closes
    /// in full, or what restores `mat + targetBuffer`. 0 if already at the target. Measured after the pending harvest, which
    /// the liquidation runs first, with the position's bound record (buffer and dust included: goal audit GLP-3).
    /// Goal audit 2 LRC-2: the debt it CLOSES, repaid + bad: a position worth less than its debt at `price` reads its whole
    /// debt here, while the liquidation repays the collateral's worth and books the rest as bad debt.
    function liquidationNeed(uint256 id, uint256 price) external view returns (uint256) {
        (, ParametersBase.LiqRisk memory lr, bool auction, uint256 collateral, uint256 debt) = _liqView(id);
        return _liquidationNeed(collateral, debt, price, lr.mat, lr.chop, auction ? 0 : lr.buffer, lr.dust);
    }

    /// @notice Liquidation health, at the position's bound risk record (mat, the skew of its price, the yieldFee
    /// of its pending harvest), after that harvest (which the liquidation runs first; every borrower touch runs it before its
    /// own health check too).
    function healthy(uint256 id) external view returns (bool ok, bool priced) {
        (Pricer.Quote memory q, ParametersBase.LiqRisk memory lr,, uint256 collateral, uint256 debt) = _liqView(id);
        return (_healthy(collateral, debt, q.low, lr.mat), q.priced);
    }

    /// @dev What liquidation reads for `id`: the bound record, the quote at its skew, and the position after its pending
    /// harvest at its yieldFee.
    function _liqView(uint256 id)
        private
        view
        returns (Pricer.Quote memory q, ParametersBase.LiqRisk memory lr, bool auction, uint256 collateral, uint256 debt)
    {
        bytes32 ilk = ilkOf(id);
        Position storage p = _positions[id];
        ParametersBase.Config memory c = params.config(ilk);
        (lr, q) = _liqQuote(ilk, p);
        auction = c.auction;
        (collateral, debt) = _afterHarvest(c, lr.yieldFee, q, p);
    }

}
