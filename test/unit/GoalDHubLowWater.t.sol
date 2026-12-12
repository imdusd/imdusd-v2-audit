// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit hub F1 (info) and F2 (info): STATED, not changed (MinterHub.reserveLow NatSpec + the operator runbook, not public). The item's
// proofs are kept as pins of the statements: a hostile unfrozen spoke's report -> restore round trip zeroes the mark for gas
// (liveness only; the cure is freeze), and a spoke's parked mint lifts the exotic ceiling by at most room x reserveMultiple.

import {Test} from "forge-std/Test.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {MinterHub} from "src/hub/MinterHub.sol";
import {Gov} from "../utils/Gov.sol";

contract LwStub {}

/// A spoke whose code is the attacker's (threat model: a hostile spoke).
contract LwSpoke {
    MinterHub public hub;

    constructor(MinterHub h) {
        hub = h;
        h.token().approve(address(h), type(uint256).max);
    }

    function mint(address to, uint256 a) external { hub.mint(to, a); }
    function pay(uint256 a) external { hub.payReserve(a); }
    function report(uint256 a) external returns (uint256) { return hub.reportLoss(a); }
    function restore(uint256 a) external returns (uint256) { return hub.restore(a); }
    function burn(uint256 a) external { hub.burn(a); }
    function give(address to, uint256 a) external { hub.token().transfer(to, a); }
    function repay(uint256 i, uint256 a) external { hub.repayReserve(i, a); }

    /// k round trips of its own outstanding: reportLoss(x) (the reserve burns x) then restore(x) (the hub mints x back).
    function roundTrips(uint256 x, uint256 k) external {
        for (uint256 j; j < k; ++j) {
            hub.reportLoss(x);
            hub.restore(x);
        }
    }

    /// One transaction: park `a`, try both reserve applies, un-park as a covered loss.
    function sandwich(uint256 a) external {
        hub.mint(address(this), a);
        hub.payReserve(a);
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x03)) {} catch {}
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x01)) {} catch {}
        hub.reportLoss(a);
    }
}

contract LwBase is Test {
    ImdUSD usd;
    MinterHub hub;
    LwSpoke plain; // row 0, non-exotic
    LwSpoke exo; // row 1, exotic
    address gov = address(0x5AFE);
    address treasury = address(0x7EA5);
    address ledger;
    uint128 constant FLOOR = 100_000e18;
    uint32 constant MULT = 3; // the deploy config's reserveMultiple (script/DeployConfig.sol:218)
    uint256 constant R = 100_000e18;
    uint128 constant ROOM = 200_000e18;

    function _deploy() internal {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(gov), treasury, 2_000_000e18, FLOOR, FLOOR, MULT);
        ledger = address(new LwStub());
        usd.wire(ledger, address(hub), address(new LwStub()));
        plain = new LwSpoke(hub);
        exo = new LwSpoke(hub);
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](2);
        rows[0] = MinterHub.NewSpoke(address(plain), ROOM, false, 0);
        rows[1] = MinterHub.NewSpoke(address(exo), uint128(FLOOR), true, 0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), rows));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x10);
        vm.prank(ledger);
        usd.mint(address(hub), R); // a real, paid reserve of R (a Ledger borrow to the hub)
    }
}

contract HubLowWaterTest is LwBase {
    function setUp() public {
        _deploy();
    }

    /// C3: hub.mint never names the hub.
    function testFuzz_C3_mintToHubRefused(uint256 a) public {
        a = bound(a, 0, ROOM);
        vm.expectRevert(MinterHub.BadConfig.selector);
        plain.mint(address(hub), a);
    }

    /// C2 (reserve units): a spoke's own mint parked BEFORE the propose lifts the reserve figure the apply reads by at most its
    /// room; the exotic CEILING (floor + reserve x multiple) is lifted by that times reserveMultiple.
    function testFuzz_C2_parkedBeforeProposeBoundedByRoom(uint256 x) public {
        x = bound(x, 1e18, ROOM);
        plain.mint(address(plain), x);
        plain.pay(x); // parked before the propose
        uint128 cap = uint128(FLOOR + (R + x) * MULT);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), cap));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x01);
        plain.report(x); // un-park after the apply: the reserve burns it, covered_x stays on the row
        uint256 honestCeiling = FLOOR + hub.reserve() * MULT;
        uint256 lift = hub.exoticCap() - honestCeiling;
        assertLe(lift, uint256(x) * MULT, "reserve-unit bound (room x multiple)");
        assertEq(hub.usedOf(0), x, "room spent stays spent");
    }

    /// C2 as worded in the sheet / README:607 ("lifts the exotic ceiling ... bounded by the spoke's room"): FAILS for MULT > 1.
    function testFuzz_F2_known_ceilingLiftAtMostRoomTimesMultiple(uint256 x) public {
        x = bound(x, 1e18, ROOM);
        plain.mint(address(plain), x);
        plain.pay(x);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(FLOOR + (R + x) * MULT)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x01);
        plain.report(x);
        uint256 lift = hub.exoticCap() - (FLOOR + hub.reserve() * MULT);
        assertLe(lift, x * MULT, "F2 (stated): the ceiling lift is at most room x reserveMultiple");
    }

    /// P1 as worded: "judged at apply on the LOWEST RESERVE since it was proposed". A spoke's reportLoss -> restore round
    /// trip leaves the reserve where it was (lowest R - x) but lowers the mark by x each time, so k trips in one transaction
    /// zero it and a RELEASE_RESERVE that the reserve satisfied at every instant since the propose cannot apply. Repeatable
    /// before every re-propose at no cost while the row is unfrozen.
    function testFuzz_F1_known_roundTripsZeroTheMark(uint256 x, uint256 amt) public {
        amt = bound(amt, 1e18, R / 2);
        x = bound(x, (R - amt) / 40 + 1, R - amt); // (bounded loop: at most ~41 round trips) // the reserve never goes under R - x >= amt
        plain.mint(address(plain), x); // ordinary outstanding (lent out or held)
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), amt)); // release amt of the R the reserve holds
        plain.roundTrips(x, (R - amt) / x + 1); // one transaction, any block in the 48 h
        assertEq(hub.reserve(), R, "reserve unchanged");
        assertEq(hub.totalCovered(), 0, "nothing left covered");
        assertEq(hub.usedOf(0), x, "row unchanged");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        // F1 (stated, liveness only): the mark fell by gross outflow, so the matured release is refused although the reserve
        // never stood under R - x >= amt; nothing moved or was mis-minted. The cure (test_P1_freezeEndsFreeRoundTrips) is freeze.
        vm.expectRevert();
        Gov.exec(address(hub), 0x03);
        assertEq(hub.reserve(), R, "no imdUSD moved");
        assertEq(usd.balanceOf(treasury), 0);
    }

    function testFuzz_P1_roundTrip_control(uint256 x, uint256 amt) public {
        amt = bound(amt, 1e18, R / 2);
        x = bound(x, 1e18, R - amt);
        plain.mint(address(plain), x);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), amt));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x03);
        assertEq(usd.balanceOf(treasury), amt);
    }

    /// The freeze is the Safe's remedy: once frozen, restore mints nothing back, so the round trip is no longer free.
    function test_P1_freezeEndsFreeRoundTrips() public {
        plain.mint(address(plain), 10_000e18);
        vm.prank(gov);
        hub.freeze(0);
        plain.report(10_000e18);
        assertEq(plain.restore(10_000e18), 0);
        assertEq(hub.reserve(), R - 10_000e18);
    }
}
