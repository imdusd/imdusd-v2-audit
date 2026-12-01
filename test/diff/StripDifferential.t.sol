// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {CoreRig} from "./CoreRig.sol";
import {HouseRig} from "./HouseRig.sol";

/// @notice DIFFERENTIAL FUZZ: the pre-strip system (test/diff/before: every mechanism, exotic types
/// simply not listed) and the stripped core (src/) receive the SAME random sequence of blue-chip actions on one shared clock:
/// borrows, repays, deposits, withdrawals, rate changes, redemptions, liquidations (with and without a standing bid), sleeve
/// deposits and conversions, price moves (inside and past the BTC legs' skew), staleness and time. After every step both
/// must agree on success or failure, return or revert data, and the whole readable state: every position, every type total,
/// base rates, marks, balances, supply, Treasury, bad debt and the sleeve.
/// PROPERTY: for blue-chip types the strip changed no behaviour.
contract StripDifferentialTest is Test {
    CoreRig core;
    HouseRig house;
    uint256[7] okCount; // successful actions per op (both sides agree), so a hollow run is caught

    function setUp() public {
        vm.warp(1_800_000_000);
        core = new CoreRig();
        house = new HouseRig();
        assertEq(keccak256(core.state()), keccak256(house.state()), "same start");
    }

    function _same(string memory where) internal {
        bytes memory a = core.state();
        bytes memory b = house.state();
        if (keccak256(a) != keccak256(b)) {
            emit log_named_bytes("core ", a);
            emit log_named_bytes("house", b);
            revert(string.concat("state differs after ", where));
        }
    }

    function _step(uint256 seed) internal {
        uint256 r = uint256(keccak256(abi.encode(seed)));
        uint8 kind = uint8(r % 10);
        if (kind == 0) {
            // prices: ETH 800..4,000; BTC median 20k..120k with a spot within +-5% (past the 2% skew a third of the time)
            uint256 eth = 800e18 + (r >> 8) % 3_200e18;
            uint256 btc = 20_000e28 + (r >> 80) % 100_000e28;
            uint256 dev = (r >> 160) % 1_000; // bps
            uint256 spot = (r >> 200) % 2 == 0 ? btc + btc * dev / 20_000 : btc - btc * dev / 20_000;
            core.setPrices(eth, btc, spot);
            house.setPrices(eth, btc, spot);
        } else if (kind == 1) {
            uint256 dt = (r >> 8) % 3 days;
            vm.warp(vm.getBlockTimestamp() + dt);
            if ((r >> 100) % 4 != 0) {
                core.refresh();
                house.refresh();
            }
        } else if (kind == 2) {
            core.accrue();
            house.accrue();
        } else {
            uint8 op = uint8((r >> 8) % 7);
            if (kind >= 6) op = 0; // adjusts are most of what borrowers do
            uint256 u = (r >> 16) % 4;
            uint256 k = (r >> 24) % 2;
            int256 dColl = _signed(r >> 32, k == 0 ? 50e18 : 2e8);
            int256 dDebt = _signed(r >> 96, 80_000e18);
            uint64 rate = uint64(0.01e18 + (r >> 160) % 0.2e18);
            (bool okC, bytes memory retC) = core.act(op, u, k, dColl, dDebt, rate);
            (bool okH, bytes memory retH) = house.act(op, u, k, dColl, dDebt, rate);
            assertEq(okC, okH, "same success");
            assertEq(retC, retH, "same return / revert data");
            if (okC) ++okCount[op % 7];
        }
        _same(vm.toString(seed));
    }

    function _signed(uint256 r, uint256 scale) internal pure returns (int256) {
        int256 v = int256(r % scale);
        return (r >> 120) % 3 == 0 ? -v : v;
    }


    function _both(uint8 op, uint256 u, uint256 k, int256 dColl, int256 dDebt, uint64 rate) internal returns (bool) {
        (bool okC, bytes memory retC) = core.act(op, u, k, dColl, dDebt, rate);
        (bool okH, bytes memory retH) = house.act(op, u, k, dColl, dDebt, rate);
        assertEq(okC, okH, "same success");
        assertEq(retC, retH, "same return / revert data");
        _same("scenario step");
        return okC;
    }

    /// A crash over a full book: every position liquidated, some by the sleeve's standing bid (legs agree), some by the
    /// caller (BTC legs apart past the skew), some partial (target buffer 0: full close here), some with bad debt.
    function testFuzz_crashLiquidatesTheSame(uint256 seed, bool legsApart) public {
        _both(6, 0, 0, 0, 0, 0); // the depositor borrows 50k
        _both(4, 0, 0, 0, 40_000e18, 0); // and deposits 40k in the sleeve
        vm.warp(vm.getBlockTimestamp() + 2 days);
        core.refresh();
        house.refresh();
        _both(5, 0, 0, 0, 0, 0); // converts
        for (uint256 u; u < 4; ++u) {
            uint256 r = uint256(keccak256(abi.encode(seed, u)));
            uint64 rate = uint64(0.01e18 + r % 0.1e18);
            // ETH: 10 ETH at $2,000, 13,000-14,200 debt (near the 140% line); BTC: 0.5 BTC at $60k, 19,000-19,900 debt (150%)
            assertTrue(_both(0, u, 0, 10e18, int256(13_000e18 + (r >> 64) % 1_200e18), rate), "eth open");
            assertTrue(_both(0, u, 1, 0.5e8, int256(19_000e18 + (r >> 128) % 900e18), rate), "btc open");
        }
        uint256 drop = 10 + seed % 50; // 10..59 %
        uint256 btc = 60_000e28 * (100 - drop) / 100;
        uint256 spot = legsApart ? btc * 97 / 100 : btc;
        core.setPrices(2_000e18 * (100 - drop) / 100, btc, spot);
        house.setPrices(2_000e18 * (100 - drop) / 100, btc, spot);
        uint256 liquidated;
        for (uint256 u; u < 4; ++u) {
            for (uint256 k; k < 2; ++k) {
                // op 3: user u liquidates user u+1's position of type k
                if (_both(3, (u + 3) % 4, k, 0, 0, 0)) ++liquidated;
            }
        }
        assertGt(liquidated, 0, "a crash liquidates");
    }

    function testFuzz_blueChipBehaviourUnchanged(uint256 seed) public {
        for (uint256 i; i < 40; ++i) _step(uint256(keccak256(abi.encode(seed, i))));
    }

    /// A long fixed run: liquidations and redemptions need a populated book, which short fuzz runs reach rarely.
    function test_longRunMatches() public {
        for (uint256 i; i < 400; ++i) _step(uint256(keccak256(abi.encode("long", i))));
        string[7] memory names = ["adjust", "setRate", "redeem", "liquidate", "sleeveDeposit", "realize", "fund"];
        for (uint256 o; o < 7; ++o) emit log_named_uint(names[o], okCount[o]);
        assertGt(okCount[0], 20, "borrowing happened");
        assertGt(okCount[2], 0, "redemptions happened");
        assertGt(okCount[3], 0, "liquidations happened");
    }
}
