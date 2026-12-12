// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersActions} from "../../../src/common/ParametersActions.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GovGates} from "../../utils/GovGates.sol";
import {Gov} from "../../utils/Gov.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";

// The structure pass: properties G1 and G2 (test/utils/GovGates.sol) for the house tree's governed contracts
// (a forked copy of the core's: the same change was made to both).

abstract contract HouseGatesRig is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant SIMD = "SIMD";

    function _rig() internal {
        vm.warp(1_800_000_000);
        MockFeed eth = new MockFeed(2000e18);
        MockFeed simdFeed = new MockFeed(5e18);
        MockFeed nhi = new MockFeed(0.98e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(new MockERC20("WETH", 18)), eth, eth, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        ParametersBase.Risk memory ir = _risk(1.7e18, 1_000_000e18);
        ir.chop = 0.2e18;
        _addIlk(SIMD, address(new MockERC20("sIMD", 18)), simdFeed, simdFeed, nhi, address(0), address(0), true, ir);
        params.setGenesisDepthRule(SIMD, 0.5e18, 1e36, 0, 0);
        params.seal();
    }
}

contract GovGatesHouseParametersTest is HouseGatesRig, GovGates {
    function setUp() public {
        _rig();
    }

    function _target() internal view override returns (address) {
        return address(params);
    }

    function _payload() internal view override returns (bytes memory) {
        return abi.encode(params.SET_DEPTH_K(), uint64(0.6e18));
    }

    function _acts() internal pure override returns (bytes[] memory a) {
        a = new bytes[](6);
        a[0] = abi.encodeCall(ParametersActions.lowerCap, (ETH, 1_000e18));
        a[1] = abi.encodeCall(ParametersActions.lowerLine, (ETH, 500_000e18));
        a[2] = abi.encodeCall(Parameters.lowerEdgePremium, (0));
        a[3] = abi.encodeCall(Parameters.lowerDepthLine, (400_000e18));
        a[4] = abi.encodeCall(Parameters.lowerDepthK, (0.4e18));
        a[5] = abi.encodeCall(Parameters.postLowerDepth, (1e30));
    }

    function _probes() internal view override returns (bytes[] memory p) {
        p = new bytes[](6);
        p[0] = abi.encodeCall(params.cap, (ETH));
        p[1] = abi.encodeCall(params.storedRisk, (ETH));
        p[2] = abi.encodeCall(params.storedRisk, (SIMD));
        p[3] = abi.encodeCall(params.edgePremium, ());
        p[4] = abi.encodeCall(params.depthK, ());
        p[5] = abi.encodeCall(params.depthCap, ());
    }
}

contract GovGatesHouseTreasuryTest is HouseGatesRig, GovGates {
    MockERC20 other;

    function setUp() public {
        _rig();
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
        a = new bytes[](0); // no instant tightening act
    }

    function _probes() internal pure override returns (bytes[] memory p) {
        p = new bytes[](1);
        p[0] = abi.encodeWithSignature("governor()");
    }
}
