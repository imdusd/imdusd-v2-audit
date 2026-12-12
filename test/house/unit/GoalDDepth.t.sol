// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit GPA-1 (+ HPL-F2) regression, the item's house proofs: FAIL before the fix (an accepted SET_DEPTH panicked at
// apply, the genesis depth was unbounded), pass after: SET_DEPTH and setGenesisDepthRule refuse a depth past uint128.
// Verifier: the item ran this on a pragma-rewritten copy under solc 0.8.26; here pragma restored and paths re-rooted to the real ff1c192 src.

import {ParametersCommon} from "src/common/ParametersCommon.sol";
import "forge-std/Test.sol";
import {Parameters} from "src/house/Parameters.sol";
import {ParametersRules} from "src/house/ParametersRules.sol";
import {ParametersBase, IFeed} from "src/house/ParametersBase.sol";
import {Gov} from "../../utils/Gov.sol";

contract HM {
    address public token;
    address public ledger;
    constructor(address t, address l) { token = t; ledger = l; }
    function latestValue() external view returns (uint256, uint64) { return (2000e18, uint64(block.timestamp)); }
    function isStale() external pure returns (bool) { return false; }
}

contract HouseTest is Test {
    address gov = address(0xA11CE);
    Parameters p;
    bytes32 constant ILK = "SIMD";

    function _risk() internal pure returns (ParametersBase.Risk memory r) {
        r = ParametersBase.Risk({mat: 1.5e18, chop: 0.1e18, cut: 0.5e18, chip: 0.01e18, rateFloor: 0.01e18, yieldFee: 0,
            skew: 0.05e18, pegFloor: 0, line: 100_000e18, dust: 100e18, redeemFloor: 0.005e18, redeemDivisor: 2,
            redeemCap: 0});
    }

    function setUp() public {
        HM tok = new HM(address(0), address(0));
        HM led = new HM(address(0), address(0));
        HM join = new HM(address(tok), address(led));
        HM feed = new HM(address(0), address(0));
        p = new Parameters(Gov.tl(gov), address(this), new ParametersRules(Gov.tl(gov)));
        p.wire(address(led), address(tok));
        p.addGenesisIlk(ILK, ParametersBase.Config(address(tok), address(join), IFeed(address(feed)),
            IFeed(address(feed)), IFeed(address(0)), address(0), address(0), IFeed(address(0)), false, false), _risk());
        // the deploy's no-ImdDepth branch (cfg.depth.enabled false): the posted figure IS the depth
        p.setGenesisDepthRule(ILK, 0.5e18, 1_000_000e18, 0, 0);
        p.setGenesisChainLine(1_000_000e18);
        p.seal();
    }

    function _go(bytes memory payload) internal {
        vm.prank(gov);
        Gov.tlOf(address(p)).queue(address(p), payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(p), abi.decode(payload, (uint8)));
    }

    // which overflows (Panic 0x11) for depth > type(uint256).max / depthK: accepted at propose, dead at apply.
    function testFuzz_setDepthAppliesForEveryAcceptedValue(uint256 depth, bool batch) public {
        bytes memory item = abi.encode(uint8(16), depth);
        bytes memory payload = item;
        if (batch) {
            bytes[] memory items = new bytes[](1);
            items[0] = item;
            payload = abi.encode(uint8(17), items);
        }
        vm.prank(gov);
        try Gov.tlOf(address(p)).queue(address(p), payload) {} catch { return; } // only what propose accepts
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(p), abi.decode(payload, (uint8))); // must not revert for an accepted value
    }

    function test_GPA1_setDepthPastUint128RefusedAtPropose() public {
        vm.prank(gov);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(p)).queue(address(p), abi.encode(uint8(16), uint256(type(uint128).max) + 1));
        vm.prank(gov);
        Gov.tlOf(address(p)).queue(address(p), abi.encode(uint8(16), uint256(type(uint128).max))); // the bound itself applies
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(p), uint8(16));
        p.depthLine(); // never a panic
    }

    // With depthK lowered to 0, SET_DEPTH(huge) applies and is stored; any later SET_DEPTH_K raise then panics at apply.
    // With depthK lowered to 0 a huge SET_DEPTH is still refused, so no later SET_DEPTH_K raise can meet it at apply.
    function test_GPA1_depthK0ThenHugeDepthRefused() public {
        vm.prank(gov);
        p.lowerDepthK(0);
        vm.prank(gov);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(p)).queue(address(p), abi.encode(uint8(16), type(uint256).max));
    }

    // wrong genesis value cannot make depthLine(), _depthNeed() ... panic") but not `depth`: risk(depthIlk) then panics.
    // HPL-F2 / GPA-1: the deployer (an attacker until sealed) cannot post a genesis depth that makes risk() / depthLine() panic.
    function test_GPA1_genesisDepthBounded() public {
        HM tok = new HM(address(0), address(0));
        HM led = new HM(address(0), address(0));
        HM join = new HM(address(tok), address(led));
        HM feed = new HM(address(0), address(0));
        Parameters q = new Parameters(Gov.tl(gov), address(this), new ParametersRules(Gov.tl(gov)));
        q.wire(address(led), address(tok));
        q.addGenesisIlk(ILK, ParametersBase.Config(address(tok), address(join), IFeed(address(feed)),
            IFeed(address(feed)), IFeed(address(0)), address(0), address(0), IFeed(address(0)), false, false), _risk());
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        q.setGenesisDepthRule(ILK, 0.5e18, uint256(type(uint128).max) + 1, 0, 0);
        q.setGenesisDepthRule(ILK, 1e18, type(uint128).max, 0, 0); // the largest accepted: k x depth fits
        q.seal();
        q.risk(ILK);
        q.depthLine();
    }
}
