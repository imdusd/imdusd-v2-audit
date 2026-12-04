// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {System} from "./System.sol";
import {MockERC20, MockFeed} from "./Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Backstop} from "../../../src/house/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "../../../src/house/backstop/IBackstop.sol";
import {PricerOracle} from "../../../src/house/backstop/PricerOracle.sol";
import {IFeed} from "../../../src/house/interfaces/IFeed.sol";
import {Adjust} from "../../../src/house/interfaces/IPositions.sol";

/// @notice The IMD house as a hub spoke, for the property tests: a generic type (ETH, no sleeve) and an
/// edge type (SIMD: the edge sleeve is its standing bidder and first loss, 20% of its interest is the sleeve's premium),
/// both non-redeemable; no blue sleeve, no Redeemer, no savings, no Pulse. The seat type and its auction
/// are covered in Seats.t.sol on the same System.
abstract contract HouseRig is System {
    bytes32 internal constant ETH = "ETH";
    bytes32 internal constant SIMD = "SIMD";

    MockERC20 internal weth;
    MockERC20 internal simd;
    MockFeed internal ethFeed;
    MockFeed internal simdFeed;
    PricerOracle internal oracle;
    Backstop internal edge;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal eve = makeAddr("eve");
    address internal stranger = makeAddr("stranger");

    bytes32 internal constant MINTED = keccak256("Minted(uint256,address,uint256)");

    function _setUpHouse() internal {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        simd = new MockERC20("sIMD", 18);
        ethFeed = new MockFeed(2000e18);
        simdFeed = new MockFeed(5e18);
        ethFeed.setMaxAge(3650 days);
        simdFeed.setMaxAge(3650 days);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), ethFeed, ethFeed, IFeed(address(0)), address(0), address(0), false, _risk(1.4e18, 100_000_000e18));
        ParametersBase.Risk memory ir = _risk(1.7e18, 100_000_000e18);
        ir.chop = 0.2e18;
        _addIlk(SIMD, address(simd), simdFeed, simdFeed, IFeed(address(0)), address(0), address(0), false, ir);
        oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(simd), SIMD);
        oracle.seal();
        edge = new Backstop(IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), true, "edge", "eBACK");
        edge.wire(address(liquidator), address(params), address(0));
        edge.addIlk(SIMD, address(simd), 50_000_000e18, type(uint128).max, 0);
        edge.seal();
        params.setGenesisBackstops(address(0), address(edge), 0.2e18); // house: no blue sleeve
        params.setGenesisEdgeIlk(SIMD);
        params.seal();
        address[6] memory us = [alice, bob, carol, dave, eve, stranger];
        for (uint256 i; i < us.length; ++i) {
            weth.mint(us[i], 1_000_000e18);
            simd.mint(us[i], 100_000_000e18);
            vm.startPrank(us[i]);
            weth.approve(address(ledger), type(uint256).max);
            simd.approve(address(ledger), type(uint256).max);
            usd.approve(address(edge), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _open(address u, bytes32 ilk, uint256 coll, uint256 debt, uint64 rate) internal returns (uint256 id) {
        vm.prank(u);
        id = ledger.open(ilk, 0, Adjust(int256(coll), int256(debt), rate, 0, 0, false, type(uint256).max, address(0)));
    }

    function _adjust(address u, uint256 id, int256 dColl, int256 dDebt) internal {
        vm.prank(u);
        ledger.adjust(id, Adjust(dColl, dDebt, 0, 0, 0, false, type(uint256).max, address(0)));
    }

    function _refresh() internal {
        ethFeed.set(ethFeed.value());
        simdFeed.set(simdFeed.value());
    }

    function _skip(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        _refresh();
    }

    /// @dev Σ debt + Σ bad debt + reserveBacked over the house's types (after accruing them).
    function _ledgerSide() internal returns (uint256 sum) {
        bytes32[2] memory ilks = [ETH, SIMD];
        sum = ledger.reserveBacked();
        for (uint256 i; i < 2; ++i) {
            ledger.accrue(ilks[i]);
            (uint128 d,,,, uint128 bad) = ledger.ilkState(ilks[i]);
            sum += uint256(d) + bad;
        }
    }

    function _checkB6() internal {
        _assertHouse(_ledgerSide(), "B6: debt + bad + reserve-backed == hub outstanding + booked");
    }

    function _houseUsed() internal view returns (uint256) {
        return hub.usedOf(houseRow);
    }

    function _houseBad() internal view returns (uint256 bad) {
        (bad,) = hub.lossOf(address(ledger));
    }

    /// @dev Hub `Minted` logs recorded since `vm.recordLogs()`.
    function _mintedLogs() internal returns (uint256 n, uint256 amount) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(hub) && logs[i].topics.length > 0 && logs[i].topics[0] == MINTED) {
                ++n;
                amount += abi.decode(logs[i].data, (uint256));
            }
        }
    }

    /// @dev Book bad debt on `id` WITHOUT the Liquidator's report (the Ledger's module call, as the Liquidator): the state
    /// a report runs on. `price` per unit; the payer is `payer`.
    function _bookBad(uint256 id, uint256 price, address payer) internal returns (uint256 bad) {
        vm.prank(address(liquidator));
        (,, bad,) = ledger.liquidatePosition(id, price, payer, payer, false);
    }

    /// @dev The hub's state for the house row, by number (B3): 0 none, 1 cap 0, 2 frozen, 3 the Safe's mark on the
    /// house, 4 total cap 0, 5 every other cap full (a second spoke at its cap and the total lowered to the use).
    function _hubState(uint8 s) internal {
        s = s % 6;
        vm.startPrank(governor);
        if (s == 1) hub.lowerCap(houseRow, 0);
        else if (s == 2) hub.freeze(houseRow);
        else if (s == 3) hub.markLoss(houseRow, uint128(_houseUsed()));
        else if (s == 4) hub.lowerTotalCap(0);
        vm.stopPrank();
        if (s == 5) {
            faucet.give(stranger, hub.room(address(faucet)));
            uint128 used = hub.totalUsed();
            vm.prank(governor);
            hub.lowerTotalCap(used);
        }
    }
}
