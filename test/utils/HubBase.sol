// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "./System.sol";
import {MockERC20, MockFeed} from "./Mocks.sol";
import {TestSpoke, HostileSpoke, Call} from "./HubKit.sol";
import {HubHandler} from "./HubHandler.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "./Gov.sol";

/// @notice The whole system with a hub at explicit numbers and four rows, added by ONE 48 h ADD_SPOKE:
/// 0 `mod` (not exotic, 300k: a stable-module stand-in), 1 `house` (exotic, 100k, honest), 2 `evil` (exotic, 100k,
/// hostile: sends any call sequence, also from inside a flash loan), 3 the real Migrator (exotic, 100k).
abstract contract HubBase is System {
    bytes32 constant ETH = "ETH";
    uint128 constant TOTAL = 1_000_000e18;
    uint128 constant EXOTIC = 400_000e18;
    uint256 constant MOD = 0;
    uint256 constant HOUSE = 1;
    uint256 constant EVIL = 2;
    uint256 constant MIG = 3;

    MockERC20 weth;
    MockERC20 v1;
    MockFeed ethFeed;
    TestSpoke mod;
    TestSpoke house;
    HostileSpoke evil;
    HubHandler h;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address stranger = makeAddr("a stranger");

    function _hubNumbers() internal pure override returns (uint128, uint128, uint128, uint32) {
        return (TOTAL, EXOTIC, EXOTIC, 3);
    }

    function _setUpHub() internal {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        v1 = new MockERC20("imdUSDv1", 18);
        ethFeed = new MockFeed(2000e18);
        _deploySystem(IERC20(address(v1)));
        _addIlk(ETH, address(weth), ethFeed, ethFeed, address(0), address(0), true, _risk(1.4e18, 10_000_000e18));
        params.seal();
        mod = new TestSpoke(hub);
        house = new TestSpoke(hub);
        evil = new HostileSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](4);
        list[0] = MinterHub.NewSpoke(address(mod), 300_000e18, false, 2_000);
        list[1] = MinterHub.NewSpoke(address(house), 100_000e18, true, 2_000);
        list[2] = MinterHub.NewSpoke(address(evil), 100_000e18, true, 0);
        list[3] = MinterHub.NewSpoke(address(migrator), 100_000e18, true, 0);
        _gov(abi.encode(hub.ADD_SPOKE(), list));
        _pass(48 hours);
        _apply(0x10);
        address[] memory users = new address[](3);
        (users[0], users[1], users[2]) = (alice, bob, carol);
        for (uint256 i; i < 3; ++i) {
            weth.mint(users[i], 1_000_000e18);
            vm.prank(users[i]);
            weth.approve(address(ledger), type(uint256).max);
        }
        h = new HubHandler(hub, ledger, migrator, v1, weth, ethFeed, evil, users);
        mod.mint(h.victim1(), 1_000e18);
        mod.mint(h.victim2(), 1_000e18);
        h.arm();
    }

    function _gov(bytes memory payload) internal {
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), payload);
    }

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12);
        ethFeed.set(ethFeed.value());
    }

    function _apply(uint8 kind) internal {
        Gov.execNotBy(stranger, address(hub), kind);
    }

    function _r(uint256 i) internal view returns (MinterHub.Spoke memory s) {
        (s.spoke, s.exotic, s.frozen, s.reserveShareBps, s.cap, s.outstanding, s.bad, s.mark, s.covered) = hub.rows(i);
    }

    function _borrow(address u, uint256 coll, uint256 debt) internal {
        (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18);
        vm.prank(u);
        ledger.open(ETH, 0, Adjust(int256(coll), int256(debt), 0.05e18, p, n, false, type(uint256).max, address(0)));
    }

    /// @dev Σ max(cap, used) over every row and over the exotic rows: the cap rule's two sums.
    function _capSums() internal view returns (uint256 sum, uint256 exotic) {
        for (uint256 i; i < hub.spokeCount(); ++i) {
            MinterHub.Spoke memory s = _r(i);
            uint256 u = uint256(s.outstanding) + s.bad;
            uint256 c = s.cap > u ? s.cap : u;
            sum += c;
            if (s.exotic) exotic += c;
        }
    }

    /// @dev P12, read from outside: supply == Σ debt + Σ bad debt + reserveBacked + Σ used (no bridge in this system).
    function _assertSupply() internal {
        ledger.accrue(ETH);
        (uint128 d,,,, uint128 bad) = ledger.ilkState(ETH);
        assertEq(usd.totalSupply(), uint256(d) + bad + ledger.reserveBacked() + hub.totalUsed() - hub.totalCovered(), "P12 supply identity");
    }

    function _clean() internal view {
        assertEq(h.violations(), 0, h.lastViolation());
    }
}
