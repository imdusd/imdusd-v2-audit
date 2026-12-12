// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "../../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {Gov} from "../../utils/Gov.sol";

/// WAVE 7, panel 1 judge info (job d9aa6add-e480-4950-b01a-ab91f039f97c), C6 / P5: a payload the house Parameters accepts at
/// propose can apply. SET_OTHER_IMD's `lines` was unchecked at propose and overflowed `lines x (1e18 + chop)` at apply
/// (Panic 0x11): it held the kind's slot until the Safe cancelled it. Now refused at propose (OutOfBounds).
contract AuditW7JudgeOtherImdTest is System {
    bytes32 constant SIMD = "SIMD";

    function setUp() public {
        vm.warp(1_800_000_000);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        MockFeed f = new MockFeed(5e18);
        ParametersBase.Risk memory r = _risk(1.7e18, 0);
        r.chop = 0.2e18;
        r.redeemCap = 20_000e18;
        _addIlk(SIMD, address(new MockERC20("sIMD", 18)), f, f, IFeed(address(0)), address(0), address(0), true, r);
        params.setGenesisDepthRule(SIMD, 0.8e18, 80_100e18, 0, 0);
        params.seal();
    }

    function test_info_setOtherImdThatCannotApplyIsRefusedAtPropose() public {
        bytes memory p = abi.encode(params.SET_OTHER_IMD(), type(uint256).max, uint64(0));
        vm.prank(governor);
        try Gov.tlOf(address(params)).queue(address(params), p) {
            vm.warp(vm.getBlockTimestamp() + 48 hours);
            (address to_, bytes memory data_) = Gov.route(address(params), abi.encodeWithSignature("applyPending()"));
            Gov.asGov(address(params));
            (bool ok,) = to_.call(data_);
            assertTrue(ok, "accepted at propose, dead at apply (lines x (1e18 + chop) overflows)");
        } catch (bytes memory err) {
            assertEq(bytes4(err), ParametersCommon.OutOfBounds.selector);
        }
    }

    /// The bound is not a lower one: the largest accepted `lines` still applies.
    function test_info_largestAcceptedLinesApplies() public {
        bytes memory p = abi.encode(params.SET_OTHER_IMD(), uint256(type(uint128).max), uint64(1e18));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        (address to_, bytes memory data_) = Gov.route(address(params), abi.encodeWithSignature("applyPending()"));
            Gov.asGov(address(params));
        (bool ok, bytes memory err) = to_.call(data_);
        // may be refused by the depth rule (a raise), never by arithmetic
        if (!ok) assertTrue(err.length < 4 || bytes4(err) != bytes4(0x4e487b71), "arithmetic panic at apply");
    }
}

/// A review (FR5): the genesis setter `setGenesisDepthRule` (the wirer, before `seal`) bounds `otherLines` as SET_OTHER_IMD
/// does, so no genesis value makes depthLine(), _depthNeed() or a later SET_OTHER_IMD apply panic.
contract FixReviewW7GenesisOtherImdTest is System {
    bytes32 constant SIMD = "SIMD";

    function setUp() public {
        vm.warp(1_800_000_000);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        MockFeed f = new MockFeed(5e18);
        ParametersBase.Risk memory r = _risk(1.7e18, 0);
        r.chop = 0.2e18;
        r.redeemCap = 20_000e18;
        _addIlk(SIMD, address(new MockERC20("sIMD", 18)), f, f, IFeed(address(0)), address(0), address(0), true, r);
    }

    function test_FR5_genesisOtherLinesAboveTheBoundRefused() public {
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        params.setGenesisDepthRule(SIMD, 0.8e18, 80_100e18, uint256(type(uint128).max) + 1, 1e18);
    }

    /// Fuzz: every genesis `otherLines` the setter accepts keeps the depth line readable and a SET_OTHER_IMD (any accepted value)
    /// appliable without an arithmetic panic.
    function testFuzz_FR5_acceptedGenesisNeverPanics(uint256 otherLines, uint64 chop, uint256 newLines) public {
        chop = uint64(bound(chop, 0, 1e18));
        try params.setGenesisDepthRule(SIMD, 0.8e18, 80_100e18, otherLines, chop) {}
        catch (bytes memory err) {
            assertEq(bytes4(err), ParametersCommon.OutOfBounds.selector);
            assertGt(otherLines, type(uint128).max);
            return;
        }
        assertLe(otherLines, type(uint128).max, "accepted above the bound");
        params.seal();
        (bool ok, bytes memory err2) = address(params).staticcall(abi.encodeWithSignature("depthLine()"));
        if (!ok) assertTrue(err2.length < 4 || bytes4(err2) != bytes4(0x4e487b71), "depthLine() panics");
        newLines = bound(newLines, 0, type(uint128).max);
        vm.prank(governor);
        try Gov.tlOf(address(params)).queue(address(params), abi.encode(params.SET_OTHER_IMD(), newLines, chop)) {
            vm.warp(vm.getBlockTimestamp() + 48 hours);
            (address to_, bytes memory data_) = Gov.route(address(params), abi.encodeWithSignature("applyPending()"));
            Gov.asGov(address(params));
            (bool ok2, bytes memory err3) = to_.call(data_);
            if (!ok2) assertTrue(err3.length < 4 || bytes4(err3) != bytes4(0x4e487b71), "SET_OTHER_IMD apply panics");
        } catch (bytes memory err4) {
            assertTrue(err4.length < 4 || bytes4(err4) != bytes4(0x4e487b71), "SET_OTHER_IMD propose panics");
        }
    }
}
