// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Ledger} from "../../src/Ledger.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {HubBase} from "../utils/HubBase.sol";
import {TestSpoke} from "../utils/HubKit.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Gov} from "../utils/Gov.sol";

/// One transaction of burns and re-mints through a hub spoke (the stable module's redeem / mint route). `ops[i] > 0` mints,
/// `< 0` burns; the caller arranges the net.
contract D1Trip {
    function run(TestSpoke spoke, ImdUSD usd, int256[] calldata ops) external {
        usd.approve(address(spoke), type(uint256).max);
        for (uint256 i; i < ops.length; ++i) {
            if (ops[i] > 0) spoke.mint(address(this), uint256(ops[i]));
            else if (ops[i] < 0) spoke.burnFrom(address(this), uint256(-ops[i]));
        }
    }
}

/// The Ledger route: a borrower contract repays its whole debt and re-borrows it in ONE transaction (a refinance).
contract D1Refi {
    function open(Ledger ledger, IERC20 weth, bytes32 ilk, uint256 coll, uint256 debt) external returns (uint256 id) {
        weth.approve(address(ledger), type(uint256).max);
        id = ledger.open(ilk, 0, Adjust(int256(coll), int256(debt), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
    }

    function refi(Ledger ledger, IERC20 usd, uint256 id, uint256 amount) external {
        usd.approve(address(ledger), type(uint256).max);
        ledger.adjust(id, Adjust(0, -int256(amount), 0, 0, 0, false, type(uint256).max, address(0)));
        ledger.adjust(id, Adjust(0, int256(amount), 0, 0, 0, false, type(uint256).max, address(0)));
    }
}

/// REGRESSION, a review before wave 7 (the review's proof passed before the fix: one holder's same-supply round trip switched
/// the core brake on for everyone for 1-2 h). PROPERTY (the fee-base rule): the core brake's denominator (`ImdUSD.feeBase`) is not
/// lowered by a burn and re-mint (or a repay and re-borrow) of any size and order inside ONE transaction. Across transactions
/// of one bucket it equals the lowest supply standing at a transaction's start (a two-transaction round trip lowers it for
/// 1-2 h: the stated residual). Kept (wave-6 J3, a review before wave 7): a hub mint in the same or an earlier transaction does not
/// lift the brake until it has stood across a bucket boundary, also when it refills a fall.
contract FixReviewD1BrakeRoundTripTest is HubBase {
    uint256 constant MARGIN = 10_000e18;
    D1Trip trip;

    function setUp() public {
        _setUpHub();
        _borrow(alice, 100e18, 100_000e18);
        uint8 k = params.SET_EXOTIC_MARGIN();
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, MARGIN));
        _pass(48 hours);
        Gov.exec(address(params), k);
        house.mint(address(house), 50_000e18);
        mod.mint(address(mod), 50_000e18);
        _pass(3 hours); // the supply has stood for more than a whole bucket
        trip = new D1Trip();
        // the tripper holds 60,000 (any holder: no rights needed beyond a stable-module route)
        vm.prank(alice);
        usd.transfer(address(trip), 60_000e18);
    }

    function _canBorrow() internal returns (bool ok) {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18);
        vm.prank(bob);
        try ledger.open(ETH, uint256(keccak256(abi.encode(vm.getBlockTimestamp(), gasleft()))), Adjust(int256(10e18), int256(1_000e18), 0.05e18, p, n, false, type(uint256).max, address(0))) {
            ok = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), LedgerCommon.Braked.selector, "only the brake refuses");
        }
    }

    function _one(int256 a) internal pure returns (int256[] memory o) {
        o = new int256[](1);
        o[0] = a;
    }

    function _two(int256 a, int256 b) internal pure returns (int256[] memory o) {
        o = new int256[](2);
        (o[0], o[1]) = (a, b);
    }

    /// The reviewer's scenario, inverted: after a 50,000 round trip in one call bob still borrows, now and an hour later.
    function test_D1_roundTripDoesNotSwitchTheBrakeOn() public {
        uint256 allowed = usd.totalSupply() * params.unbackedBrake() / 1e18;
        house.report(MARGIN + allowed * 4 / 5);
        assertTrue(_canBorrow(), "control: under the brake, bob borrows");
        uint256 base = usd.feeBase();
        trip.run(mod, usd, _two(-50_000e18, 50_000e18));
        assertEq(usd.feeBase(), base, "the denominator did not move");
        assertTrue(_canBorrow(), "one holder's round trip did not brake every new borrow");
        _pass(1 hours);
        assertTrue(_canBorrow(), "nor an hour later");
    }

    /// The Ledger route (repay then re-borrow in one transaction: a refinance) leaves no trace either.
    function test_D1_refinanceDoesNotBrakeItsOwnNewDebt() public {
        D1Refi r = new D1Refi();
        weth.mint(address(r), 1_000e18);
        uint256 id = r.open(ledger, IERC20(address(weth)), ETH, 1_000e18, 40_000e18);
        _pass(3 hours);
        uint256 allowed = usd.totalSupply() * params.unbackedBrake() / 1e18;
        house.report(MARGIN + allowed * 4 / 5);
        uint256 base = usd.feeBase();
        r.refi(ledger, IERC20(address(usd)), id, 30_000e18);
        assertEq(usd.feeBase(), base, "repay + re-borrow in one transaction left no trace");
        assertTrue(_canBorrow());
    }

    /// FUZZ: up to 4 transactions inside one hour bucket (several per block when `dt` is 0), each a burn/mint sequence of
    /// any size and order; burns and re-mints may sit in DIFFERENT transactions; the supply ends where it started. The
    /// denominator after equals min(the one before, the lowest supply standing at a transaction's start): a dip inside one
    /// transaction leaves no trace, a dip that stood between transactions counts (the fee-base rule), a refill never lifts it.
    function testFuzz_D1_roundTripsInsideABucketLeaveNoTrace(uint256 seed, uint8 nTx, uint32 startIn, uint16[4] memory dts) public {
        uint256 w = usd.FEE_BASE_WINDOW();
        // start somewhere inside a fresh bucket with room for the transactions after it
        uint256 t0 = (vm.getBlockTimestamp() / w + 1) * w + uint256(startIn) % (w / 2);
        vm.warp(t0);
        vm.roll(block.number + 1);
        ethFeed.set(ethFeed.value());
        uint256 allowed = usd.totalSupply() * params.unbackedBrake() / 1e18;
        house.report(MARGIN + allowed * 9 / 10);
        uint256 base = usd.feeBase();
        assertTrue(_canBorrow(), "control");
        uint256 before = usd.totalSupply();

        nTx = uint8(1 + uint256(nTx) % 4);
        int256 net; // what the trip has burned and not re-minted
        uint256 t = vm.getBlockTimestamp();
        uint256 lowest = base; // the lowest supply standing at a transaction's start
        for (uint256 i; i < nTx; ++i) {
            if (usd.totalSupply() < lowest) lowest = usd.totalSupply();
            t += uint256(dts[i]) % (w / 8); // 0 = same block
            vm.warp(t);
            if (dts[i] % 3 != 0) vm.roll(block.number + 1);
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 n = 1 + r % 3;
            int256[] memory ops = new int256[](n + (i + 1 == nTx ? 1 : 0));
            for (uint256 j; j < n; ++j) {
                uint256 rr = uint256(keccak256(abi.encode(r, j)));
                int256 a;
                if (rr % 2 == 0) {
                    // burn up to what the trip holds now (after this tx's earlier ops)
                    // up to what the trip holds now and what the spoke's row has outstanding (the hub's OverBurn)
                    uint256 held = uint256(int256(usd.balanceOf(address(trip))) + _sum(ops, j));
                    uint256 row = uint256(int256(uint256(_r(0).outstanding)) + _sum(ops, j));
                    if (row < held) held = row;
                    a = -int256(held == 0 ? 0 : 1 + (rr >> 8) % held);
                } else {
                    // up to 40,000 and the room the hub leaves the spoke after this tx's earlier ops (else the hub's
                    // OverCap: a harness bound, not the property)
                    int256 room = int256(hub.room(address(mod))) - _sum(ops, j);
                    uint256 cap = room > 0 ? uint256(room) : 0;
                    if (cap > 40_000e18) cap = 40_000e18;
                    a = cap == 0 ? int256(0) : int256(1 + (rr >> 8) % cap);
                }
                ops[j] = a;
                net += a;
            }
            if (i + 1 == nTx) ops[n] = -net; // the last transaction brings the supply back
            if (i + 1 == nTx) net = 0;
            trip.run(mod, usd, ops);
        }
        ethFeed.set(ethFeed.value());
        assertEq(usd.totalSupply(), before, "the round trips end at the same supply");
        assertEq(usd.feeBase(), lowest, "the denominator is the lowest supply standing at a transaction's start");
        if (nTx == 1) {
            assertEq(usd.feeBase(), base, "a dip inside one transaction lowered the brake's denominator");
            assertTrue(_canBorrow(), "the brake switched on");
        }
    }

    /// The input a mutant run found (it reverted OverCap before the harness bounded mints by the spoke's room).
    function test_D1_roundTripFoundInput() public {
        testFuzz_D1_roundTripsInsideABucketLeaveNoTrace(
            1165880212235167643329219155, 3, 17, [uint16(10), uint16(27), uint16(65533), uint16(5)]
        );
    }

    /// FUZZ: transactions that EACH end at the same supply never lower it, wherever they land (across bucket boundaries too).
    function testFuzz_D1_netZeroTransactionsAnywhere(uint256 seed, uint32[3] memory dts) public {
        uint256 base = usd.feeBase();
        uint256 t = vm.getBlockTimestamp();
        for (uint256 i; i < 3; ++i) {
            t += uint256(dts[i]) % (3 hours);
            vm.warp(t);
            vm.roll(block.number + 1);
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            int256 a = int256(1 + r % 50_000e18); // the spoke's row has ~52,000 outstanding (a burn past it is OverBurn)
            trip.run(mod, usd, r % 2 == 0 ? _two(-a, a) : _two(a, -a));
            assertEq(usd.feeBase(), base, "a net-zero transaction lowered the denominator");
        }
    }

    /// FUZZ (J3 kept): a hub mint at any moment counts in the denominator only once it has stood across a bucket boundary:
    /// in its own bucket and the next, the brake divides by the supply before it.
    function testFuzz_J3_hubMintDoesNotCountUntilItStood(uint32 at, uint32 later, uint96 m) public {
        uint256 w = usd.FEE_BASE_WINDOW();
        uint256 amount = 1e18 + uint256(m) % 200_000e18;
        vm.warp(vm.getBlockTimestamp() + uint256(at) % (2 * w));
        vm.roll(block.number + 1);
        uint256 standing = usd.totalSupply();
        uint256 b = vm.getBlockTimestamp() / w;
        mod.mint(address(mod), amount);
        assertLe(usd.feeBase(), standing, "the next transaction");
        uint256 t = vm.getBlockTimestamp() + uint256(later) % (2 * w);
        if (t / w > b + 1) t = (b + 2) * w - 1;
        vm.warp(t);
        vm.roll(block.number + 1);
        assertLe(usd.feeBase(), standing, "counted before it stood across a boundary");
        // a mint or burn in the later bucket records that bucket's start: the bucket before it must still be kept
        trip.run(mod, usd, _two(-1e18, 1e18));
        assertLe(usd.feeBase(), standing, "counted before it stood across a boundary (after a record)");
        vm.warp((b + 2) * w);
        assertEq(usd.feeBase(), standing + amount, "counted once it stood");
    }

    function _sum(int256[] memory ops, uint256 n) internal pure returns (int256 s) {
        for (uint256 i; i < n; ++i) s += ops[i];
    }
}
