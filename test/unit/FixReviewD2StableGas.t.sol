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

    function accrue(uint256 amount) external {
        (bool ok,) = asset().call(abi.encodeWithSignature("mint(address,uint256)", address(this), amount));
        require(ok);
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
    /// @dev Any call at gas `g`; true if it did not revert.
    function run(address target, bytes calldata data, uint256 g) external returns (bool ok) {
        (ok,) = target.call{gas: g}(data);
    }
}

/// Gas limits and the stable module. History: a review of the wave-6 fixes (D2) (a stranger picked a gas limit at which an honest heavy
/// withdraw ran out, and the exit returned 0 with the leg HALTED) was answered by a gas floor, PULL_GAS, that told a starved
/// pull from a refusal before the halt was written (and wave-7 judge L5 re-measured it two call levels down).
/// THE STRUCTURE PASS removes the halt, the floor and the diagnosis: a vault call that fails reverts the
/// transaction. PROPERTY (P5): no caller-chosen gas limit produces a state change: at every gas limit a call either reverts
/// (nothing written) or ends in exactly the state the same call reaches with ample gas. Routes: `redeem` (past idle and
/// within idle), `rebalance` (the withdraw branch and the deposit branch), `poke`, `harvest`, `mint`.
/// CONVERTED: test_D2_noGasLimitFakesARefusal -> test_P5_redeemAtEveryGasLimit; test_D2_rebalanceCannotBeStarvedIntoAHalt ->
/// test_P5_rebalanceAtEveryGasLimit; testFuzz_D2_honestHeavyVaultNeverHalts -> testFuzz_P5_noGasLimitChangesAnOutcome;
/// test_D2_realRefusalStillHalts -> test_P5_aVaultThatBurnsAllItsGasOnlyReverts (a real refusal is not written either);
/// test_D2_class_starvedPokeNeverClosesTheBand -> test_P5_pokeHarvestMintAtEveryGasLimit (now also the vault's views).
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
        vm.prank(governor);
        mod.lowerYield(1, 0); // nothing is booked yet: the switch needs no call
        _govern(abi.encode(SET_YIELD | 1, address(a), uint16(7_500), uint16(2_500), uint128(10_000e18), uint16(2_000)));
        _mint(alice, address(usds), 40_000e18);
        mod.rebalance(address(usds)); // idle 10,000, vault 30,000
        heavy.setCost(4_000_000);
        caller = new D2Caller();
        // the caller pays its own exits and mints
        vm.prank(alice);
        usd.transfer(address(caller), 30_000e18);
        usds.mint(address(caller), 100_000e18);
        vm.startPrank(address(caller));
        usd.approve(address(mod), type(uint256).max);
        usds.approve(address(mod), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev Everything the module stores for both legs, its hub row and what it holds.
    function _state() internal view returns (bytes32) {
        (uint256 bad,) = hub.lossOf(address(mod));
        return keccak256(
            abi.encode(mod.leg(0), mod.leg(1), bad, _hubOutstanding(), usds.balanceOf(address(mod)), usdc.balanceOf(address(mod)), usd.balanceOf(address(mod)), usd.totalSupply())
        );
    }

    /// @dev Run `call` on the module from `caller` at gas `g`; require: the state untouched (it reverted, or `harvest`
    /// returned having recognised nothing because the vault's read did not answer: wave-6 J3), or exactly the state the
    /// ample-gas run reaches. Never a third state. Returns whether it reached the ample-gas state.
    function _atGas(bytes memory data, uint256 g, bytes32 before, bytes32 ample) internal returns (bool landed) {
        uint256 s = vm.snapshotState();
        bool ok = caller.run(address(mod), data, g);
        bytes32 got = _state();
        if (!ok) assertEq(got, before, "P5: a reverted call wrote something");
        else if (got != ample) assertEq(got, before, "P5: a gas limit produced a state the ample-gas call does not");
        landed = got == ample;
        vm.revertToState(s);
    }

    function _ample(bytes memory data) internal returns (bytes32 ample) {
        uint256 s = vm.snapshotState();
        assertTrue(caller.run(address(mod), data, 30_000_000), "control: the call lands with ample gas");
        ample = _state();
        vm.revertToState(s);
    }

    function _scan(bytes memory data, uint256 from, uint256 to, uint256 step) internal returns (uint256 landed, uint256 reverted) {
        bytes32 before = _state();
        bytes32 ample = _ample(data);
        assertTrue(ample != before, "control: the call changes state");
        for (uint256 g = from; g <= to; g += step) {
            if (_atGas(data, g, before, ample)) ++landed;
            else ++reverted;
        }
    }

    /// The reviewer's scan, restated: at no gas limit does an exit that needs the 4M withdraw end anywhere but "reverted" or
    /// "paid in full as with ample gas" (it used to end "returned 0, leg halted").
    function test_P5_redeemAtEveryGasLimit() public {
        bytes memory past = abi.encodeCall(StableModule.redeem, (address(usds), 20_000e18, 0, address(caller)));
        (uint256 landed, uint256 reverted) = _scan(past, 100_000, 7_000_000, 50_000);
        assertGt(landed, 10, "not hollow: some limits land");
        assertGt(reverted, 60, "not hollow: the starved band reverts");
        bytes memory within = abi.encodeCall(StableModule.redeem, (address(usds), 5_000e18, 0, address(caller)));
        (landed, reverted) = _scan(within, 20_000, 1_200_000, 10_000);
        assertGt(landed, 50, "an exit idle covers never needs the vault's withdraw gas");
        assertGt(reverted, 3);
    }

    /// Same for `rebalance`: its withdraw branch (the share cut to 0) and its deposit branch.
    function test_P5_rebalanceAtEveryGasLimit() public {
        vm.prank(governor);
        mod.lowerYield(1, 0);
        bytes memory rb = abi.encodeCall(StableModule.rebalance, (address(usds)));
        (uint256 landed, uint256 reverted) = _scan(rb, 100_000, 9_000_000, 50_000);
        assertGt(landed, 10);
        assertGt(reverted, 60);
    }

    function test_P5_rebalanceDepositAtEveryGasLimit() public {
        _mint(alice, address(usds), 9_000e18); // idle above its buffer: the deposit branch
        bytes memory rb = abi.encodeCall(StableModule.rebalance, (address(usds)));
        (uint256 landed, uint256 reverted) = _scan(rb, 50_000, 3_000_000, 10_000);
        assertGt(landed, 10);
        assertGt(reverted, 3);
    }

    /// The reads: `poke` (feed, freeze flag, and now nothing from the vault is recorded), `harvest` (the vault's `assets`),
    /// `mint` (feed history, freeze flag, the vault's two views). A read starved of gas leaves too little to finish the call.
    function test_P5_pokeHarvestMintAtEveryGasLimit() public {
        heavy.accrue(1_000_000e18);
        _pass(30 days);
        usdsFeed.set(1e8);
        usdcFeed.set(1e8);
        bytes[4] memory calls = [
            abi.encodeCall(StableModule.harvest, (address(usds))),
            abi.encodeCall(StableModule.mint, (address(usds), 1_000e18, 0, address(caller))),
            abi.encodeCall(StableModule.poke, (address(usds))),
            abi.encodeCall(StableModule.poke, (address(usdc)))
        ];
        for (uint256 i; i < 4; ++i) {
            bytes32 before = _state();
            bytes32 ample = _ample(calls[i]);
            // harvest and mint change state; a poke of a leg in band, unfrozen and whole writes nothing with ample gas, so
            // for the two pokes every gas limit must leave the state untouched (a starved feed or freeze read would close
            // the band if the rest of the call could finish on the gas the read left: wave-6 D2 class)
            assertEq(ample != before, i < 2, "control");
            uint256 landed;
            for (uint256 g = 5_000; g <= 600_000; g += 1_000) {
                if (_atGas(calls[i], g, before, ample)) ++landed;
            }
            assertGt(landed, 50, "not hollow");
            assertFalse(mod.leg(1).halted || mod.leg(1).bandClosed || mod.leg(0).bandClosed);
        }
    }

    /// FUZZ: any honest withdraw cost, any gas limit, either route: reverted and untouched, or the ample-gas state.
    function testFuzz_P5_noGasLimitChangesAnOutcome(uint32 cost, uint32 gasLimit, bool viaRebalance) public {
        heavy.setCost(uint256(cost) % 4_900_000);
        uint256 g = gasLimit % 2 == 0 ? 5_050_000 + uint256(gasLimit) % 500_000 : 100_000 + uint256(gasLimit) % 12_000_000;
        bytes memory data;
        if (viaRebalance) {
            vm.prank(governor);
            mod.lowerYield(1, 0);
            data = abi.encodeCall(StableModule.rebalance, (address(usds)));
        } else {
            data = abi.encodeCall(StableModule.redeem, (address(usds), 20_000e18, 0, address(caller)));
        }
        bytes32 before = _state();
        _atGas(data, g, before, _ample(data));
    }

    /// A vault that really refuses (burns all it is given, however much): every call that needs it reverts at every gas
    /// limit and writes nothing (no halt, no share cut, no reported loss); an exit idle covers lands all the same.
    function test_P5_aVaultThatBurnsAllItsGasOnlyReverts() public {
        heavy.setRefuse(true);
        bytes32 before = _state();
        for (uint256 g = 1_000_000; g <= 25_000_000; g += 4_000_000) {
            assertFalse(caller.run(address(mod), abi.encodeCall(StableModule.redeem, (address(usds), 20_000e18, 0, address(caller))), g));
            assertEq(_state(), before, "a refusal was written");
        }
        assertFalse(mod.leg(1).halted);
        assertEq(mod.leg(1).yieldBps, 7_500);
        assertTrue(mod.mintOpen(address(usds)), "the views still say it pays: nothing here knows better");
        assertTrue(caller.run(address(mod), abi.encodeCall(StableModule.redeem, (address(usds), 5_000e18, 0, address(caller))), 1_000_000), "idle exit");
        heavy.setRefuse(false);
        assertTrue(caller.run(address(mod), abi.encodeCall(StableModule.redeem, (address(usds), 20_000e18, 0, address(caller))), 8_000_000), "P4: it pays again, no act");
    }
}
