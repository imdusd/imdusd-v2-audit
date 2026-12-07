// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PegHookTest} from "./PegHook.t.sol";

/// @notice Goal audit (job 92cb2435) peg-toll-hook F1: the toll is priced on the path, so a push pays the
/// same toll however it is split: one swap or many, in one transaction or over several blocks, exact input or exact output.
/// The goal proofs (split at the -1% wall: ~1/7 of the toll; two swaps over the wall: 30%) fail before the fix; here the split
/// must equal the single swap within rounding: a wei per piece (each swap's toll rounds down) plus 1e-9 relative.
abstract contract GoalEPegTollTest is PegHookTest {
    using StateLibrary for IPoolManager;

    uint256 constant REL = 1e9; // 1e-9 relative

    /// Same toll within rounding: each of the `pieces` swaps rounds its toll down by under a wei, plus 1e-9 relative.
    function _same(uint256 split, uint256 single, uint256 pieces, string memory why) internal pure {
        uint256 diff = split > single ? split - single : single - split;
        assertLe(diff, pieces + 1 + single * REL / 1e18, why);
    }

    function _tolls() internal view returns (uint256) {
        return _claims(_quoteCur()) + _claims(_stableCur());
    }

    /// Swap to `ticks` from the peg by exact output (the unspecified side is then the input, fee included).
    function _moveToOut(int24 ticks) internal {
        int24 t = hook.pegTick();
        uint160 limit = TickMath.getSqrtPriceAtTick(hook.stableIsToken0() ? t + ticks : t - ticks);
        (uint160 now_,,,) = pm.getSlot0(key.toId());
        if (now_ == limit) return;
        router.swap(key, SwapParams(limit < now_, int256(1e30), limit));
    }

    /// The toll of moving from the peg to `end_` in one swap, then the same move cut at `cuts` (each a fraction of the way,
    /// in ticks), optionally one block apart and optionally by exact output.
    function _singleVsSplit(int24 end_, int24[] memory cuts, bool blocks, bool exactOut) internal returns (uint256 single, uint256 split) {
        uint256 snap = vm.snapshotState();
        uint256 t0 = _tolls();
        exactOut ? _moveToOut(end_) : _moveTo(end_);
        single = _tolls() - t0;
        vm.revertToState(snap);
        t0 = _tolls();
        for (uint256 i; i < cuts.length; ++i) {
            exactOut ? _moveToOut(cuts[i]) : _moveTo(cuts[i]);
            if (blocks) {
                vm.roll(vm.getBlockNumber() + 1);
                vm.warp(vm.getBlockTimestamp() + 12);
            }
        }
        exactOut ? _moveToOut(end_) : _moveTo(end_);
        split = _tolls() - t0;
        vm.revertToState(snap);
    }

    function _even(int24 end_, uint256 pieces) internal pure returns (int24[] memory cuts) {
        cuts = new int24[](pieces - 1);
        for (uint256 i = 1; i < pieces; ++i) {
            cuts[i - 1] = int24(int256(i)) * end_ / int24(int256(pieces));
        }
    }

    // ---------------------------------------------------------------- the goal proofs

    /// C2: a sell from $1 to just past the -1% wall, one swap vs 20..100 pieces (was ~14% of the single-swap toll).
    function testFuzz_F1_splitAtWallPaysTheSameToll(uint8 endT, uint8 n) public {
        int24 end_ = -int24(uint24(bound(endT, 101, 105)));
        uint256 pieces = bound(n, 20, 100);
        (uint256 single, uint256 split) = _singleVsSplit(end_, _even(end_, pieces), false, false);
        assertGt(single, 0);
        _same(split, single, pieces, "a split pays a different toll");
    }

    /// Two swaps in one block, stop just inside the -1% wall, then step over it (was 30% of the single-swap toll).
    function test_F1_twoSwapsOverTheWallPayTheSameToll() public {
        int24[] memory cuts = new int24[](1);
        cuts[0] = -99;
        (uint256 single, uint256 split) = _singleVsSplit(-105, cuts, false, false);
        assertGt(single, 0);
        _same(split, single, 2, "two swaps over the wall pay a different toll");
    }

    // ---------------------------------------------------------------- the property, fuzzed

    /// A sell (or a buy above $1) of any size, cut anywhere into up to 8 pieces, one block or several, exact input or exact
    /// output, over a liquidity profile with extra positions the swaps cross: the same toll within rounding.
    function testFuzz_splitAnyWayPaysTheSameToll(
        int16 endT,
        int16[7] memory rawCuts,
        uint8 used,
        bool blocks,
        bool exactOut,
        int16[2] memory lpLo,
        uint8[2] memory lpW,
        uint64[2] memory lpL
    ) public {
        // Extra LPs: two positions anywhere within ±400 ticks, any width, up to 5x the base liquidity.
        int24 pt = hook.pegTick();
        for (uint256 i; i < 2; ++i) {
            int24 lo = pt + int24(int256(bound(lpLo[i], -400, 380)));
            int24 hi = lo + int24(uint24(bound(lpW[i], 1, 200)));
            uint256 liq = bound(lpL[i], 1e15, 1e20);
            router.addLiquidity(key, ModifyLiquidityParams(lo, hi, int256(liq), bytes32(i + 1)));
        }
        // The end: a sell to -0.3% .. -3.5%, or a buy to +0.3% .. +3.5%.
        int24 end_ = int24(bound(endT, -350, 350));
        if (end_ > -30 && end_ < 30) end_ = end_ < 0 ? -30 : int24(30);
        uint256 k = bound(used, 0, 7);
        int24[] memory cuts = new int24[](k);
        for (uint256 i; i < k; ++i) {
            // monotone toward the end, from the peg
            int24 c = int24(int256(bound(rawCuts[i], 0, 1000))) * end_ / 1000;
            cuts[i] = c;
        }
        // sort in the direction of travel
        for (uint256 i; i < k; ++i) {
            for (uint256 j = i + 1; j < k; ++j) {
                bool out = end_ < 0 ? cuts[j] > cuts[i] : cuts[j] < cuts[i];
                if (out) (cuts[i], cuts[j]) = (cuts[j], cuts[i]);
            }
        }
        (uint256 single, uint256 split) = _singleVsSplit(end_, cuts, blocks, exactOut);
        _same(split, single, k + 1, "a split pays a different toll");
    }

    /// A swap that first moves toward $1 and then past it pays only for the part away from $1: the same as the two swaps.
    function test_crossingThePegPaysOnlyTheAwayPart() public {
        _moveTo(50); // above $1
        int24[] memory cuts = new int24[](1);
        cuts[0] = 0;
        (uint256 single, uint256 split) = _singleVsSplit(-150, cuts, false, false);
        assertGt(single, 0);
        _same(split, single, 2, "crossing the peg");
    }

    /// The single swap pays the AVERAGE rate over its path, not the end's: a push from $1 to -1.05% pays far less than 5.75%
    /// of its output, and more than nothing (the wall slices pay the wall).
    function test_singleSwapPaysThePathAverage() public {
        uint256 t0 = _tolls();
        uint256 q0 = usdc.balanceOf(address(router));
        _moveTo(-105);
        uint256 toll = _tolls() - t0;
        uint256 out = usdc.balanceOf(address(router)) - q0; // the router's quote received (after the toll)
        uint256 endRate = hook.surchargeFor(_sqrtAt(-105), _sells(true));
        assertLt(toll * 1_000_000, (out + toll) * endRate / 3, "not the end's rate");
        assertGt(toll, 0);
    }

    /// A review (FR-3): the first swap past the band straight after `initialize` (no settling swap first, unlike every
    /// setUp) works and is tolled: `beforeInitialize` sets the path's start. Without it the walk starts at price 0 and reverts.
    function test_FR3_firstSwapPastTheBandAfterInitialize() public {
        _openPeg(0); // a fresh hook and pool, opened at the peg price, no swap yet
        assertEq(hook.lastSqrtPriceX96(), hook.pegSqrtPriceX96(), "the start is set at initialize");
        _fund(address(router), 50_000_000e18, 50_000_000e6);
        int24 t = hook.pegTick();
        router.addLiquidity(key, ModifyLiquidityParams(t - 1000, t + 1000, 2e19, 0));
        uint256 t0 = _tolls();
        _moveTo(-105); // the first swap of the pool, past the band and the -1% wall
        assertGt(_tolls() - t0, 0, "the first swap past the band pays the toll");
        (uint160 now_,,,) = pm.getSlot0(key.toId());
        assertEq(hook.lastSqrtPriceX96(), now_, "the start moves to the swap's end");
    }

    // ---------------------------------------------------------------- goal 2 F1 (P1)
    /// PROPERTY (P1): a split pays what one swap over the same path pays, within one unit per swap, wherever a piece ends.
    /// `afterSwap`'s early return tested the WHOLE-pip rate, so a piece ending in the sliver past +-0.25% where the rate is
    /// positive in FINE units but under one pip paid nothing, and moved the next piece's start past the sliver. The early
    /// return now tests the FINE rate (the path's own unit). Both directions; each FAILS before the fix.
    function _edgeF1(bool buy) internal view returns (uint160 x) {
        bool zf = _sells(!buy);
        uint160 a = _sqrtAt(buy ? int24(24) : int24(-24));
        uint160 b = _sqrtAt(buy ? int24(26) : int24(-26));
        (uint160 lo, uint160 hi) = a < b ? (a, b) : (b, a);
        bool awayIsUp = buy == hook.stableIsToken0();
        for (uint256 i; i < 200; ++i) {
            uint160 m = uint160((uint256(lo) + hi) / 2);
            bool zero = hook.surchargeFor(m, zf) == 0;
            if (zero == awayIsUp) lo = m;
            else hi = m;
            if (hi - lo <= 1) break;
        }
        x = awayIsUp ? lo : hi;
    }

    function _pushF1(uint160 limit) internal {
        (uint160 now_,,,) = pm.getSlot0(key.toId());
        router.swap(key, SwapParams(limit < now_, -int256(1e30), limit));
    }

    function _splitAtSubPipEdge(bool buy) internal {
        int24 t = hook.pegTick();
        _fund(address(router), 5_000_000_000e18, 5_000_000_000e6);
        router.addLiquidity(key, ModifyLiquidityParams(t - 1000, t + 1000, 2e21, bytes32(uint256(9))));
        uint160 x = _edgeF1(buy);
        assertEq(hook.surchargeFor(x, _sells(!buy)), 0, "a whole-pip rate of 0 at the cut");
        uint160 end_ = _sqrtAt(buy ? int24(63) : int24(-63));
        uint256 snap = vm.snapshotState();
        uint256 t0 = _tolls();
        _pushF1(end_);
        uint256 single = _tolls() - t0;
        vm.revertToState(snap);
        t0 = _tolls();
        _pushF1(x);
        _pushF1(end_);
        uint256 split = _tolls() - t0;
        assertGt(single, 0);
        assertLe(single > split ? single - split : 0, 2, "P1: a split pays less than one swap by more than a wei per swap");
    }

    function test_F1g2_splitAtSubPipEdgeBuy() public {
        _splitAtSubPipEdge(true);
    }

    function test_F1g2_splitAtSubPipEdgeSell() public {
        _splitAtSubPipEdge(false);
    }
}


contract GoalEPegToll0Test is GoalEPegTollTest {
    function _quoteAddr() internal pure override returns (address) {
        return address(0xFFfFfFffFFfffFFfFFfFFFFFffFFFffffFfFFFfF);
    }
}

contract GoalEPegToll1Test is GoalEPegTollTest {
    function _quoteAddr() internal pure override returns (address) {
        return address(0x0000000000000000000000000000000000001001);
    }
}
