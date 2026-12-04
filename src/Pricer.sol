// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {IFeed} from "./interfaces/IFeed.sol";

/// @notice Turns a type's feed pair and depeg breaker into one quote. Stateless.
/// @dev Which price each action uses, and why:
///  - `low  = min(median, spot)`: borrowing, withdrawing and liquidation health. A borrower is measured
///    at the less favourable price.
///  - `high = max(median, spot)`: redemption payout. A redeemer receives collateral at the MORE
///    favourable-to-borrower price, so a spot dip cannot be used to take extra collateral.
///  - When the legs diverge past `skew`, `low` and `high` collapse to the median.
///    Borrowing stops (`borrowable = false`); liquidation continues on the median. The redemption `payout`
///    keeps `max(median, spot)` while the spot is fresh (review liq L3): both legs are
///    oracles there (cbBTC/USD vs BTC/USD), and a stalled median in a rally must not hand the redeemer collateral
///    5%+ below market. A higher payout only shrinks what a redeemer receives, so pushing it cannot pay.
///  - A stale median stops everything except repayment and
///    deposits (`priced = false`). Refusing to act is the only safe answer to not knowing a price (v1).
///  - A depegged stablecoin (pegAggregator below pegFloor) stops borrowing only; it is valued at the
///    reading, never at $1, and stays liquidatable.
///  - `borrow = min(low, cap)`: the price a borrow and a withdrawal that lowers the collateral ratio are measured at.
///    `Parameters.cap` is a governed ceiling (0 = none). Only `borrow` is capped: a charged rate change's premium and a
///    de-risking repay-and-withdraw are measured at `low` (neither is a borrow, so a cap cannot stop a borrower stepping
///    back in the redemption order or reducing risk), liquidation health and liquidation prices use the uncapped `low`,
///    and redemption the uncapped `payout`, so a ceiling below market can only refuse new borrowing; it can never make a
///    position that is healthy at market liquidatable, nor shelter one that is not.
contract Pricer {
    struct Quote {
        uint256 low;
        uint256 high;
        uint256 payout; // redemption price: high, or the fresh higher spot; 0 = do not redeem
        uint256 mat; // 1e18
        bool priced; // median fresh: liquidation, redemption, harvest may use it
        bool borrowable; // priced, legs agree, not depegged: new debt and withdrawals may use it
        uint256 borrow; // min(low, Parameters.cap): the price a borrow and a ratio-lowering withdrawal are measured at
        /// priced, the spot leg fresh and within `skew` of the median. Two readers: the standing bid (failing it
        /// sends a liquidation to the caller path), and a charged rate change, which needs both `borrowable` and `agree`.
        bool agree;
    }

    Parameters public immutable params;

    constructor(Parameters params_) {
        params = params_;
    }

    /// @notice The type's quote at its stored (newest) skew: borrowing, withdrawals, rate changes, redemption's payout (the
    /// harvest prices yield at the position's bound skew, `quoteAt`, as liquidation does).
    function quote(bytes32 ilk) external view returns (Quote memory) {
        return quoteAt(ilk, params.storedRisk(ilk).skew);
    }

    /// @notice The quote a LIQUIDATION of a position on risk version `version` reads (goal audit GLP-1):
    /// the skew is the one its bound record carries (`Parameters.boundRisk`), so a matured skew raise applied by anyone
    /// reaches an open position's liquidation price only after RISK_GRACE, like mat and chop. The borrow side (`quote`) moves
    /// at once: a raised skew can only let more borrowing through, never condemn a position.
    function liqQuote(bytes32 ilk, uint256 version) external view returns (Quote memory) {
        return quoteAt(ilk, params.boundRisk(ilk, version).skew);
    }

    /// @notice The quote with `skew` in place of the stored one (the legs' agreement test is the only reader of skew).
    function quoteAt(bytes32 ilk, uint256 skew) public view returns (Quote memory q) {
        ParametersBase.Config memory c = params.config(ilk);
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        if (c.token == address(0)) return q;

        (uint256 m,) = c.median.latestValue();
        bool medianOk = m != 0 && !c.median.isStale();

        q.mat = r.mat;
        if (!medianOk) return q;

        // One feed in both slots: the median read above is the spot read, and `medianOk` already holds for it.
        bool same = address(c.spot) == address(c.median);
        uint256 s = m;
        if (!same) (s,) = c.spot.latestValue();
        bool spotOk = same || (s != 0 && !c.spot.isStale());
        bool agree = spotOk && Math.mulDiv(m > s ? m - s : s - m, 1e18, m) <= skew;
        if (agree) {
            (q.low, q.high) = (Math.min(m, s), Math.max(m, s));
        } else {
            q.low = q.high = m;
        }
        q.payout = q.high;
        q.agree = agree;
        q.priced = true;
        q.borrowable = agree && !_depegged(c.pegAggregator, r.pegFloor);
        uint256 ceiling = params.cap(ilk);
        q.borrow = ceiling != 0 && ceiling < q.low ? ceiling : q.low;
        if (spotOk && s > m) {
            q.payout = s; // L3: no live leg, so the fresh higher oracle leg sets the payout even past `skew`
        }
    }

    /// @dev True when the stablecoin's Chainlink answer is below the floor, or unreadable.
    function _depegged(address aggregator, uint256 floor) private view returns (bool) {
        if (aggregator == address(0) || floor == 0) return false;
        (bool ok, bytes memory data) = aggregator.staticcall(abi.encodeWithSignature("latestRoundData()"));
        (bool okd, bytes memory dd) = aggregator.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || !okd || data.length < 160 || dd.length < 32) return true;
        (, int256 answer,,,) = abi.decode(data, (uint80, int256, uint256, uint256, uint80));
        uint256 dec = abi.decode(dd, (uint256));
        if (answer <= 0 || dec > 36) return true;
        return uint256(answer) * 10 ** (36 - dec) / 1e18 < floor;
    }
}
