// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Migrator} from "../../src/Migrator.sol";
import {Gov} from "../utils/Gov.sol";

contract W7HubStub {}

/// A hostile spoke: parks its own fresh mint in the reserve around the two applies and takes it back out as a covered loss.
contract W7ParkSpoke {
    MinterHub public hub;

    constructor(MinterHub h) {
        hub = h;
        h.token().approve(address(h), type(uint256).max);
    }

    function mint(address to, uint256 a) external {
        hub.mint(to, a);
    }

    function pay(uint256 a) external {
        hub.payReserve(a);
    }

    function report(uint256 a) external {
        hub.reportLoss(a);
    }

    function restore(uint256 a) external {
        hub.restore(a);
    }

    function restoreThenReport(uint256 a) external {
        hub.restore(a);
        hub.reportLoss(a);
    }

    /// One transaction: park `a`, apply RELEASE_RESERVE then SET_EXOTIC_CAP (each may revert), un-park `a`.
    function sandwich(uint256 a) external returns (bool released, bool raised) {
        hub.mint(address(this), a);
        hub.payReserve(a);
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x03)) {
            released = true;
        } catch {}
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x01)) {
            raised = true;
        } catch {}
        hub.reportLoss(a);
    }
}

/// WAVE 7, panel 1 (hub + brake), judge job d9aa6add-e480-4950-b01a-ab91f039f97c.
/// L1  P1 / C1: imdUSD in the reserve only around an apply backs nothing: the low-water mark falls BY every outflow, so the
///     two reserve kinds can never both apply on the same reserve, whatever a spoke parks inside the applying transaction.
contract AuditW7JudgeHubReserveLowTest is Test {
    ImdUSD usd;
    MinterHub hub;
    W7ParkSpoke spoke;
    address gov = address(0x5AFE);
    address treasury = address(0x7EA5);
    address ledger;
    uint128 constant FLOOR = 100_000e18;
    uint32 constant MULT = 3;
    uint256 constant R = 100_000e18;
    uint256 releaseId;
    uint256 raiseId;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(gov), treasury, 1_000_000e18, FLOOR, FLOOR, MULT);
        ledger = address(new W7HubStub());
        usd.wire(ledger, address(hub), address(new W7HubStub()));
        spoke = new W7ParkSpoke(hub);
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(address(spoke), 300_000e18, false, 0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), rows));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x10);
        vm.prank(ledger);
        usd.mint(address(hub), R); // a real reserve of R
        vm.startPrank(gov);
        releaseId = Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), R)); // release all of it
        raiseId = Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(FLOOR + R * MULT))); // or raise the exotic cap on it
        vm.stopPrank();
        assertEq(hub.reserveLowOf(releaseId), R);
        assertEq(hub.reserveLowOf(raiseId), R);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
    }

    function test_L1_control_releaseThenRaiseRefused() public {
        Gov.exec(address(hub), 0x03);
        assertEq(hub.reserveLowOf(raiseId), 0);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01);
    }

    function test_L1_parkedMintDoesNotHideTheRelease() public {
        (bool released, bool raised) = spoke.sandwich(R);
        assertFalse(released && raised, "both reserve loosenings applied on the same reserve");
        assertLe(hub.exoticCap(), hub.exoticFloor() + hub.reserve() * hub.reserveMultiple(), "exotic cap over its ceiling");
    }

    /// The cover variant: the parked mint is covered (burned) inside the window before the release applies.
    function test_L1_coverOutflowLowersTheMarkToo() public {
        spoke.mint(address(spoke), R);
        spoke.pay(R); // reserve 2R, mark R
        spoke.report(R); // the reserve covers the spoke's own loss: burns R; the mark falls by R
        assertEq(hub.reserveLowOf(raiseId), 0, "the mark did not fall by the cover");
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01);
    }
}

