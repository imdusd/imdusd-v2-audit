// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";

contract W6B3ScratchEndpoint {
    function eid() external pure returns (uint32) {
        return 30101;
    }
}

contract W6B3ScratchToken {
    address public bridge;

    function mint(address, uint256) external pure returns (bool) {
        return true;
    }

    function burn(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// @dev The chain's Safe: the bridge's governor. `repeat` is a MultiSend of the same instant act.
contract W6B3ScratchSafe {
    function exec(address target, bytes calldata data) external {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function repeat(address target, bytes calldata data, uint256 n) external {
        for (uint256 i; i < n; ++i) {
            (bool ok,) = target.call(data);
            require(ok, "repeat");
        }
    }
}

/// The header of ImdBridge: "`tighten` never reverts on a set path", "INCIDENT ACTS NEVER REVERT" (`tighten`,
/// `tripBreaker`), and P5 "instant acts only delay or kill". The per-path counters `Breaker.version` and `Breaker.trips`
/// are uint16 and bumped with checked arithmetic by every `tighten` / `tripBreaker`: after 65,535 of either on one path
/// the next one reverts Panic(0x11) for good.
/// Wave-6 swarm audit, panel 5, judge J3. PROPERTY (P3 / P5): every instant act of the governor lands on a set path whatever
/// it did before: 65,535 tightens or trips no longer make tighten / tripBreaker revert (the counters are 32 bits). FAIL before the
/// wave-6 fixes.
contract W6B3CounterOverflowTest is Test {
    uint32 internal constant EID = 30184;
    ImdBridge internal bridge;
    W6B3ScratchSafe internal safe;

    function setUp() public {
        vm.warp(1_800_000_000);
        safe = new W6B3ScratchSafe();
        bridge = new ImdBridge(
            ILayerZeroEndpointV2(address(new W6B3ScratchEndpoint())), IMintableBurnable(address(new W6B3ScratchToken())), address(safe), address(0xBEEF)
        );
        // the path's delay settings at the launch values (SET_DELAY, version 0), through the 48 h timelock
        safe.exec(
            address(bridge),
            abi.encodeWithSignature(
                "propose(bytes)", abi.encode(uint8(15), EID, uint256(10_000e18), uint256(12 hours), uint256(100_000e18), uint40(0), uint256(0))
            )
        );
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        bridge.applyPending();
    }

    /// 65,535 tightens that change nothing (a compromised 2-of-3 Safe's instant acts are ACCEPTED as "only delay or kill"),
    /// then the Safe's real incident act: C to 0 with a bulk-cancel cutoff. Expected: it lands. Actual: Panic(0x11).
    function _brk(uint256 k) internal view returns (uint256) {
        (bool ok, bytes memory d) = address(bridge).staticcall(abi.encodeWithSignature("breakers(uint32)", EID));
        require(ok);
        uint256[7] memory w = abi.decode(d, (uint256[7]));
        return w[k];
    }

    function test_J3_tightenStillLandsAfterManyTightens() public {
        bytes memory noop = abi.encodeWithSignature(
            "tighten(uint32,uint256,uint256,uint256,uint40)", EID, uint256(10_000e18), uint256(12 hours), uint256(100_000e18), uint40(0)
        );
        for (uint256 i; i < 15; ++i) safe.repeat(address(bridge), noop, 4369); // 15 x 4,369 = 65,535
        uint256 version = _brk(6); // read as words: the counters are 16 bits before the fix and 32 after the fix
        assertEq(version, 65_535, "the settings version after 65,535 tightens");
        safe.exec(
            address(bridge),
            abi.encodeWithSignature(
                "tighten(uint32,uint256,uint256,uint256,uint40)", EID, uint256(0), uint256(12 hours), uint256(100_000e18), uint40(vm.getBlockTimestamp())
            )
        );
        (,, uint64 capSD) = bridge.instantIn(EID);
        (,,,,, uint40 cut,) = bridge.breakers(EID);
        assertEq(capSD, 0, "the instant cap landed at 0");
        assertEq(cut, vm.getBlockTimestamp(), "the bulk-cancel cutoff landed");
    }

    /// The same for `tripBreaker` (each call is a new trip number): the 65,536th reverts, and so does every later trip on
    /// the path.
    function test_J3_tripBreakerStillLandsAfterManyTrips() public {
        bytes memory trip = abi.encodeWithSignature("tripBreaker(uint32)", EID);
        for (uint256 i; i < 15; ++i) safe.repeat(address(bridge), trip, 4369);
        uint256 trips = _brk(1);
        assertEq(trips, 65_535, "the trip number after 65,535 trips");
        safe.exec(address(bridge), trip);
    }
}