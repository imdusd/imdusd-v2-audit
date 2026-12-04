// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ParametersBase} from "./ParametersBase.sol";
import {Parameters} from "./Parameters.sol";
import {IFeed} from "./interfaces/IFeed.sol";
import {FeedTraits} from "./feeds/FeedTraits.sol";

/// @notice Turns a type's feed pair, NHI and depeg breaker into one quote. Stateless.
/// @dev Which price each action uses, and why:
///  - `low  = min(median, spot)`: borrowing, withdrawing and liquidation health. A borrower is measured
///    at the less favourable price.
///  - `high = max(median, spot)`: redemption payout. A redeemer receives collateral at the MORE
///    favourable-to-borrower price, so a spot dip cannot be used to take extra collateral.
///  - `payout = max(high, live)`: redemption payout where the type has a `liveSpot`. The live pool
///    price is read in this call, so a rally between attested updates is not paid to the redeemer. Pushing
///    the pool only raises the payout price, which only shrinks what a redeemer receives. An unreadable live
///    leg on such a type sets `payout = 0`: redemption against it waits (fail closed).
///  - When the legs diverge past `skew`, `low` and `high` collapse to the median (a twin type: the twin rule, below).
///    Borrowing stops (`borrowable = false`); liquidation continues on the median. The redemption `payout` on a
///    type WITHOUT a live leg keeps `max(median, spot)` while the spot is fresh: both legs are
///    oracles there (cbBTC/USD vs BTC/USD), and a stalled median in a rally must not hand the redeemer collateral
///    5%+ below market. A higher payout only shrinks what a redeemer receives, so pushing it cannot pay.
///  - A stale median, or a stale NHI on an NHI-linked type, stops everything except repayment and
///    deposits (`priced = false`). Refusing to act is the only safe answer to not knowing a price (v1).
///  - A depegged stablecoin (pegAggregator below pegFloor) stops borrowing only; it is valued at the
///    reading, never at $1, and stays liquidatable.
///  - CONVERGED LEGS ONLY AGREE (price design C, 2026-11-14). A swarm leaf clamps an attested target into its epoch's band,
///    so a leg can read a value nobody attested (`FeedTraits.converged` false, through any composite). Such a leg still
///    PRICES (liquidation, redemption), but the pair does not agree: no new debt, no withdrawal, no charged rate change at
///    it. An NHI leaf that is not converged also stops borrowing (its mat is one nobody attested), not liquidation.
///  - TWIN RULE (price design C): a type whose spot leg is derived from a pool price PROVEN from Ethereum state
///    (`FeedTraits.proven`: ProvenPoolPrice x ETH/USD x rate for sIMD) has a trustless twin of its swarm median. While the
///    legs disagree and that spot is fresh, `low = high = max(spot, min(median, max(attestedMedian, median x (1 - TWIN_STEP))))`
///    when the median is the higher leg, else the spot, instead of the median alone: a wrong or compromised median (attester
///    key, wrong majority) cannot liquidate below the proven price, and a pushed proven price cannot lower `low` below what
///    the median attested. `attestedMedian` (FeedTraits.attested, through the composites) is the median leaf's last target: a
///    median CLAMPED above it holds a level nobody attested, so after a genuine fall the proven spot shows and the median
///    attests, `low` follows ahead of the clamp (audit wave 4; it was `max(median, spot)`), but at most ONE allowance
///    (TWIN_STEP) below the stored median (audit wave 5, high: honest attestations of PUSHED pool reads plus one pushed proof,
///    no key, set `low` to the pushed price at once). So `low` stays within one allowance of a median that moves one allowance
///    per epoch, and leads it by one epoch after a genuine fall. Borrowing still needs agreement. Other types keep the median
///    rule. A proven spot ABOVE the median sets `low = high` with no bound (it only shelters, until a newer block is proved);
///    a value reader must not take that as a price (PricerOracle refuses it, audit wave 5).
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
        uint256 payout; // redemption price: max(high, live) where the type has a live leg, else high; 0 = do not redeem
        uint256 mat; // 1e18
        uint256 lull; // seconds of grace between mark and bite
        bool priced; // median (and NHI) fresh: liquidation, redemption, harvest may use it
        bool borrowable; // priced, legs agree, not depegged: new debt and withdrawals may use it
        uint256 borrow; // min(low, Parameters.cap): the price a borrow and a ratio-lowering withdrawal are measured at
        /// priced, the spot leg fresh and within `skew` of the median, and (a type with a live leg) the live pool fresh and
        /// not below `low` by more than `skew`. Two readers: the standing bid (failing it sends a liquidation to the
        /// caller path, so pushing the pool away can only make the sleeve stand aside), and a charged rate change, which needs
        /// both `borrowable` and `agree`. `borrowable` and `low` do not read the live leg.
        bool agree;
    }

    Parameters public immutable params;

    /// @notice How far below the STORED median the twin rule's `low` may follow an attested median that the leaf clamped
    /// (audit wave 5, high): one allowance, the median leaf's per-epoch cap (2,000 bps on every shipped price leaf,
    /// DeployConfig). It bounds what honestly attested reads of a pushed pool plus one pushed proof can do to `low` (no key
    /// needed) to the allowance the README states, while a genuine fall is still followed one allowance AHEAD of the median.
    uint256 public constant TWIN_STEP = 0.2e18;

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

    /// @notice The NHI schedule's grace now, NOT capped by `Parameters.maxLull` (0 on a type with no NHI). The Liquidator caps
    /// a running grace by it (a market signal), while the governed cap is applied once, at the mark (goal audit GLP-6).
    function nhiLull(bytes32 ilk) external view returns (uint256) {
        IFeed f = params.config(ilk).nhi;
        if (address(f) == address(0)) return 0;
        (uint256 nhi,) = f.latestValue();
        return _lull(nhi);
    }

    /// @notice The quote with `skew` in place of the stored one (the legs' agreement tests are the only readers of skew).
    function quoteAt(bytes32 ilk, uint256 skew) public view returns (Quote memory q) {
        ParametersBase.Config memory c = params.config(ilk);
        ParametersBase.Risk memory r = params.storedRisk(ilk);
        if (c.token == address(0)) return q;

        (uint256 m,) = c.median.latestValue();
        bool medianOk = m != 0 && !c.median.isStale();

        q.mat = r.mat;
        if (address(c.nhi) != address(0)) {
            (uint256 nhi,) = c.nhi.latestValue();
            if (c.nhi.isStale() || nhi == 0) medianOk = false;
            q.mat = _mat(nhi);
            q.lull = Math.min(_lull(nhi), params.maxLull()); // the beta caps it at 0 (Parameters.maxLull)
        }
        if (!medianOk) return q;

        // One feed in both slots: the median read above is the spot read, and `medianOk` already holds for it.
        bool same = address(c.spot) == address(c.median);
        uint256 s = m;
        if (!same) (s,) = c.spot.latestValue();
        bool spotOk = same || (s != 0 && !c.spot.isStale());
        bool agree = spotOk && Math.mulDiv(m > s ? m - s : s - m, 1e18, m) <= skew;
        // A clamped leg prices but does not agree (design C). Read only when the values agree, so a disagreeing pair pays nothing.
        if (agree) agree = FeedTraits.converged(c.median) && (same || FeedTraits.converged(c.spot));
        if (agree) {
            (q.low, q.high) = (Math.min(m, s), Math.max(m, s));
        } else if (spotOk && !same && FeedTraits.proven(c.spot)) {
            // The twin rule: neither leg alone can set the liquidation price below the other. A median above the spot counts
            // at its ATTESTED value (audit wave 4: a median clamped above its target holds a level nobody attested), but never
            // more than TWIN_STEP below the stored median (audit wave 5, high: honest reads of a PUSHED pool attest the pushed
            // price, and one pushed proof matched it, with no key). So a fall both legs show is followed one allowance ahead
            // of the median, and a pusher moves `low` at most one allowance under a median that itself moves one per epoch.
            if (m > s) {
                uint256 a = Math.max(FeedTraits.attested(c.median), m - Math.mulDiv(m, TWIN_STEP, 1e18));
                q.low = q.high = Math.max(s, Math.min(m, a));
            } else {
                q.low = q.high = s;
            }
        } else {
            q.low = q.high = m;
        }
        q.payout = q.high;
        q.agree = agree;
        q.priced = true;
        q.borrowable = agree && !_depegged(c.pegAggregator, r.pegFloor)
            && (address(c.nhi) == address(0) || FeedTraits.converged(c.nhi));
        uint256 ceiling = params.cap(ilk);
        q.borrow = ceiling != 0 && ceiling < q.low ? ceiling : q.low;
        if (address(c.liveSpot) != address(0)) {
            _applyLive(q, c.liveSpot, skew);
        } else if (spotOk && s > m) {
            q.payout = s; // L3: no live leg, so the fresh higher oracle leg sets the payout even past `skew`
        }
    }

    function _applyLive(Quote memory q, IFeed f, uint256 skew) private view {
        (uint256 live,) = f.latestValue();
        // Variant: a fresh pair can agree with itself far above the market; the sleeve is not forced to overpay there.
        // One-sided: a market above the pair means it buys under the market, which is no overpay.
        if (live == 0 || f.isStale()) {
            q.payout = 0;
            q.agree = false;
        } else {
            q.payout = Math.max(q.high, live);
            if (live < q.low && Math.mulDiv(q.low - live, 1e18, q.low) > skew) q.agree = false;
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

    /// @dev v1's `_mat`, in 1e18: 170% at NHI >= 0.85, 200% at <= 0.60, linear between (rounded up).
    function _mat(uint256 nhi) private pure returns (uint256) {
        if (nhi >= 0.85e18) return 1.7e18;
        if (nhi <= 0.6e18) return 2e18;
        return 1.7e18 + Math.mulDiv(0.85e18 - nhi, 0.3e18, 0.25e18, Math.Rounding.Ceil);
    }

    /// @dev v1's `_lull`: 6h of grace at NHI >= 0.85 down to none at <= 0.60.
    function _lull(uint256 nhi) private pure returns (uint256) {
        if (nhi >= 0.85e18) return 6 hours;
        if (nhi <= 0.6e18) return 0;
        return (nhi - 0.6e18) * 6 hours / 0.25e18;
    }
}
