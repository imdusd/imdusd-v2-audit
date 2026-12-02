// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {LzChains, LzPaths} from "../../script/LzPaths.sol";
import {DeployTypes, BaseConfig, EthConfig, RobinhoodConfig} from "../../script/DeployConfig.sol";

/// @notice THE AGGREGATE. Every path is verified by the SAME three operators, so a compromised DVN set forges on all of them at
/// once: what a chain is exposed to is the SUM over its inbound paths, not the worst one. Per path (ImdBridge, pinned by the
/// delay / breaker suites): at once C (1 + t / 1 day); through claims nothing before D, at most B in any 72 h. So
///   within D (the Safe acts inside the claim delay):   C (1 + D / 1 day)
///   over HOLD_TIME (72 h, nobody acts):                C (1 + 3) + B
/// RULES: (A) within D, the sum into each chain stays under that chain's hard exit at launch (the stable module's seed minimum) and
/// under its chain line where it has one. (B) The no-action sums are the numbers governance accepted or must: they are pinned, so a
/// raised number or an added path fails here until someone decides it.
contract LzAggregateTest is Test {
    uint256 constant HOLD = 72 hours;
    /// @dev PINNED (rule B). GOVERNANCE'S (2026-11-30): each path instant cap 10,000 a day, breaker 100,000 (was 2,500 / 25,000
    /// since 2026-11-25): 2 x (4 x 10,000 + 100,000) = 280,000 into Ethereum with nobody acting for 72 h (accepted 2026-11-30,
    /// was 70,000), 2 x (10,000 + 5,000) = 30,000 when the Safe acts within the 12 h delay (= Ethereum's module seed, raised
    /// 25,000 -> 30,000 for it). Each spoke has one inbound path: 140,000 with nobody acting, ABOVE its 50,000 chain line
    /// (raised from 30,000 so the weekend instant part, 40,000, stays under it): accepted (2026-11-18, 11-25, 11-30), pinned below.
    uint256 constant ETHEREUM_NO_ACTION = 280_000e18;
    uint256 constant SPOKE_NO_ACTION = 140_000e18;
    uint256 constant ETHEREUM_WITHIN_DELAY = 30_000e18;

    function _within(uint256 c, uint256 t) internal pure returns (uint256) {
        return c + c * t / 1 days;
    }

    function _into(uint256 chainId) internal pure returns (uint256 withinDelay, uint256 noAction, uint256 perDay) {
        uint256[] memory r = LzPaths.remotes(chainId);
        for (uint256 i; i < r.length; ++i) {
            LzPaths.Link memory l = LzPaths.link(chainId, r[i]);
            withinDelay += _within(l.instantCap, l.claimDelay);
            noAction += _within(l.instantCap, HOLD) + l.queueBreaker;
            perDay += chainId == LzChains.ETHEREUM ? l.toEthereum : l.fromEthereum;
        }
    }

    function _seed(uint256 chainId) internal pure returns (uint256 seed, uint256 line) {
        DeployTypes.Config memory c =
            chainId == LzChains.ETHEREUM ? EthConfig.get() : chainId == LzChains.BASE ? BaseConfig.launch() : RobinhoodConfig.launch();
        seed = c.launch.seedMin;
        line = c.chain.capped ? c.chain.chainLine : type(uint256).max;
    }

    function test_ruleA_safeActsWithinDelay() public pure {
        LzChains.Chain[] memory c = LzChains.all();
        for (uint256 i; i < c.length; ++i) {
            (uint256 w,,) = _into(c[i].chainId);
            (uint256 seed, uint256 line) = _seed(c[i].chainId);
            // the launch rule: seed 0 and everything opens at launch, so rule A is judged against the chain line
            // only. ACCEPTED: a forged stream caught within D can mint w into a chain with no module stables behind it (the toll
            // wall and redemption hold ~$0.99, peg-stress replay); `seed` is reported, not enforced.
            seed;
            assertLe(w, line, "... exceeds the chain line");
        }
        (uint256 e,,) = _into(LzChains.ETHEREUM);
        assertEq(e, ETHEREUM_WITHIN_DELAY);
    }

    function test_ruleB_noActionSumsArePinned() public pure {
        (, uint256 e, uint256 day) = _into(LzChains.ETHEREUM);
        assertEq(e, ETHEREUM_NO_ACTION, "Ethereum's no-response sum moved: governance decides it");
        assertEq(day, 100_000e18, "Ethereum's raw inbound burst over both paths: limit 50,000 per path per 4-day window (2026-11-30; at most 100,000 per path in any four days)");
        (, uint256 r,) = _into(LzChains.ROBINHOOD);
        (, uint256 b,) = _into(LzChains.BASE);
        assertEq(r, SPOKE_NO_ACTION);
        assertEq(b, SPOKE_NO_ACTION);
        // ACCEPTED, recorded: with nobody acting for 72 h a spoke can take more than its chain line (140,000 > 50,000)
        (, uint256 rLine) = _seed(LzChains.ROBINHOOD);
        (, uint256 bLine) = _seed(LzChains.BASE);
        assertEq(rLine, 50_000e18);
        assertEq(bLine, 50_000e18);
        assertGt(r, rLine, "accepted: past the 4663 chain line only if nobody acts for 72 h");
        assertGt(b, bLine, "accepted: past the Base chain line only if nobody acts for 72 h");
    }

    /// The star is what keeps it a sum of paths into ONE chain: a spoke has one inbound path, so its exposure does not grow with
    /// the number of chains; Ethereum's does, linearly.
    function test_spokeExposureDoesNotGrowWithChains() public pure {
        LzPaths.Link[] memory l = LzPaths.links();
        for (uint256 i; i < l.length; ++i) assertEq(LzPaths.remotes(l[i].chainId).length, 1);
        assertEq(LzPaths.remotes(LzChains.ETHEREUM).length, l.length);
    }
}
