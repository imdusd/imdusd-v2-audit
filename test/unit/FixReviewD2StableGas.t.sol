// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {StableBase} from "../utils/StableKit.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {ERC4626Adapter} from "../../src/peg/ERC4626Adapter.sol";

/// A vault whose withdraw is honest but costs `cost` gas (a multi-market vault walking its queue): with enough gas it pays.
/// `refuse`: a genuinely broken vault whose withdraw burns all the gas it is given, however much.
contract D2HeavyVault is ERC4626 {
    uint256 public cost;
    bool public refuse;

    constructor(IERC20 a) ERC20("hv", "hv") ERC4626(a) {}

    function setCost(uint256 c) external {
        cost = c;
    }

    function setRefuse(bool r) external {
        refuse = r;
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares) internal override {
        if (refuse) {
            while (true) {}
        }
        uint256 start = gasleft();
        while (start - gasleft() < cost) {} // runs out of gas (no revert reason) when given less than `cost`
        super._withdraw(caller, receiver, owner, assets, shares);
    }
}

contract D2Caller {
    function redeem(StableModule m, address stable, uint256 amountIn, uint256 g) external returns (bool ok, uint256 out) {
        try m.redeem{gas: g}(stable, amountIn, 0, address(this)) returns (uint256 o) {
            (ok, out) = (true, o);
        } catch {}
    }

    function poke(StableModule m, address stable, uint256 g) external returns (bool ok) {
        try m.poke{gas: g}(stable) {
            ok = true;
        } catch {}
    }

    function rebalance(StableModule m, address stable, uint256 g) external returns (bool ok) {
        try m.rebalance{gas: g}(stable) {
            ok = true;
        } catch {}
    }
}

/// REGRESSION, a review before wave 7 (the review's proof passed before the fix: a stranger picked a gas limit at which an
/// honest heavy withdraw ran out, and the exit returned 0 with the leg halted). PROPERTY: no caller's choice of gas makes an
/// honest vault look like a refusal: a pull that fails with less than PULL_GAS left reverts (`PullGas`), so the halt is never
/// written; a vault that really refuses still halts the leg once the call carries PULL_GAS. Routes: `redeem` (the exit's pull)
/// and `rebalance` (its withdraw branch), both permissionless.
contract FixReviewD2StableGasTest is StableBase {
    D2HeavyVault heavy;
    D2Caller caller;

    function setUp() public {
        _setUpStable();
        heavy = new D2HeavyVault(IERC20(address(usds)));
        usds.mint(address(this), 100_000_000e18);
        usds.approve(address(heavy), type(uint256).max);
        heavy.deposit(100_000_000e18, address(0xbeef));
        ERC4626Adapter a = new ERC4626Adapter(address(mod), IERC4626(address(heavy)));
        _govern(abi.encode(SET_YIELD | 1, address(a), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // idle 10,000, vault 30,000
        heavy.setCost(4_000_000);
        caller = new D2Caller();
    }

    /// The reviewer's scan, inverted: no gas limit from 2.0M to 4.2M (nor anywhere up to 7M) starves the 4M withdraw into a halt.
    function test_D2_noGasLimitFakesARefusal() public {
        for (uint256 g = 200_000; g <= 7_000_000; g += 100_000) {
            uint256 s = vm.snapshotState();
            (bool ok, uint256 out) = caller.redeem(mod, address(usds), 20_000e18, g);
            assertFalse(mod.leg(1).halted, "a gas limit halted the leg");
            if (ok) assertGt(out, 19_000e18, "an exit that went through paid");
            vm.revertToState(s);
        }
    }

    /// Same for `rebalance`'s withdraw branch (a lowered yield share makes it withdraw).
    function test_D2_rebalanceCannotBeStarvedIntoAHalt() public {
        vm.prank(governor);
        mod.lowerYield(1, 0);
        for (uint256 g = 200_000; g <= 9_000_000; g += 50_000) {
            uint256 s = vm.snapshotState();
            caller.rebalance(mod, address(usds), g);
            assertFalse(mod.leg(1).halted, "a starved rebalance halted the leg");
            vm.revertToState(s);
        }
    }

    /// FUZZ: any honest withdraw cost up to 4.9M (inside the vault: ~4.96M measured at the adapter), any gas limit: the leg is
    /// never halted. Wave-7 judge L5: half the runs step finely through the band just above PULL_GAS, where a starved
    /// withdraw two call levels down could still leave the module PULL_GAS (the 256-run spread missed it).
    function testFuzz_D2_honestHeavyVaultNeverHalts(uint32 cost, uint32 gasLimit, bool viaRebalance) public {
        heavy.setCost(uint256(cost) % 4_900_000);
        uint256 g = gasLimit % 2 == 0 ? 5_050_000 + uint256(gasLimit) % 500_000 : 100_000 + uint256(gasLimit) % 12_000_000;
        if (viaRebalance) {
            vm.prank(governor);
            mod.lowerYield(1, 0);
            caller.rebalance(mod, address(usds), g);
        } else {
            caller.redeem(mod, address(usds), 20_000e18, g);
        }
        assertFalse(mod.leg(1).halted);
    }

    /// Control: a vault that really refuses (burns all it is given) still halts the leg once the call carries PULL_GAS, and
    /// the exit returns 0 with nothing moved (wave-6 J0 kept); with less gas the exit reverts and nothing is written.
    function test_D2_realRefusalStillHalts() public {
        heavy.setRefuse(true);
        uint256 s = vm.snapshotState();
        (bool ok,) = caller.redeem(mod, address(usds), 20_000e18, 3_000_000);
        assertFalse(ok, "under PULL_GAS: reverts");
        assertFalse(mod.leg(1).halted);
        vm.revertToState(s);
        uint256 bal = usd.balanceOf(alice);
        vm.prank(alice);
        uint256 out = mod.redeem{gas: 6_000_000}(address(usds), 20_000e18, 0, alice);
        assertEq(out, 0, "J0: an exit idle cannot serve returns 0");
        assertEq(usd.balanceOf(alice), bal, "nothing taken");
        assertTrue(mod.leg(1).halted, "the refusal halted the leg");
        assertFalse(mod.mintOpen(address(usds)));
    }

    /// CLASS (the other gas-sensitive reads): `poke` writes a band close when the feed or the issuer's freeze flag reads
    /// unreadable, and both are read with all the gas (63/64). Starving them needs the rest of `poke` to finish on the 1/64
    /// kept, which a cheap read (Chainlink, `isBlacklisted`) cannot leave: scan every gas limit, the band never closes while
    /// the feed is in band and nothing is frozen. Both legs (USDC carries a freeze selector; USDS a vault).
    function test_D2_class_starvedPokeNeverClosesTheBand() public {
        address[2] memory legs_ = [address(usdc), address(usds)];
        for (uint256 i; i < 2; ++i) {
            mod.poke(legs_[i]);
            assertFalse(mod.leg(i).bandClosed, "control: in band");
            for (uint256 g = 5_000; g <= 400_000; g += 1_000) {
                uint256 s = vm.snapshotState();
                caller.poke(mod, legs_[i], g);
                assertFalse(mod.leg(i).bandClosed, "a starved poke closed the band");
                assertFalse(mod.leg(i).halted, "a starved poke halted the leg");
                vm.revertToState(s);
            }
        }
    }
}
