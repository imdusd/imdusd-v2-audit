// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersActions} from "../../src/common/ParametersActions.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GovGates} from "../utils/GovGates.sol";
import {Gov} from "../utils/Gov.sol";
import {System} from "../utils/System.sol";
import {HubBase} from "../utils/HubBase.sol";
import {StableBase} from "../utils/StableKit.sol";
import {FixedBase} from "../utils/FixedBase.sol";
import {LenderBase} from "../utils/LenderBase.sol";
import {W5Bridge} from "../utils/W5Bridge.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Treasury} from "../../src/Treasury.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {MarketCalendar2} from "../../src/stocks/MarketCalendar2.sol";
import {Id, MarketParams} from "../../src/vendor/morpho/IMorpho.sol";

// The structure pass: properties G1 and G2 (test/utils/GovGates.sol) for every governed contract of the core.
// The house's Parameters and Treasury: test/house/unit/GovGatesHouse.t.sol.

contract GovGatesParametersTest is System, GovGates {
    bytes32 constant ETH = "ETH";

    function setUp() public {
        vm.warp(1_800_000_000);
        MockFeed feed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(new MockERC20("WETH", 18)), feed, feed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
    }

    function _target() internal view override returns (address) {
        return address(params);
    }

    function _payload() internal view override returns (bytes memory) {
        return abi.encode(params.SET_UNBACKED_BRAKE(), uint64(0.02e18));
    }

    function _acts() internal view override returns (bytes[] memory a) {
        a = new bytes[](4);
        a[0] = abi.encodeCall(ParametersActions.lowerCap, (ETH, 3000e18));
        a[1] = abi.encodeCall(ParametersActions.lowerLine, (ETH, 1_000e18));
        a[2] = abi.encodeCall(Parameters.lowerExoticMargin, (0));
        a[3] = abi.encodeCall(Parameters.lowerUnbackedBrake, (0.005e18));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](4);
        p[0] = abi.encodeCall(params.cap, (ETH));
        p[1] = abi.encodeCall(params.storedRisk, (ETH));
        p[2] = abi.encodeCall(params.exoticMargin, ());
        p[3] = abi.encodeCall(params.unbackedBrake, ());
    }
}

/// The Treasury has no instant tightening act (retireReserve is a spend): G1, and G2 over an empty act list.
contract GovGatesTreasuryTest is System, GovGates {
    MockERC20 other;

    function setUp() public {
        vm.warp(1_800_000_000);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        params.seal();
        other = new MockERC20("OTHER", 18);
        other.mint(address(treasury), 10e18);
    }

    function _target() internal view override returns (address) {
        return address(treasury);
    }

    function _payload() internal view override returns (bytes memory) {
        return abi.encode(address(other), governor, uint256(1e18));
    }

    function _acts() internal pure override returns (bytes[] memory a) {
        a = new bytes[](0);
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](1);
        p[0] = abi.encodeWithSignature("governor()");
    }
}

contract GovGatesHubTest is HubBase, GovGates {
    function setUp() public {
        _setUpHub();
    }

    function _target() internal view override returns (address) {
        return address(hub);
    }

    function _payload() internal pure override returns (bytes memory) {
        return abi.encode(uint8(0x00), uint128(2 * TOTAL)); // SET_TOTAL_CAP, a raise
    }

    function _acts() internal pure override returns (bytes[] memory a) {
        a = new bytes[](5);
        a[0] = abi.encodeCall(MinterHub.lowerCap, (MOD, 200_000e18));
        a[1] = abi.encodeCall(MinterHub.lowerTotalCap, (900_000e18));
        a[2] = abi.encodeCall(MinterHub.lowerExoticCap, (350_000e18));
        a[3] = abi.encodeCall(MinterHub.freeze, (HOUSE));
        a[4] = abi.encodeCall(MinterHub.markLoss, (MOD, 1e18));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](4);
        p[0] = abi.encodeCall(hub.totalCap, ());
        p[1] = abi.encodeCall(hub.exoticCap, ());
        p[2] = abi.encodeCall(hub.rows, (MOD));
        p[3] = abi.encodeCall(hub.rows, (HOUSE));
    }
}

contract GovGatesStableTest is StableBase, GovGates {
    function setUp() public {
        _setUpStable();
    }

    function _target() internal view override returns (address) {
        return address(mod);
    }

    function _payload() internal pure override returns (bytes memory) {
        return abi.encode(SET_CAPS | 0, uint128(5 * CAP_USDC), uint128(5 * CAP_USDC));
    }

    function _acts() internal view override returns (bytes[] memory a) {
        a = new bytes[](4);
        a[0] = abi.encodeCall(StableModule.close, (0));
        a[1] = abi.encodeCall(StableModule.lowerCaps, (0, 10e18, 10e18));
        a[2] = abi.encodeCall(StableModule.lowerYield, (1, 0));
        a[3] = abi.encodeCall(StableModule.reportLoss, (0, 0));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](2);
        p[0] = abi.encodeCall(mod.leg, (0));
        p[1] = abi.encodeCall(mod.leg, (1));
    }
}

