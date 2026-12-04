// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {StocksConfig, RobinhoodConfig} from "../../script/DeployConfig.sol";

/// @notice Rules over every configured 4663 stock market (StocksConfig.tickers(); numbers are PLACEHOLDERS for the caps round,
/// the rules hold whatever they become). Design S replaces R1-R4 of the median-close oracle
/// with ONE rule:
///  R1 LLTV x (1 + JUMP) x LIF < 1 for every market (the spec's rule). LIF = min(1.15, 1 / (1 - 0.3 x (1 - LLTV)))
///     (morpho-blue ConstantsLib: MAX_LIQUIDATION_INCENTIVE_FACTOR, LIQUIDATION_CURSOR; Morpho.liquidate).
///     MEANING: the oracle prices min(a0, a1) with |a0 - a1| <= a1 x JUMP, so a single wrong round prices at no less than
///     H / (1 + JUMP) when it is the round before an honest H, and no less than H x (1 - JUMP) when it is the latest after
///     an honest H (F1). A position borrowed to the LLTV at H, liquidated at the wrong price p, stays clean (collateral at p
///     covers debt x LIF) iff LLTV x LIF x H / p <= 1. The worst H / p is 1 / (1 - JUMP), a little above the spec's
///     1 + JUMP (): R1b asserts the exact bound too, and both hold on every market with room.
///  R2 every value is one the oracle's constructor accepts (0 < JUMP <= MAX_JUMP); SESSION_ROUNDS exactly on CRCL and MSTR
///     (on SPY it would price 19.9% of the session, on SGOV 0%); the operator of our backstop is not the Safe.
contract StocksConfigRulesTest is Test {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant MAX_LIF = 1.15e18;
    uint256 internal constant CURSOR = 0.3e18;
    uint256 internal constant MAX_JUMP = 2_000; // StockOracle.MAX_JUMP

    function _lif(uint256 lltv) internal pure returns (uint256) {
        uint256 lif = WAD * WAD / (WAD - CURSOR * (WAD - lltv) / WAD);
        return lif < MAX_LIF ? lif : MAX_LIF;
    }

    /// @dev LLTV x (1 + JUMP) x LIF (WAD).
    function _rule(uint256 lltv, uint256 jump) internal pure returns (uint256) {
        return lltv * _lif(lltv) / WAD * (10_000 + jump) / 10_000;
    }

    /// @dev LLTV x LIF / (1 - JUMP) (WAD): the exact worst case of one wrong round.
    function _exact(uint256 lltv, uint256 jump) internal pure returns (uint256) {
        return lltv * _lif(lltv) / WAD * 10_000 / (10_000 - jump);
    }

    function test_R1_everyMarket() public {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        assertEq(t.length, 9);
        for (uint256 i; i < t.length; ++i) {
            string memory n = string(abi.encodePacked(t[i].name));
            uint256 r = _rule(t[i].lltv, t[i].jump);
            uint256 x = _exact(t[i].lltv, t[i].jump);
            emit log_named_uint(string.concat(n, " LLTV x (1 + JUMP) x LIF (1e4) | / (1 - JUMP) (1e4)"), r / 1e14 * 1e5 + x / 1e14);
            assertLt(r, WAD, string.concat(n, ": LLTV x (1 + JUMP) x LIF < 1"));
            assertLt(x, WAD, string.concat(n, ": R1b LLTV x LIF / (1 - JUMP) < 1"));
        }
    }

    /// The rule's numbers against the design report's table: 77% 0.868, 62.5% 0.740, 38.5% 0.465, SGOV (86%, 2%) 0.916.
    function test_R1_arithmetic() public pure {
        assertEq(_rule(0.77e18, 500) / 1e15, 868);
        assertEq(_rule(0.625e18, 500) / 1e15, 739); // 0.7394: the table rounds to 0.740
        assertEq(_rule(0.385e18, 500) / 1e15, 464); // 0.4645: the table rounds to 0.465
        assertEq(_rule(0.86e18, 200) / 1e15, 915); // 0.9157: the table rounds to 0.916
        assertEq(_exact(0.86e18, 200) / 1e15, 916); // the exact bound: 0.9161 vs the rule 0.9156
        assertEq(_lif(0.625e18) / 1e14, 11267);
    }

    /// The rule fails where it must: a market that would not be clean at one wrong round.
    function testFuzz_R1_ruleIsTheCleanLiquidationBound(uint256 lltv, uint256 jump) public pure {
        lltv = bound(lltv, 0.3e18, 0.98e18);
        jump = bound(jump, 1, MAX_JUMP);
        uint256 h = 100e8;
        uint256 p = h * (10_000 - jump) / 10_000; // the lowest one wrong round prices
        // debt at the LLTV against 1 token at H; seize at p: repaid x LIF / p tokens; clean iff <= 1 token
        uint256 seizeWad = lltv * h / WAD * _lif(lltv) / p;
        if (_exact(lltv, jump) < WAD - 1e9) assertLe(seizeWad, WAD, "rule holds -> clean"); // (margin: rounding of p)
    }

    function test_R2_valuesTheOracleAccepts_sessionRounds_andTheOperatorIsNotTheSafe() public pure {
        StocksConfig.Ticker[] memory t = StocksConfig.tickers();
        for (uint256 i; i < t.length; ++i) {
            require(t[i].jump > 0 && t[i].jump <= MAX_JUMP, "JUMP");
            bool on = t[i].name == "CRCL" || t[i].name == "MSTR";
            require(t[i].sessionRounds == on, "SESSION_ROUNDS exactly on CRCL and MSTR");
            require(t[i].jump == (t[i].name == "SGOV" ? 200 : 500), "JUMP 5%, SGOV 2%");
            // the answer floor: MIN_ANSWER per ticker, a floor the oracle's constructor accepts, well under MAX_ANSWER
            require(t[i].minAnswer != 0 && t[i].minAnswer * 1_000 < StocksConfig.MAX_ANSWER, "MIN_ANSWER");
        }
        require(StocksConfig.OPERATOR != RobinhoodConfig.GOVERNANCE_SAFE, "the operator rule: the backstop's operator is a keeper key");
        require(StocksConfig.OPERATOR != address(0), "an operator");
    }
}
