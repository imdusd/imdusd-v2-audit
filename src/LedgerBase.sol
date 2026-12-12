// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ImdUSD} from "./ImdUSD.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {Pricer} from "./Pricer.sol";
import {Join} from "./Join.sol";
import {SortedPositions} from "./SortedPositions.sol";
import {PositionNFT} from "./PositionNFT.sol";
import {ParametersCommon} from "./common/ParametersCommon.sol";
import {LedgerCommon, IPulse, IRateSource, IRevenueMeter} from "./common/LedgerCommon.sol";

/// @dev The minter hub's loss reading (src/hub/MinterHub.sol), found through `token.hub()`.
interface IHubUnbacked {
    function unbacked() external view returns (uint256);
    function exoticUnbacked() external view returns (uint256);
}

interface ISavingsAssets {
    /// @dev The vault's assets less this block's deposits (SavingsVault.settledAssets): the flash-proof uptake figure.
    function settledAssets() external view returns (uint256);
    /// @dev Fold arrivals into the vesting stream (SavingsVault.sync), so vesting starts at arrival.
    function sync() external;
}

/// @notice The core Ledger's own layer over LedgerCommon, shared by the Ledger and its settlement module: interest is minted (the
/// savers' share, the rest to the Treasury), payments burn, unbacked supply brakes new debt, types can be redeemed against, and
/// collateral the Treasury's token refuses is kept as owed.
abstract contract LedgerBase is LedgerCommon {
    using SafeCast for uint256;

    Parameters public immutable params;
    Pricer public immutable pricer;

    address public redeemer;
    /// @notice Collateral held in a Join for the Treasury that the token would not send it (an internal review:
    /// the owed rule): a liquidation's Treasury cut, a marker's chip that fell back to the Treasury, a redemption fee or a
    /// yield harvest whose transfer to the Treasury reverted (the token's issuer blocklisted it, or paused it for it). The
    /// settlement goes through without it; the amount stays in that Join, outside every position, until `payOwed`: anyone
    /// pushes all of it to the Treasury (a retry once the token sends there again), and the Treasury's 48 h payout sends any
    /// part of it to an address the Safe picks. Keyed by the Join (the custody that holds it), not the token.
    mapping(address join => uint256) public owedToTreasury;

    event Redeemed(uint256 indexed id, bytes32 indexed ilk, uint256 debt, uint256 collateral);
    event OwedToTreasury(address indexed join, uint256 amount);
    event OwedPaid(address indexed join, address indexed to, uint256 amount);

    constructor(
        ImdUSD token_,
        Parameters params_,
        Pricer pricer_,
        address treasury_,
        address wirer_,
        IPulse pulse_,
        SortedPositions sorted_,
        PositionNFT nft_
    ) LedgerCommon(token_, address(params_), treasury_, wirer_, pulse_, sorted_, nft_) {
        params = params_;
        pricer = pricer_;
    }

    /// @notice Supply nothing backs: Σ bad debt less the imdUSD the Treasury holds and could burn against it
    /// (`Treasury.coverBadDebt`). The loss absorber of last resort is the holder: the Treasury's other assets reach bad
    /// debt only through a Safe sale. Ops alert on any non-zero reading; the brake acts on it.
    /// Day 1: plus what the minter hub reports unbacked (its spokes' reported and marked losses less its
    /// reserve). The Treasury's balance offsets only this Ledger's own bad debt: core borrowers' interest is not spent on a
    /// spoke's loss automatically. The hub is found through the token, so a loss there brakes new debt here.
    function unbacked() public view returns (uint256) {
        return _uncovered() + IHubUnbacked(token.hub()).unbacked();
    }

    /// @dev Interest goes to the Treasury, less the savers' share to sImdUSD while
    /// the vault has savers. With none, it all goes to the Treasury: nobody would own it. The Treasury's
    /// part is reported to its revenue meter (the fee-note cap).
    function _mintInterest(bytes32 ilk, uint256 amount) internal override {
        (address savings, uint256 share) = params.savingsSplit();
        uint256 toSavings;
        if (share != 0 && IERC20(savings).totalSupply() != 0) {
            // Effective share = min(share, max(SAVINGS_FLOOR, saved / supply)): savers are paid in proportion to how much
            // of the coin they hold, so a small vault does not take most of the interest. Both figures are flash-proof:
            // `saved` is the vault's assets less this block's deposits (a flash mint parked in the
            // vault for the call counts for nothing, and an empty vault stays empty), `supply` is THIS chain's
            // `circulating()`: the supply at this transaction's start, NOT `feeBase()` (a burn one transaction earlier
            // raises the uptake, capped by `share`); bridged-in imdUSD included, other chains' excluded: each chain's vault
            // splits only its own chain's interest.
            uint256 saved = ISavingsAssets(savings).settledAssets();
            uint256 supply = token.circulating();
            uint256 uptake = supply == 0 ? 0 : Math.mulDiv(saved, 1e18, supply);
            if (uptake < SAVINGS_FLOOR) uptake = SAVINGS_FLOOR;
            if (uptake < share) share = uptake;
            if (saved != 0) toSavings = Math.mulDiv(amount, share, 1e18);
            if (toSavings != 0) {
                token.mint(savings, toSavings);
                ISavingsAssets(savings).sync(); // vesting starts at arrival, not at the next deposit
            }
        }
        if (amount > toSavings) {
            uint256 toTreasury = amount - toSavings;
            token.mint(treasury, toTreasury);
            IRevenueMeter(treasury).noteRevenue(ilk, toTreasury);
        }
    }

    function _payDebt(bytes32, address from, uint256 amount) internal override {
        token.burn(from, amount);
    }

    /// @dev F3's brake: new debt stops on every type while `unbacked()` exceeds the governed fraction of the standing
    /// supply (`ImdUSD.feeBase`). Cover (Treasury or anyone burning imdUSD against the hole) releases it.
    /// EXOTIC MARGIN: the hub's part is read less min(exoticMargin, the hub's exotic-row loss,
    /// the hub's part): exotic losses (bounded by the hub's exotic cap) brake the core only past the hub reserve plus the
    /// margin; this Ledger's own bad debt and the non-exotic rows' losses brake as before.
    function _checkBrake() internal view override {
        uint256 u = _uncovered();
        IHubUnbacked hub = IHubUnbacked(token.hub());
        uint256 h = hub.unbacked();
        if (h != 0) {
            uint256 m = params.exoticMargin();
            if (m != 0) {
                uint256 e = hub.exoticUnbacked();
                if (e < m) m = e;
                h = h > m ? h - m : 0;
            }
            u += h;
        }
        if (u == 0) return;
        // Wave-6 hub J3: the supply the brake divides by is `feeBase()` (min of `circulating()` and the lowest supply standing
        // at the start of a minting or burning transaction in the current and previous hour bucket), not `circulating()`: a
        // hub mint (Migrator, stable module) one transaction earlier would otherwise lift the brake for the next transaction
        // and be burned right after, also when it refills a fall inside the bucket (a review before wave 7). Supply counts once it
        // has stood across a bucket boundary (1-2 h); supply that fell counts from the next transaction (braked sooner). A
        // round trip inside ONE transaction (burn + re-mint, repay + re-borrow) leaves no trace; one split over two
        // transactions is a fall that stood and brakes sooner for 1-2 h (claim, the fee-base rule: costs the griefer one upfront fee
        // or the module's exit + mint fees, and the capital).
        uint256 allowed = Math.mulDiv(token.feeBase(), params.unbackedBrake(), 1e18);
        if (u > allowed) revert Braked(u, allowed);
    }

    /// @dev Send `amount` of a Join's collateral to the Treasury; if the token refuses (its issuer blocklisted or paused it for
    /// the Treasury), keep it in the Join as owed (`owedToTreasury`) and go on: no settlement waits on the Treasury's
    /// standing with an issuer (an internal review). A call starved of gas can also land here; nothing is lost
    /// then either, the amount is anyone's `payOwed` away from the Treasury.
    function _toTreasury(Join join, uint256 amount) internal override {
        try join.exit(treasury, amount) {}
        catch {
            owedToTreasury[address(join)] += amount;
            emit OwedToTreasury(address(join), amount);
        }
    }

    // ================================================================ the types' records, as the shared Ledger reads them

    function _cfg(bytes32 ilk) internal view override returns (Cfg memory) {
        ParametersBase.Config memory c = params.config(ilk);
        return Cfg(c.token, c.join, c.yieldRate, c.redeemable, false);
    }

    function _px(Pricer.Quote memory q) internal pure returns (Px memory) {
        return Px(q.low, q.mat, q.borrow, q.priced, q.borrowable, q.agree);
    }

    function _tryQuote(bytes32 ilk) internal view override returns (Px memory q) {
        try pricer.quote(ilk) returns (Pricer.Quote memory got) {
            q = _px(got);
        } catch {}
    }

    function _quoteAt(bytes32 ilk, uint256 skew) internal view override returns (Px memory) {
        return _px(pricer.quoteAt(ilk, skew));
    }

    function _tryQuoteAt(bytes32 ilk, uint256 skew) internal view override returns (Px memory q) {
        try pricer.quoteAt(ilk, skew) returns (Pricer.Quote memory got) {
            q = _px(got);
        } catch {}
    }

    // ================================================================ hooks the core leaves empty

    function _line(bytes32, ParametersCommon.RiskCore memory r) internal pure override returns (uint256) {
        return r.line;
    }

    function _bindMat(ParametersCommon.LiqRisk memory, Px memory) internal pure override {}

    function _auctioned(Cfg memory) internal pure override returns (bool) {
        return false;
    }

    function _checkRoom(bytes32) internal pure override {}

    function _groupCap(bytes32) internal pure override returns (uint8, uint256) {
        return (0, 0);
    }

    function _groupOf(bytes32) internal pure override returns (uint8) {
        return 0;
    }

    function _groupExceeded() internal pure override {}

    function _badDebtMoved() internal pure override {}
}