contract GovGatesFixedTest is FixedBase, GovGates {
    function _target() internal view override returns (address) {
        return address(fl);
    }

    function _payload() internal pure override returns (bytes memory) {
        return abi.encode(uint8(1), uint128(0.875e18)); // SET_LEND_PRICE, +25%
    }

    function _acts() internal pure override returns (bytes[] memory a) {
        a = new bytes[](4);
        a[0] = abi.encodeCall(FixedLoans.lowerLendPrice, (0.6e18));
        a[1] = abi.encodeCall(FixedLoans.lowerDailyLimit, (500e18));
        a[2] = abi.encodeCall(FixedLoans.lowerSurgeLimit, (500e18));
        a[3] = abi.encodeCall(FixedLoans.pause, ());
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](3);
        p[0] = abi.encodeCall(fl.lendPrice, ());
        p[1] = abi.encodeCall(fl.limits, ());
        p[2] = abi.encodeCall(fl.paused, ());
    }
}

contract GovGatesLenderTest is LenderBase, GovGates {
    function _target() internal view override returns (address) {
        return address(lender);
    }

    function _payload() internal pure override returns (bytes memory) {
        return abi.encode(SET_ALLOCATOR, address(0xA110C));
    }

    function _acts() internal view override returns (bytes[] memory a) {
        a = new bytes[](4);
        a[0] = abi.encodeCall(MorphoLender.lowerCap, (0, 1e18));
        (MarketParams memory mp,,) = lender.marketOf(1);
        a[1] = abi.encodeCall(MorphoLender.refuse, (Id.wrap(keccak256(abi.encode(mp)))));
        a[2] = abi.encodeCall(MorphoLender.refuse, (Id.wrap(bytes32(uint256(0xdead))))); // neither queued nor listed: no revert
        a[3] = abi.encodeCall(MorphoLender.revokeAllocator, ());
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](3);
        p[0] = abi.encodeCall(lender.allocator, ());
        p[1] = abi.encodeCall(lender.marketOf, (0));
        p[2] = abi.encodeCall(lender.marketOf, (1));
    }
}

contract GovGatesBridgeTest is W5Bridge, GovGates {
    function setUp() public {
        _setUpW5();
    }

    function _target() internal view override returns (address) {
        return address(rh);
    }

    function _payload() internal pure override returns (bytes memory) {
        return abi.encode(uint8(7), HOME, uint256(10)); // SET_FEE
    }

    function _acts() internal view override returns (bytes[] memory a) {
        a = new bytes[](6);
        a[0] = abi.encodeCall(ImdBridge.pause, (HOME));
        a[1] = abi.encodeCall(ImdBridge.tripBreaker, (HOME));
        a[2] = abi.encodeCall(ImdBridge.tighten, (HOME, 0, 12 hours, 0, 0));
        a[3] = abi.encodeCall(ImdBridge.voidPayload, (keccak256("forged")));
        a[4] = abi.encodeCall(ImdBridge.cancelClaim, (HOME, keccak256("no such claim")));
        a[5] = abi.encodeCall(ImdBridge.refuse, (HOME, bytes32(uint256(1)), 99, keccak256("replay")));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](5);
        p[0] = abi.encodeCall(rh.paused, (HOME));
        p[1] = abi.encodeCall(rh.instantIn, (HOME));
        p[2] = abi.encodeCall(rh.voided, (keccak256("forged")));
        p[3] = abi.encodeCall(rh.breakers, (HOME)); // no counter left in it (the structure pass): every instant act is idempotent
        p[4] = abi.encodeCall(rh.refusals, (HOME, bytes32(uint256(1)), 99, keccak256("replay")));
    }
}

/// closeDay is the one instant act with a clock rule of its own (only before the day's regular session
/// starts, at most FAST_CLOSE_DAYS ahead). The act closes the next open weekday after the time the act is sent, so the rule
/// is met in every Timelock state; what is under test is that nothing QUEUED can make it revert or change what it leaves.
contract GovGatesCalendar2Test is GovGates {
    address governor = makeAddr("safe");
    MarketCalendar2 cal;

    function setUp() public {
        vm.warp(1_800_000_000);
        cal = new MarketCalendar2(Gov.tl(governor), new uint32[](0), new uint32[](0));
    }

    function _weekdayFrom(uint256 day) internal pure returns (uint32) {
        while ((day + 4) % 7 == 0 || (day + 4) % 7 == 6) ++day; // 1970-01-01 was a Thursday: 0 = Sunday, 6 = Saturday
        return uint32(day);
    }

    function _target() internal view override returns (address) {
        return address(cal);
    }

    function _payload() internal view override returns (bytes memory) {
        uint32[] memory list = new uint32[](1);
        list[0] = _weekdayFrom(vm.getBlockTimestamp() / 1 days + 30);
        return abi.encode(uint8(1), uint8(2), list); // SET_DAYS, EARLY_CLOSE
    }

    function _acts() internal view override returns (bytes[] memory a) {
        a = new bytes[](1);
        a[0] = abi.encodeCall(MarketCalendar2.closeDay, (_weekdayFrom(vm.getBlockTimestamp() / 1 days + 1)));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](1);
        uint256 day = _weekdayFrom(vm.getBlockTimestamp() / 1 days + 1);
        p[0] = abi.encodeCall(cal.session, (day * 1 days + 16 hours));
    }
}
