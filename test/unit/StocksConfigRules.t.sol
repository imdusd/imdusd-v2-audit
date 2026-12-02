// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {StocksConfig, RobinhoodConfig} from "../../script/DeployConfig.sol";

/// @notice Rules over every configured 4663 stock market (StocksConfig.tickers(); numbers are PLACEHOLDERS for the caps round,
/// the rules hold whatever they become).
///  R1 DOWN is wider than the fall the market's LLTV can absorb: a position at the LLTV stays clean to
///     liquidate (collateral covers debt x Morpho's incentive) down to a fall of 1 - LLTV x LIF; that fall must still PRICE
///     in session (the oracle refuses an answer below C x (1 - DOWN)), else the band itself blocks the clean liquidation
///     until the next close re-anchors C. LIF = min(1.15, 1 / (1 - 0.3 x (1 - LLTV))) (morpho-blue ConstantsLib:
///     MAX_LIQUIDATION_INCENTIVE_FACTOR, LIQUIDATION_CURSOR; Morpho.liquidate).
///  R2 every band is one the oracle's constructor accepts, and the operator of our backstop is not the Safe (the operator rule).
///  R3 the SOFT line: 0 < SOFT <= DOWN and never wider than the old line (35%), so where DOWN was widened
///     a glitch past the old line prices only once held; where SOFT < DOWN, LLTV x LIF x (1 - SOFT) <= 1 - DOWN: a position
///     borrowed to the LLTV at the held price (at most C x (1 - SOFT)) is still clean to liquidate at ANY priced answer
///     (>= C x (1 - DOWN)): the over-lending a held crash allows is bounded inside the incentive; on a 24-hour market the
///     off-session rule is at least as strict (HOLD >= HOLD_DROP, or BOUND <= SOFT).
///  R4 (the held median, the rise rule; a review before wave 7) the price over the latest answer a,
///     every market, both sessions. IN SESSION: above the soft line the price is min(a, M, cap) <= a (the rise rule); below it
///     max(M, a) with M < C x (1 - SOFT) and a >= C x (1 - DOWN), so price / a < (1 - SOFT) / (1 - DOWN) on any path (in a
///     fall that does not reverse = a(now - 150 s) / a(now)); with SOFT == DOWN there is no held region and price <= a.
///     OFF SESSION (24-hour markets): min(H, C) <= C with a >= C x (1 - BOUND) (else OutOfBound), so price / a <=
///     1 / (1 - BOUND) for up to HOLD after a fall (or after one wrong high round held into H). Over-lending: a position
///     borrowed to the LLTV at price P is covered at a, incentive included, iff LLTV x LIF x P / a <= 1 (in session: R3
///     again; off session: asserted here). Liquidating AT the oracle price pays the liquidator repaid x LIF x a / P: a loss
///     once P / a > LIF. Markets where the worst ratio exceeds LIF: IN SESSION exactly CRCL, MSTR (1.625 vs 1.15) and SGOV
///     (1.102 vs 1.044); OFF SESSION exactly SPY (1 / 0.92 = 1.087 vs 1.074); there our backstop must not liquidate
///     (keeper: skip + alert while price > latest x LIF; StockLiquidator: the operator's maximum price). A config change
///     that adds a market to either list fails here.
contract StocksConfigRulesTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant MAX_LIF = 1.15e18;
    uint256 internal constant CURSOR = 0.3e18;

    function _lif(uint256 lltv) internal pure returns (uint256) {
        uint256 lif = WAD * WAD / (WAD - CURSOR * (WAD - lltv) / WAD);
        return lif < MAX_LIF ? lif : MAX_LIF;
    }

    /// @dev The largest fall a position at the LLTV absorbs and stays clean to liquidate (WAD = 100%).
    function _absorbs(uint256 lltv) internal pure returns (uint256) {
        return WAD - lltv * _lif(lltv) / WAD;
    }

    function test_R1_everyMarketsDownIsWiderThanWhatItsLltvAbsorbs() public {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        assertEq(t.length, 9);
        for (uint256 i; i < t.length; ++i) {
            uint256 fall = _absorbs(t[i].lltv);
            emit log_named_uint(string.concat(string(abi.encodePacked(t[i].name)), " absorbs (bps) / DOWN (bps)"), fall * 10_000 / WAD * 1e6 + t[i].down);
            assertLt(fall * 10_000, t[i].down * WAD, string.concat(string(abi.encodePacked(t[i].name)), ": DOWN inside the LLTV's fall"));
        }
    }

    /// The rule's arithmetic against the design's numbers (no margin): 38.5% -> 55.7%, 62.5% -> 29.6%, 77% -> 17.3%,
    /// 86% -> 10.2%.
    function test_R1_arithmetic() public pure {
        assertEq(_absorbs(0.385e18) * 1000 / WAD, 557);
        assertEq(_absorbs(0.625e18) * 1000 / WAD, 295);
        assertEq(_absorbs(0.77e18) * 1000 / WAD, 172);
        assertEq(_absorbs(0.86e18) * 1000 / WAD, 102);
    }

    function test_R2_bandsTheOracleAccepts_andTheOperatorIsNotTheSafe() public pure {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        for (uint256 i; i < t.length; ++i) {
            require(t[i].down > 0 && t[i].down < 10_000, "DOWN");
            require(t[i].bound > 0 && t[i].bound <= 5_000, "BOUND");
            require(t[i].up <= 10_000, "UP");
            require(t[i].hours24 ? t[i].hold != 0 && t[i].hold <= 7 days : t[i].hold == 0, "HOLD");
        }
        require(StocksConfig.OPERATOR != RobinhoodConfig.GOVERNANCE_SAFE, "the operator rule: the backstop's operator is a keeper key");
        require(StocksConfig.OPERATOR != address(0), "an operator");
    }

    uint256 internal constant OLD_LINE = 3_500; // the old DOWN of every widened market (SGOV's was 300)
    uint256 internal constant HOLD_DROP = 5 minutes; // StockOracle.HOLD_DROP

    function test_R3_softLine_everyMarket() public {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        for (uint256 i; i < t.length; ++i) {
            string memory n = string(abi.encodePacked(t[i].name));
            assertGt(t[i].soft, 0, string.concat(n, ": SOFT > 0"));
            assertLe(t[i].soft, t[i].down, string.concat(n, ": SOFT <= DOWN"));
            assertLe(t[i].soft, OLD_LINE, string.concat(n, ": SOFT no wider than the old line"));
            if (t[i].down > OLD_LINE) assertLt(t[i].soft, t[i].down, string.concat(n, ": a widened DOWN has a held region"));
            if (t[i].soft < t[i].down) {
                // the held price can lend at most C x (1 - SOFT) x LLTV; the answer is at least C x (1 - DOWN)
                uint256 lent = t[i].lltv * _lif(t[i].lltv) / WAD * (10_000 - t[i].soft); // WAD x bps
                emit log_named_uint(string.concat(n, " LLTV x LIF x (1 - SOFT) (bps) / 1 - DOWN (bps)"), lent / WAD * 1e6 + (10_000 - t[i].down));
                assertLe(lent, (10_000 - t[i].down) * WAD, string.concat(n, ": over-lending in a held crash past the incentive"));
            }
            if (t[i].hours24) assertTrue(t[i].hold >= HOLD_DROP || t[i].bound <= t[i].soft, string.concat(n, ": off-session at least as strict"));
        }
        // the three markets whose DOWN was widened keep their old line as SOFT
        assertEq(t[6].soft, 3_500); // CRCL
        assertEq(t[7].soft, 3_500); // MSTR
        assertEq(t[8].soft, 300); // SGOV
    }

    uint256 internal constant DROP_STEP = 75 seconds; // StockOracle.DROP_STEP
    uint256 internal constant DROP_SAMPLES = 5; // StockOracle.DROP_SAMPLES

    function test_R4_priceOverLatest_everyMarket() public {
        assertEq(HOLD_DROP, (DROP_SAMPLES - 1) * DROP_STEP);
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        bytes memory pastIn; // markets where the in-session worst price / latest exceeds the incentive
        bytes memory pastOff; // likewise off session (24-hour markets)
        for (uint256 i; i < t.length; ++i) {
            string memory n = string(abi.encodePacked(t[i].name));
            uint256 lif = _lif(t[i].lltv);
            // in session: (1 - SOFT) / (1 - DOWN) with a held region, else 1 (the price is never above the latest answer)
            uint256 worstIn = t[i].soft < t[i].down ? (10_000 - t[i].soft) * WAD / (10_000 - t[i].down) : WAD;
            // off session: 1 / (1 - BOUND) on a 24-hour market (min(H, C) <= C, a >= C x (1 - BOUND)); a regular-hours
            // market is unpriced off session
            uint256 worstOff = t[i].hours24 ? 10_000 * WAD / (10_000 - t[i].bound) : 0;
            // over-lending in session (R3 restated with the bound): LLTV x LIF x worst <= 1
            assertLe(t[i].lltv * lif / WAD * worstIn / WAD, WAD, string.concat(n, ": a held price over-lends past the incentive"));
            // off session: a position borrowed to the LLTV at C stays covered, incentive included, at a = C x (1 - BOUND)
            assertLe(t[i].lltv * lif / WAD * worstOff / WAD, WAD, string.concat(n, ": the evening price over-lends past the incentive"));
            emit log_named_uint(string.concat(n, " worst price/latest in session (1e4) | off session (1e4) | LIF (1e4)"),
                worstIn / 1e14 * 1e10 + worstOff / 1e14 * 1e5 + lif / 1e14);
            if (worstIn > lif) pastIn = abi.encodePacked(pastIn, t[i].name, " ");
            if (worstOff > lif) pastOff = abi.encodePacked(pastOff, t[i].name, " ");
        }
        assertEq(string(pastIn), string(abi.encodePacked(t[6].name, " ", t[7].name, " ", t[8].name, " ")), "the in-session backstop-guard list");
        assertEq(string(pastOff), string(abi.encodePacked(t[0].name, " ")), "the off-session backstop-guard list");
        assertEq(t[0].name, "SPY");
        assertEq(t[6].name, "CRCL");
        assertEq(t[7].name, "MSTR");
        assertEq(t[8].name, "SGOV");
    }

    /// R4's arithmetic: the reviewer's W1 numbers (SPY BOUND 8%, LLTV 77%) and the in-session worst cases.
    function test_R4_arithmetic() public pure {
        assertEq(uint256(10_000) * WAD / (10_000 - 800) / 1e14, 10869, "SPY off session 1 / 0.92");
        assertEq(_lif(0.77e18) / 1e14, 10741, "SPY LIF");
        assertEq((uint256(10_000) - 3_500) * WAD / (10_000 - 6_000) / 1e14, 16250, "CRCL / MSTR in session");
        assertEq((uint256(10_000) - 300) * WAD / (10_000 - 1_200) / 1e14, 11022, "SGOV in session");
        assertEq(uint256(10_000) * WAD / (10_000 - 1_000) / 1e14, 11111, "AAPL .. SPCX off session 1 / 0.9");
        assertEq(_lif(0.625e18) / 1e14, 11267, "AAPL .. SPCX LIF: above 1 / 0.9");
    }
}
