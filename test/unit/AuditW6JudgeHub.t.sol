// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerCommon} from "../../src/common/LedgerCommon.sol";
import "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {HubBase} from "../utils/HubBase.sol";
import {Gov} from "../utils/Gov.sol";

contract W6Stub {}

/// A spoke that can do in one call what the wave-6 judge's proofs did.
contract W6Spoke {
    MinterHub public hub;
    ImdUSD public usd;

    constructor(MinterHub h) {
        hub = h;
        usd = h.token();
        usd.approve(address(h), type(uint256).max);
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

    /// One transaction: lift the reserve with the spoke's own fresh mint (straight into the hub, or to itself and on),
    /// apply the matured slot, take the mint back out of the reserve as a "loss" the reserve covers.
    function roundTrip(uint256 a, uint8 kind) external {
        try hub.mint(address(hub), a) {}
        catch {
            hub.mint(address(this), a);
            usd.transfer(address(hub), a);
        }
        Gov.exec(address(hub), kind);
        hub.reportLoss(a);
    }
}

/// Wave-6 swarm audit, panel 1 (hub core), judge findings J0, J1, J2 (job 5937da4b). Each test FAILS before the wave-6 fixes.
/// PROPERTIES. J0 (P5): a loosening that reads the reserve (SET_EXOTIC_CAP's ceiling, RELEASE_RESERVE's amount and ceiling)
/// is judged at apply against the LOWEST reserve since it was proposed, so imdUSD a spoke parks in the reserve only around
/// the apply backs nothing. J1 (P9): reserve + totalCovered rises only by payReserve, repayReserve, restore's mint-back or a
/// transfer in; the hub never mints into itself for a spoke. J2 (P5 on UNFREEZE): a reported loss holds a freeze until it
/// is paid back, whether it stands as bad_s or the reserve paid it (covered_s).
contract AuditW6JudgeHubTest is Test {
    ImdUSD usd;
    MinterHub hub;
    W6Spoke stable; // row 0, not exotic
    W6Spoke exotic; // row 1, exotic
    address gov = address(0x5AFE);
    address treasury = address(0x7EA5);
    uint128 constant FLOOR = 100_000e18;
    uint32 constant MULT = 3;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(gov), treasury, 1_000_000e18, FLOOR, FLOOR, MULT);
        usd.wire(address(new W6Stub()), address(hub), address(new W6Stub()));
        stable = new W6Spoke(hub);
        exotic = new W6Spoke(hub);
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](2);
        rows[0] = MinterHub.NewSpoke(address(stable), 300_000e18, false, 0);
        rows[1] = MinterHub.NewSpoke(address(exotic), 100_000e18, true, 0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), rows));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x10);
    }

    function _ceiling() internal view returns (uint256) {
        return uint256(hub.exoticFloor()) + hub.reserve() * hub.reserveMultiple();
    }

    /// J0, the judge's proof (SET_EXOTIC_CAP).
    function test_J0_spokeRoundTripCannotApplyAnExoticCapTheReserveDoesNotBack() public {
        stable.mint(address(stable), 100_000e18);
        stable.pay(50_000e18); // reserve 50k: ceiling 100k + 3 x 50k = 250k
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(250_000e18)));
        stable.report(50_000e18); // in the 48 h a loss takes the reserve: ceiling back to 100k
        assertEq(hub.reserve(), 0);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01);
        uint256 held = usd.balanceOf(address(exotic));
        try exotic.roundTrip(50_000e18, 0x01) {} catch {}
        assertEq(usd.balanceOf(address(exotic)), held, "the spoke paid nothing");
        assertEq(hub.reserve(), 0, "the reserve is where it was");
        assertLe(hub.exoticCap(), _ceiling(), "the exotic cap in force is past exoticFloor + reserve x reserveMultiple");
    }

    /// J0 on RELEASE_RESERVE: the same round trip cannot carry a release the reserve no longer covers.
    function test_J0_spokeRoundTripCannotApplyARelease() public {
        stable.mint(address(stable), 100_000e18);
        stable.pay(50_000e18);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), uint256(40_000e18)));
        stable.report(50_000e18); // the reserve paid a loss: reserve 0
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        try exotic.roundTrip(40_000e18, 0x03) {} catch {}
        assertEq(usd.balanceOf(treasury), 0, "a release the reserve did not hold for the 48 h was carried out");
    }

    /// J0 positive control: a raise the reserve backed for the whole 48 h applies (by anyone), and a reserve that only
    /// rose after the proposal does not count.
    function test_J0_backedRaiseApplies_lateTopUpDoesNot() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(50_000e18);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(250_000e18)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.execNotBy(address(0xCAFE), address(hub), 0x01);
        assertEq(hub.exoticCap(), 250_000e18);
        // A second raise proposed with reserve 50k; the reserve dips to 20k and is topped back up before apply.
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(250_000e18)));
        stable.report(30_000e18); // reserve 20k
        stable.pay(30_000e18); // back to 50k
        assertEq(hub.reserve(), 50_000e18);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01); // judged against 20k: ceiling 160k < 250k
    }

    /// J0: a RELEASE_RESERVE applied inside a pending raise's 48 h lowers the mark too; refilling the reserve before the
    /// raise applies does not count.
    function test_J0_releaseInsideTheWindowLowersTheMark() public {
        stable.mint(address(stable), 200_000e18);
        stable.pay(50_000e18);
        vm.startPrank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x01), uint128(250_000e18)));
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x03), uint256(50_000e18)));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(hub), 0x03); // the reserve goes to the Treasury
        stable.pay(50_000e18); // and comes back before the raise applies
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x01);
    }

    /// J1, the judge's proof (P9): a spoke cannot mint into the hub.
    function test_J1_spokeCannotMintIntoTheReserve() public {
        uint256 before = hub.reserve() + hub.totalCovered();
        vm.prank(address(exotic));
        vm.expectRevert(MinterHub.BadConfig.selector);
        hub.mint(address(hub), 50_000e18);
        assertEq(hub.reserve() + hub.totalCovered(), before, "P9");
        assertEq(hub.usedOf(1), 0);
    }

    /// J2 control (the judge's): an unpaid reported loss blocks UNFREEZE.
    function test_J2_control_unpaidLossBlocksUnfreeze() public {
        stable.mint(address(stable), 500e18);
        vm.prank(gov);
        hub.freeze(0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x30)));
        stable.report(100e18);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(MinterHub.BadConfig.selector);
        Gov.exec(address(hub), 0x30);
    }

    /// J2, the judge's proof: a loss the reserve paid (covered_s) keeps the row frozen; once it is paid back UNFREEZE applies.
    function test_J2_reservePaidLossKeepsTheRowFrozen() public {
        stable.mint(address(stable), 500e18);
        exotic.mint(address(exotic), 100e18);
        exotic.pay(100e18); // the reserve holds 100
        vm.prank(gov);
        hub.freeze(0);
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x30)));
        stable.report(100e18); // the reserve burns 100: bad_0 -> covered_0
        (uint256 owed,) = hub.lossOf(address(stable));
        assertEq(owed, 100e18, "the row still owes its reported loss");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), 0x30)) {} catch {}
        (,, bool frozen,,,,,,) = hub.rows(0);
        assertTrue(frozen, "a row with an unpaid reported loss (covered_s) was unfrozen by a stranger");
        // Paid back into the reserve: the same matured UNFREEZE applies.
        deal(address(usd), address(this), 100e18, true);
        usd.approve(address(hub), 100e18);
        hub.repayReserve(0, 100e18);
        Gov.exec(address(hub), 0x30); // the refused apply kept its slot: applies now

        (,, frozen,,,,,,) = hub.rows(0);
        assertFalse(frozen);
    }
}

