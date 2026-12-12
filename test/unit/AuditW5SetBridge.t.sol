// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {TwoChains} from "../utils/TwoChains.sol";
import {ImdBridge, IMintableBurnable} from "../../src/bridge/ImdBridge.sol";
import {ILayerZeroEndpointV2} from "layerzero-v2/protocol/interfaces/ILayerZeroEndpointV2.sol";
import {MockLzEndpoint} from "../utils/MockLzEndpoint.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {Deploy} from "../../script/Deploy.s.sol";
import {DeployChain} from "../../script/DeployChain.s.sol";
import {DeployBase} from "../../script/deploy/DeployBase.sol";
import {DeployTypes} from "../../script/DeployConfig.sol";
import {LzChains} from "../../script/LzPaths.sol";
import {Gov} from "../utils/Gov.sol";

contract ZeroEndpointBridge {
    address public token;
    address public governor;
    address public treasury;
    address public endpoint; // zero

    constructor(address t, address g, address tr) {
        (token, governor, treasury) = (t, g, tr);
    }
}

/// @notice FIXED BEFORE AUDIT WAVE 5 (SET_BRIDGE named any contract with code). ImdUSD.setBridge is one-time and
/// the bridge mints without a cap of its own, so a mistaken or compromised Safe could name any minter for good.
/// PROPERTY: imdUSD's bridge minter can only be an ImdBridge wired to THIS chain's imdUSD, LayerZero endpoint, governor (the
/// Safe that governs Parameters) and Treasury; anything else is refused at propose AND at apply.
contract AuditW5SetBridgeTest is TwoChains {
    function setUp() public {
        _setUpChains();
    }

    function _refused(address candidate) internal {
        vm.prank(safe);
        vm.expectRevert();
        Gov.tlOf(address(rh.params)).queue(address(rh.params), abi.encode(uint8(4), candidate));
        vm.prank(address(rh.params));
        vm.expectRevert();
        rh.usd.setBridge(candidate);
        assertEq(rh.usd.bridge(), address(0));
    }

    function test_arbitraryContractRefused() public {
        _refused(address(weth));
        _refused(address(rh.treasury));
    }

    function test_bridgeOfAnotherTokenRefused() public {
        // the HOME chain's bridge: a real ImdBridge, wired to the other imdUSD and Treasury
        _refused(address(home.bridge));
    }

    function test_wronglyWiredBridgesRefused() public {
        ILayerZeroEndpointV2 ep = ILayerZeroEndpointV2(address(rhEp));
        IMintableBurnable usd = IMintableBurnable(address(rh.usd));
        address t = address(rh.treasury);
        _refused(address(new ImdBridge(ep, usd, Gov.tl(makeAddr("notTheSafe")), t))); // governor
        _refused(address(new ImdBridge(ep, usd, Gov.tl(safe), makeAddr("notTheTreasury")))); // treasury
        _refused(address(new ImdBridge(ep, IMintableBurnable(address(home.usd)), Gov.tl(safe), t))); // token
    }

    /// The endpoint is the one the token was built with, on every chain (day 1: ImdUSD.lzEndpoint replaced the per-chain
    /// constants, which accepted ANY endpoint contract on a chain they did not name).
    function testFuzz_wrongEndpointRefusedOnEveryChain(uint64 chain) public {
        MockLzEndpoint other = new MockLzEndpoint(30_416);
        ImdBridge b = new ImdBridge(ILayerZeroEndpointV2(address(other)), IMintableBurnable(address(rh.usd)), Gov.tl(safe), address(rh.treasury));
        uint256[4] memory ids = [uint256(1), 4663, 8453, (uint256(chain) >> 1) + 1];
        for (uint256 i; i < 4; ++i) {
            vm.chainId(ids[i]);
            _refused(address(b));
        }
    }

    /// The zero case: a token built with no endpoint (offline systems only) refuses even a correctly wired bridge, for good.
    function test_zeroEndpointTokenNeverHasABridge() public {
        ImdUSD u = new ImdUSD(address(this), 0, address(0));
        u.wire(address(this), address(this), address(this));
        ImdBridge b = new ImdBridge(ILayerZeroEndpointV2(address(rhEp)), IMintableBurnable(address(u)), Gov.tl(safe), address(rh.treasury));
        vm.expectRevert(ImdUSD.InvalidMinter.selector);
        u.setBridge(address(b));
        ZeroEndpointBridge z = new ZeroEndpointBridge(address(u), safe, address(rh.treasury));
        vm.expectRevert(ImdUSD.InvalidMinter.selector); // zero == zero does not pass either
        u.setBridge(address(z));
        // the control: the same wiring with the endpoint is accepted
        ImdUSD v = new ImdUSD(address(this), 0, address(rhEp));
        v.wire(address(this), address(this), address(this));
        v.setBridge(address(new ImdBridge(ILayerZeroEndpointV2(address(rhEp)), IMintableBurnable(address(v)), Gov.tl(safe), address(rh.treasury))));
        assertTrue(v.bridge() != address(0));
    }

    /// What this test contract answers as the token's Parameters (governor) and Ledger (treasury).
    function governor() external view returns (address) {
        return safe;
    }

    function treasury() external view returns (address) {
        return address(rh.treasury);
    }

    function test_constructorRefusesAnEndpointWithoutCode() public {
        vm.expectRevert(ImdUSD.InvalidMinter.selector);
        new ImdUSD(address(this), 0, makeAddr("no code"));
    }

    /// A real chain's config (chainId set) is refused unless its endpoint is that chain's EndpointV2 answering its eid, so no
    /// launch plan can build the token with the zero (or another) endpoint.
    function test_realChainConfigRefusesAWrongEndpoint() public {
        DeployTypes.Config memory c = _config(true, address(rhEp));
        c.chain.chainId = block.chainid;
        c.governor = address(new MockLzEndpoint(1)); // any contract
        Deploy script = new DeployChain();
        vm.expectRevert(abi.encodeWithSelector(LzChains.UnknownChain.selector, block.chainid));
        script.deployAs(c, deployer);
        vm.stopBroadcast(); // the reverted frame left it on
        vm.chainId(8453);
        c.chain.chainId = 8453;
        vm.expectRevert(abi.encodeWithSelector(DeployBase.BadEndpoint.selector, uint256(8453), address(rhEp)));
        script.deployAs(c, deployer);
        vm.stopBroadcast(); // the reverted frame left it on
        c.bridge.endpoint = address(0);
        vm.expectRevert(abi.encodeWithSelector(DeployBase.BadEndpoint.selector, uint256(8453), address(0)));
        script.deployAs(c, deployer);
        vm.stopBroadcast(); // the reverted frame left it on
        // the right address answering the wrong eid (a config for another chain of the same endpoint address)
        c.bridge.endpoint = LzChains.base().endpoint;
        vm.etch(c.bridge.endpoint, address(homeEp).code);
        vm.expectRevert(abi.encodeWithSelector(DeployBase.BadEndpoint.selector, uint256(8453), c.bridge.endpoint));
        script.deployAs(c, deployer);
        vm.stopBroadcast(); // the reverted frame left it on
        c.governor = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(DeployBase.NoSafe.selector, uint256(8453), c.governor));
        script.deployAs(c, deployer);
        vm.stopBroadcast(); // the reverted frame left it on
    }

    function test_correctlyWiredBridgeAccepted() public {
        vm.prank(safe);
        Gov.tlOf(address(rh.params)).queue(address(rh.params), abi.encode(uint8(4), address(rh.bridge)));
        _warp(48 hours);
        Gov.exec(address(rh.params));
        assertEq(rh.usd.bridge(), address(rh.bridge));
        assertTrue(rh.usd.isMinter(address(rh.bridge)));
        // Day 1: with the bridge set the minters are exactly Ledger, hub and that one bridge.
        assertTrue(rh.usd.isMinter(address(rh.ledger)) && rh.usd.isMinter(address(rh.hub)));
        assertFalse(rh.usd.isMinter(address(rh.migrator)) || rh.usd.isMinter(address(rh.params)) || rh.usd.isMinter(address(rh.hook)));
        vm.prank(address(rh.params));
        vm.expectRevert(); // set once: a second bridge can never be named
        rh.usd.setBridge(address(rh.bridge));
    }
}