/// L2  C1 / C10: a FROZEN row's restore mints nothing back into the reserve: neither the core brake's exotic-margin move nor
///     the exotic ceiling lift is reachable once the Safe freezes the row (room 0).
contract AuditW7JudgeHubRestoreFrozenTest is Test {
    ImdUSD usd;
    MinterHub hub;
    W7ParkSpoke stable;
    W7ParkSpoke exotic;
    address gov = address(0x5AFE);
    address treasury = address(0x7EA5);
    uint128 constant FLOOR = 100_000e18;
    uint32 constant MULT = 3;
    uint256 constant MARGIN = 15_000e18;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(gov), treasury, 1_000_000e18, FLOOR, FLOOR, MULT);
        usd.wire(address(new W7HubStub()), address(hub), address(new W7HubStub()));
        stable = new W7ParkSpoke(hub);
        exotic = new W7ParkSpoke(hub);
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](2);
        rows[0] = MinterHub.NewSpoke(address(stable), 300_000e18, false, 0);
        rows[1] = MinterHub.NewSpoke(address(exotic), 100_000e18, true, 0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), rows));
        vm.warp(block.timestamp + 48 hours);
        Gov.exec(address(hub), 0x10);
        stable.mint(address(stable), 100_000e18);
        stable.pay(30_000e18);
        exotic.mint(address(exotic), 40_000e18);
        exotic.report(30_000e18); // covered_1 = 30k, reserve 0
        exotic.report(10_000e18); // bad_1 = 10k (the reserve is empty)
        vm.prank(gov);
        hub.freeze(1);
        assertEq(hub.room(address(exotic)), 0);
    }

    function _hubPartOfTheBrake() internal view returns (uint256) {
        uint256 h = hub.unbacked();
        uint256 e = hub.exoticUnbacked();
        uint256 m = e < MARGIN ? e : MARGIN;
        return h > m ? h - m : 0;
    }

    function test_L2_frozenExoticRowCannotMoveANonExoticLossUnderTheMargin() public {
        stable.report(12_000e18);
        assertEq(_hubPartOfTheBrake(), 12_000e18);
        try exotic.restoreThenReport(12_000e18) {} catch {}
        assertEq(_hubPartOfTheBrake(), 12_000e18, "a frozen spoke with no room lowered the core brake");
    }

    function test_L2_frozenExoticRowCannotLiftTheExoticCeilingWithRestore() public {
        try exotic.restore(30_000e18) {} catch {}
        vm.prank(gov);
        try Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(FLOOR + 30_000e18 * MULT))) {} catch {}
        vm.warp(block.timestamp + 48 hours);
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x01)) {} catch {}
        try exotic.report(30_000e18) {} catch {}
        assertEq(hub.exoticCap(), FLOOR, "exotic cap raised on a frozen spoke's restore mint-back");
    }

    /// Liveness: the frozen row's bad still goes back to outstanding; the covered part waits for repayReserve/RELEASE_COVERED.
    function test_L2_frozenRestoreStillMovesBad() public {
        (,,,,,, uint128 bad1,, uint128 cov1) = hub.rows(1);
        assertEq(bad1, 10_000e18);
        assertEq(cov1, 30_000e18);
        uint256 supply = usd.totalSupply();
        exotic.restore(40_000e18);
        (,,,,,, uint128 bad2,, uint128 cov2) = hub.rows(1);
        assertEq(bad2, 0, "a frozen row's bad still goes back to outstanding");
        assertEq(cov2, 30_000e18, "covered restored while frozen");
        assertEq(usd.totalSupply(), supply, "minted while frozen");
    }
}

contract W7V1 is ERC20("imdUSD v1", "imdUSDv1") {
    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// L3  C4 (STATED, not changed): a Migrator round trip (toV1, then toV2 in the next transaction) lowers feeBase for 1-2 h at
///     no fee, by at most Migrator.outstanding. Pinned so the stated bound is checked: the fall is the round trip's amount,
///     it is bounded by outstanding, and the base is whole again two buckets later.
contract AuditW7JudgeHubMigratorKnownTest is Test {
    function test_known_L3_migratorRoundTripLowersTheFeeBaseUpToOutstanding() public {
        vm.warp(1_800_000_000);
        ImdUSD token = new ImdUSD(address(this), 1_000_000e18, address(0));
        MinterHub hub = new MinterHub(token, Gov.tl(address(0x60)), address(0x77), 10_000_000e18, 500_000e18, 500_000e18, 3);
        token.wire(address(new W7HubStub()), address(hub), address(new W7HubStub()));
        W7V1 v1 = new W7V1();
        Migrator migrator = new Migrator(IERC20(address(v1)), token, IMinterHub(address(hub)));
        W7ParkSpoke mod = new W7ParkSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](2);
        list[0] = MinterHub.NewSpoke(address(mod), 5_000_000e18, false, 0);
        list[1] = MinterHub.NewSpoke(address(migrator), 100_000e18, true, 0);
        vm.prank(address(0x60));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), list));
        skip(48 hours);
        Gov.exec(address(hub), 0x10);
        address griefer = makeAddr("griefer");
        mod.mint(makeAddr("alice"), 900_000e18);
        v1.mint(griefer, 100_000e18);
        vm.startPrank(griefer);
        v1.approve(address(migrator), type(uint256).max);
        token.approve(address(migrator), type(uint256).max);
        migrator.toV2(100_000e18);
        vm.stopPrank();
        skip(3 hours);
        uint256 base = token.feeBase();
        uint256 out = migrator.outstanding();
        vm.prank(griefer);
        migrator.toV1(100_000e18);
        vm.prank(griefer);
        migrator.toV2(100_000e18);
        uint256 fell = base - token.feeBase();
        assertEq(fell, 100_000e18, "the stated fall: the round trip's amount");
        assertLe(fell, out, "bounded by Migrator.outstanding");
        skip(2 hours + 1);
        vm.prank(griefer);
        migrator.toV1(1); // a transaction in a later bucket records the whole supply again
        skip(2 hours + 1);
        assertGe(token.feeBase() + 1, base, "whole again once the round trip's buckets passed");
    }
}