/// Wave-6 panel 1, judge J3. PROPERTY: while the core brake is on, a hub mint (Migrator, stable module) does not lift it for
/// the next transaction: the brake divides by the STANDING supply (`ImdUSD.feeBase`: min of the supply before the
/// transaction and the lowest supply of the current and previous hour bucket), not by `circulating()`.
contract AuditW6JudgeHubBrakeTest is HubBase {
    uint256 constant MARGIN = 10_000e18;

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
    }

    function _allowed() internal view returns (uint256) {
        return usd.feeBase() * params.unbackedBrake() / 1e18;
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

    /// The judge's scenario: braked; (1) a hub row mints 50,000 in its own transaction; (2) the borrow is still braked;
    /// (3) burned, still braked. Before the fix step 2 lent.
    function test_J3_hubMintOneTransactionEarlierDoesNotLiftTheBrake() public {
        house.report(MARGIN + _allowed() + 400e18);
        assertFalse(_canBorrow(), "braked");
        mod.mint(address(mod), 50_000e18); // its own transaction (isolate = true)
        assertFalse(_canBorrow(), "new core debt was lent while the loss stood past the brake of the supply before and after");
        mod.burn(50_000e18);
        assertFalse(_canBorrow(), "braked after the burn");
    }

    /// Supply that has stood a whole bucket counts: the same mint, held past the window, does count (the brake is on the
    /// standing supply, not frozen at an old figure).
    function test_J3_mintThatStandsCounts() public {
        house.report(MARGIN + _allowed() + 400e18);
        assertFalse(_canBorrow());
        mod.mint(address(mod), 50_000e18);
        _pass(3 hours);
        assertTrue(_canBorrow(), "a mint that stood two buckets is standing supply");
    }
}
