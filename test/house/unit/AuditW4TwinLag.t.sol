// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {IFeed} from "../../../src/house/interfaces/IFeed.sol";
import {ProductFeed} from "../../../src/house/feeds/ProductFeed.sol";
import {RateFeed} from "../../../src/house/feeds/RateFeed.sol";
import {FeedTraits} from "../../../src/house/feeds/FeedTraits.sol";
import {DoorLeaf, MockProven} from "./PricerTwin.t.sol";

contract TlRate {
    uint256 public r = 1.1e18;

    function convertToAssets(uint256 s) external view returns (uint256) {
        return s * r / 1e18;
    }
}

/// @notice AUDIT WAVE 4 (price design, medium: the twin follows the CLAMPED median for k epochs after a fall). PROPERTY:
/// with the legs apart and the proven spot fresh, `low` is never above max(spot, attested median, median x (1 - c)) when the
/// median is clamped above its own attested target (a fall both legs show is followed AHEAD of the clamp, not at the clamp),
/// while P4 keeps: `low` is never below the proven spot, and never below min(median, attested median) (a pushed spot cannot
/// lower it below what the median attested). RESTATED IN AUDIT WAVE 5 (high, AuditW5PriceTwinPush.t.sol): wave 4 followed
/// the attested median at ONCE (low <= max(spot, attested)), and honest attestations of a PUSHED pool plus one pushed proof
/// then set `low` to the pushed price with no key. The attested median now counts at most one allowance (c =
/// Pricer.TWIN_STEP) under the stored median: a fall within one allowance of the clamp is still followed at once, a larger
/// one one allowance ahead of the median (k - 1 epochs where the median takes k). Deploy-shaped graph: median = rate x
/// (leaf x ETH/USD), spot = rate x (proven x ETH/USD), cap 2,000 bps, 1 h, skew 5%.
contract AuditW4TwinLagTest is System {
    bytes32 constant TWIN = "SIMD";
    uint256 constant SKEW = 0.05e18;

    DoorLeaf leaf;
    MockProven proven;
    MockFeed eth;
    MockFeed live;
    TlRate vault;
    IFeed median;
    IFeed spot;

    function setUp() public {
        vm.chainId(1);
        vm.warp(1_800_000_000);
        vm.roll(26_000_000);
        leaf = new DoorLeaf();
        leaf.set(4e15);
        proven = new MockProven(4e15);
        proven.setMaxAge(6 hours);
        eth = new MockFeed(2000e18);
        eth.setMaxAge(type(uint64).max);
        live = new MockFeed(type(uint128).max);
        live.setMaxAge(type(uint64).max);
        vault = new TlRate();
        median = IFeed(
            address(new RateFeed(address(vault), TlRate.convertToAssets.selector, true, new ProductFeed(IFeed(address(leaf)), eth), 0))
        );
        spot = IFeed(
            address(new RateFeed(address(vault), TlRate.convertToAssets.selector, true, new ProductFeed(IFeed(address(proven)), eth), 0))
        );
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        ParametersBase.Risk memory r = _risk(1.7e18, 10_000_000e18);
        r.skew = uint64(SKEW);
        r.redeemCap = 20_000e18;
        _addIlk(TWIN, address(new MockERC20("sIMD", 18)), median, spot, IFeed(address(0)), address(0), address(0), live, true, r);
        params.seal();
    }

    function _usd(uint256 imdEth) internal view returns (uint256) {
        return imdEth * 2000e18 / 1e18 * vault.r() / 1e18;
    }

    /// The judge's sequence: a one-block fall of 60%, proved at once, honest medians once per epoch. Wave 3: low / market =
    /// 2.0, 1.6, 1.28, 1.024, 1.0 over five epochs (the clamp). Wave 4: 1.0 at the first honest median. Wave 5 (one allowance
    /// ahead of the median): 1.6, 1.28, 1.024, 1.0: one epoch ahead of the clamp, never the pushed-or-genuine level at once.
    function test_judgeProof_fallFollowedOneAllowanceAhead() public {
        uint256 market = 4e15 * 40 / 100;
        uint256[4] memory ratio = [uint256(1.6e18), 1.28e18, 1.024e18, 1e18];
        for (uint256 k; k < 4; ++k) {
            proven.set(market);
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            leaf.set(market);
            Pricer.Quote memory q = pricer.quote(TWIN);
            assertTrue(q.priced);
            if (k < 3) assertFalse(q.agree, "no borrowing at the clamped median");
            assertApproxEqRel(q.low, _usd(market) * ratio[k] / 1e18, 1e9, "low one allowance ahead of the clamped median");
        }
    }

    /// PROPERTY (fuzzed over a history of up to 6 epochs of leaf targets, honest or pushed, clamped or not, a delivery late in
    /// the last epoch, and the proven price): in the twin branch (legs apart, spot fresh)
    ///   low >= spot                                  (P4: a wrong median alone cannot liquidate below the proven price)
    ///   low >= min(median, attested median)          (a pushed spot cannot lower low below what the median attested)
    ///   low <= max(spot, attested median) if the median is clamped above its target  (follow at once)
    ///   low <= max(median, spot)                     (never above the old rule)
    function testFuzz_twinFollowsTheAttestedFall(uint256 seed, uint8 n, uint256 pSeed, bool nearTarget) public {
        uint256 base = 4e15;
        for (uint256 i; i < uint256(n) % 7; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(vm.getBlockTimestamp() + bound(r, 0, 2 hours));
            leaf.set(base * bound(r >> 32, 500, 300_000) / 10_000 + 1);
            if ((r >> 128) % 2 == 0) leaf.set(base * bound(r >> 160, 500, 300_000) / 10_000 + 1); // same block
        }
        // The last delivery: often a fall past the cap (a genuine one, or a compromised key), within the hour.
        vm.warp(vm.getBlockTimestamp() + bound(seed >> 200, 0, 1 hours));
        (uint256 held,) = leaf.latestValue();
        uint256 target = held * bound(seed >> 100, 500, 15_000) / 10_000 + 1;
        leaf.set(target);
        // The proven price: near that target (the fall both legs show; within +-10%) or anywhere (a pushed or stale-looking one).
        proven.set(nearTarget ? target * bound(pSeed, 9_000, 11_000) / 10_000 + 1 : base * bound(pSeed, 500, 300_000) / 10_000 + 1);
        Pricer.Quote memory q = pricer.quote(TWIN);
        (uint256 m,) = median.latestValue();
        (uint256 s,) = spot.latestValue();
        uint256 a = _usd(leaf.attested()); // = FeedTraits.attested(median) on the fixed code
        if (q.agree || m == 0 || s == 0 || median.isStale()) return;
        assertGe(q.low, s, "P4: below the proven spot");
        assertGe(q.low, Math.min(m, a), "below what the median attested");
        if (a < m) assertLe(q.low, Math.max(s, Math.max(a, m - m * 2 / 10)), "waited for the clamp: above both legs' fall");
        assertGe(q.low, m - m * 2 / 10 - 1, "wave 5: more than one allowance under the stored median");
        assertLe(q.low, Math.max(m, s), "above the old rule");
    }

    /// P7 (fuzzed over a fall of 10-90% in one block): once the fall is proved and ONE honest median of the fallen level has
    /// landed, low is what it attested (the market, or a lagging window median's level) or, if that is more than one allowance
    /// under the clamped median, one allowance under it (wave 5).
    function testFuzz_P7_oneMedianAfterTheProofEndsTheShelter(uint256 fSeed, uint256 lagSeed) public {
        uint256 market = 4e15 * bound(fSeed, 10, 90) / 100;
        proven.set(market);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        uint256 lagged = market + (4e15 - market) * bound(lagSeed, 0, 100) / 100; // a window median partly past the fall
        leaf.set(lagged);
        Pricer.Quote memory q = pricer.quote(TWIN);
        if (q.agree) return; // a small fall within skew: the agree branch
        (uint256 m,) = median.latestValue();
        uint256 floor_ = m - m * 2 / 10;
        assertApproxEqAbs(q.low, Math.min(m, Math.max(_usd(lagged), floor_)), 1, "low = what the median attested, within one allowance");
        assertEq(FeedTraits.attested(median), _usd(lagged));
    }

    /// A wrong or compromised median alone (attested far below, spot honest at the old level) liquidates at the proven price,
    /// never below it (P4); a pushed-down proven price with an honest converged median is held at the median.
    function test_singleLegAttacksKeepP4() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        leaf.set(1); // compromised key: clamped to 0.8 x, attested 1 wei
        Pricer.Quote memory q = pricer.quote(TWIN);
        assertEq(q.low, _usd(4e15), "the proven price, not the attested 1 wei");
        // honest median back (converged), proven pushed down 30%
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        leaf.set(4e15);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        leaf.set(4e15);
        assertTrue(FeedTraits.converged(median));
        proven.set(4e15 * 70 / 100);
        q = pricer.quote(TWIN);
        (uint256 m,) = median.latestValue();
        assertEq(q.low, m, "a pushed spot alone cannot lower low below a converged median");
    }
}
