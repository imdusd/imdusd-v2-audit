// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {StableBase, StableViews, TroubleVault, FreezableStable} from "../utils/StableKit.sol";
import {MockLiveAggregator} from "../utils/Mocks.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IStableModule} from "../../src/peg/IStableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";

/// @notice Goal audit 2 SM-M1 (stable-module-math SMM-1). PROPERTY (P2/P4): an exit never opens R < minted; the vault's
/// withdraw rounding is the exiter's, never the leg's. Under an issuer freeze `redeem` pays straight out of the vault AFTER the
/// P1 trim read the pre-pull reserve, so the pull's rounding escaped the trim. Now the frozen branch re-reads the reserve after
/// the pull and refuses (WouldShort) an exit that would leave it under what stays minted. Siblings: the unfrozen branch pulls
/// to the module first and trims on the post-pull state (unchanged); `rebalance` pulls home (no outflow). The item's sequence
/// (a 0-fee curve, 5,000 wei owned, a share worth ~1,000 wei) FAILED before the fix.
contract Goal2FixStableFrozenExitTest is StableBase {
    using StableViews for StableModule;

    FreezableStable f;
    TroubleVault fv;
    ERC4626Adapter fa;

    function _frozenLeg(uint64 feeMin, uint64 feeMax) internal {
        _setUpStable();
        f = new FreezableStable("FUSD", 18);
        fv = new TroubleVault(IERC20(address(f)));
        f.mint(address(this), 1_000_000e18);
        f.approve(address(fv), type(uint256).max);
        fv.deposit(1_000_000e18, address(0xbeef));
        fv.accrue(999_000_000e18 + 123_456_789); // share price ~1000 wei: withdraw rounds shares up by up to ~1000 wei
        fa = new ERC4626Adapter(address(mod), IERC4626(address(fv)));
        IStableModule.LegConfig memory c;
        c.stable = address(f);
        c.feed = address(new MockLiveAggregator(8, 1e8));
        (c.maxAge, c.bandBps, c.reopenDelay) = (25 hours, 100, 6 hours);
        c.freezeSelector = bytes4(keccak256("isBlacklisted(address)"));
        (c.cap, c.dailyCap, c.target) = (CAP_USDS, CAP_USDS, TARGET);
        (c.feeMin, c.feeMax, c.mintFeeMax) = (feeMin, feeMax, 0);
        (c.adapter, c.yieldBps, c.idleBps, c.idleFloor, c.maxYieldBps) = (address(fa), 7_500, 2_500, 10_000e18, 2_000);
        _govern(abi.encode(uint8(ADD_LEG), c));
        f.mint(alice, 1_000_000e18);
        vm.prank(alice);
        f.approve(address(mod), type(uint256).max);
        _mint(alice, address(f), 40_000e18);
        f.mint(address(mod), 5_000); // 5,000 wei owned (a toll / donation) so the deposit's rounding passes WouldShort
        mod.rebalance(address(f));
        f.setFrozen(address(mod), true); // the issuer freezes the module's balance: exits pay out of the vault
    }

    /// Every frozen exit either lands with R >= minted or is refused; none opens a shortfall, and the leg is never halted
    /// once the freeze lifts.
    function _exits(uint256 n) internal returns (uint256 landed) {
        for (uint256 k; k < n; ++k) {
            uint256 amt = 1e18 + k * 777;
            vm.prank(alice);
            try mod.redeem(address(f), amt, 0, alice) returns (uint256) {
                ++landed;
            } catch (bytes memory err) {
                assertEq(bytes4(err), StableModule.WouldShort.selector, "refused only for the shortfall");
            }
            assertGe(mod.reserve(address(f)), mod.mintedOf(address(f)), "P2/P4: an exit opened R < minted");
        }
        f.setFrozen(address(mod), false);
        vm.prank(stranger);
        mod.poke(address(f));
        assertFalse(mod.leg(2).halted, "no shortfall reported: the leg stays open");
    }

    /// The item's 0-fee curve: the first exits land on the 5,000 wei the leg owns; once that is used up the rounding has
    /// nothing to come out of and the exit is refused (stated: a 0-fee curve has no fee to carry the rounding).
    function test_SMM1_frozenExitNeverOpensAShortfall_zeroFee() public {
        _frozenLeg(0, 0);
        assertGt(_exits(20), 0, "exits land while the leg owns the rounding");
    }

    /// With any fee on the curve the fee kept by each exit carries the rounding: every frozen exit lands.
    function test_SMM1_frozenExitsLandWithAFee() public {
        _frozenLeg(0.001e18, 0.004e18);
        assertEq(_exits(20), 20, "every frozen exit lands");
    }
}
