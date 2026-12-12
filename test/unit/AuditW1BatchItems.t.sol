// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "src/common/ParametersCommon.sol";
import {Modules} from "test/utils/Modules.sol";
import "forge-std/Test.sol";
import {Parameters} from "src/Parameters.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {Gov} from "../utils/Gov.sol";

contract W1GovStub {}

contract W1GovStubJoin {
    address public token;
    address public ledger;

    constructor(address t, address l) {
        (token, ledger) = (t, l);
    }
}

/// @notice Audit wave 1 (fa11up/imdusd-v2-audit at 2875ffb, panel 4; the auditors' proof, adapted): a BATCH item shorter
/// than two words (a SET_MIGRATOR_LINE / SET_DEPTH payload `propose` did not decode) made `Parameters._touches` revert,
/// so every instant per-type lower the batch locked reverted for EVERY type. `propose` now decodes both kinds (a
/// malformed one is refused there) and `_touches` skips an item too short to name a type.
contract AuditW1BatchItemsTest is Test {
    Parameters params;
    address gov = makeAddr("gov");
    bytes32 constant ETH = "ETH";
    bytes32 constant WBTC = "WBTC";

    function setUp() public {
        params = Modules.newParameters(gov, address(this));
        address ledger = address(new W1GovStub());
        params.wire(ledger, address(new W1GovStub()));
        _add(ETH, ledger);
        _add(WBTC, ledger);
        params.seal();
    }

    function _risk(uint128 line) internal pure returns (ParametersBase.Risk memory) {
        return ParametersBase.Risk({
            mat: 1.5e18,
            chop: 0.1e18,
            cut: 0.1e18,
            chip: 0.01e18,
            rateFloor: 0.005e18,
            yieldFee: 0,
            skew: 0.02e18,
            pegFloor: 0,
            line: line,
            dust: 100e18,
            redeemFloor: 0.005e18,
            redeemDivisor: 4
        });
    }

    function _add(bytes32 ilk, address ledger) internal {
        address t = address(new W1GovStub());
        ParametersBase.Config memory c;
        c.token = t;
        c.join = address(new W1GovStubJoin(t, ledger));
        c.median = IFeed(address(new W1GovStub()));
        c.spot = c.median;
        c.redeemable = true;
        params.addGenesisIlk(ilk, c, _risk(1_000_000e18));
    }

    function _proposeBatch(bytes memory second) internal {
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(1), ETH, _risk(2_000_000e18)); // an ETH line raise
        items[1] = second;
        vm.prank(gov);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(17), items)); // BATCH
    }

    /// Control: with well-formed items, the Safe can freeze WBTC at once and the ETH batch stays queued.
    function test_control_wellFormedBatchKeepsInstantLowers() public {
        _proposeBatch(abi.encode(uint8(19), uint64(0.01e18))); // SET_UNBACKED_BRAKE (day 1: kinds 3 and 14 are retired)
        vm.prank(gov);
        params.lowerLine(WBTC, 0);
        assertEq(params.storedRisk(WBTC).line, 0);
    }

    /// The one-word item is refused at propose, alone or inside a batch.
    function test_malformedMigratorLineIsRefusedAtPropose() public {
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(1), ETH, _risk(2_000_000e18));
        items[1] = abi.encode(uint8(19)); // one word (SET_UNBACKED_BRAKE; day 1: kinds 3 and 14 are retired, see below)
        vm.startPrank(gov);
        vm.expectRevert(bytes("")); // the one-word item fails to decode at propose (no reason data), not some other check
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(17), items));
        vm.expectRevert(bytes(""));
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(19)));
        vm.stopPrank();
        (, uint256 eta) = Gov.pendingOf(address(params), 17);
        assertEq(eta, 0, "nothing queued");
    }

    /// The batch's own type can still be lowered at once (the lower cancels the batch, which carries its line).
    function test_instantLowerOfTheBatchedTypeStillWorks() public {
        _proposeBatch(abi.encode(uint8(19), uint64(0.01e18))); // SET_UNBACKED_BRAKE (day 1: kinds 3 and 14 are retired)
        Gov.clear(address(params));
        vm.prank(gov);
        params.lowerLine(ETH, 0);
        assertEq(params.storedRisk(ETH).line, 0);
        (, uint256 eta) = Gov.pendingOf(address(params), 17);
        assertEq(eta, 0, "the batch carrying ETH's line is cancelled");
    }

    /// Day 1: kinds 3 (SET_MIGRATOR_LINE), 6 (SET_KEEPER) and 7 (SET_KEEPER_CAP) are RETIRED and never
    /// reused: a payload of one of them, alone or inside a batch, well formed or not, is refused at propose. The core strip
    /// retires 9 (SET_SEAT_LIMITS), 10 (SET_SEAT_CLAIM), 12 (SET_GROUP), 13 (SET_GROUP_LINE) and the depth rule's 15 (SET_DEPTH_K),
    /// 16 (SET_DEPTH), 18 (SET_OTHER_IMD), 24 (ADD_DEPTH_SAMPLER), 25 (SET_DEPTH_LEG) and the NHI lull's 20 (SET_MAX_LULL)
    /// and the edge sleeve's 23 (SET_EDGE_PREMIUM) the same way.
    function test_retiredKindsAreRefusedAtPropose() public {
        uint8[15] memory retired = [uint8(3), 6, 7, 9, 10, 12, 13, 14, 15, 16, 18, 20, 23, 24, 25];
        bytes[] memory items = new bytes[](2);
        items[0] = abi.encode(uint8(1), ETH, _risk(2_000_000e18));
        vm.startPrank(gov);
        for (uint256 i; i < retired.length; ++i) {
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i], uint256(1)));
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i], ETH, uint8(1), uint256(1))); // the old group payload
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i], address(this), uint256(10), uint256(1))); // the old seat-limits payload
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i], address(this), address(this), bytes4(0x12345678), uint8(1))); // seat claim
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i], address(this)));
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(retired[i]));
            items[1] = abi.encode(retired[i], uint256(1));
            vm.expectRevert(ParametersCommon.UnknownKind.selector);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(17), items));
        }
        vm.stopPrank();
        assertEq(Gov.kinds(address(params)), 0, "nothing queued");
        // No constant names them any more, and the live numbers around them are unchanged.
        assertEq(params.SET_RISK(), 1);
        assertEq(params.ADD_ILK(), 2);
        assertEq(params.SET_BRIDGE(), 4);
        assertEq(params.SET_SAVINGS_SHARE(), 5);
        assertEq(params.OPEN_NOTE_SERIES(), 8);
        assertEq(params.BATCH(), 17);
        assertEq(params.SET_UNBACKED_BRAKE(), 19);
    }
}
