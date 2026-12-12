// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {StockMarketSeeder} from "../../src/morpho/StockMarketSeeder.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {IMorphoLender} from "../../src/morpho/IMorphoLender.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {MockERC20} from "./Mocks.sol";
import {TestSpoke} from "./HubKit.sol";
import {MockMorpho, MockIrm, MockStockOracle} from "./MockMorpho.sol";
import {Gov} from "./Gov.sol";

contract HasCode {}

/// @notice A chain Pulse that never reads a grace (fork tests warp without pokes).
contract QuietPulse {
    function inGrace() external pure returns (bool) {
        return false;
    }
}

/// @notice A real ImdUSD + MinterHub (rows: 0 = a faucet spoke for test imdUSD, 1 = the lender, exotic, 20% share), a
/// Morpho Blue stand-in (MockMorpho, same accounting) with three stock markets created by the real seeder (dead deposit +
/// dead borrow) and approved through the lender's 48 h APPROVE, and our liquidator with a float.
abstract contract LenderBase is Test {
    uint128 constant TOTAL = 2_000_000e18;
    uint128 constant EXOTIC = 500_000e18;
    uint128 constant LENDER_HUB_CAP = 300_000e18;
    uint256 constant N = 3;
    uint256 constant PX = 100e36; // $100 per whole stock token, in Morpho's 1e36 scale
    uint256 constant LLTV = 0.625e18;
    uint8 constant APPROVE = 0x01;
    uint8 constant SET_ALLOCATOR = 0x02;
    uint8 constant RAISE_CAP = 0x40;

    address governor = makeAddr("safe");
    address treasury = makeAddr("treasury");
    address allocator = makeAddr("allocator");
    address stranger = makeAddr("stranger");
    address alice = makeAddr("alice"); // borrower
    address bob = makeAddr("bob"); // outside supplier
    address outsider = makeAddr("outside liquidator");
    address operator = makeAddr("keeper operator");
    address calendar = makeAddr("the chain's calendar");
    address pulse = makeAddr("the chain's Pulse");
    address feeTo = makeAddr("morpho fee recipient");

    ImdUSD usd;
    MinterHub hub;
    TestSpoke faucet;
    MockMorpho mm;
    IMorpho morpho;
    MockIrm irm;
    MorphoLender lender;
    StockMarketSeeder seeder;
    StockLiquidator liq;
    MockERC20[N] stock;
    MockStockOracle[N] oracle;
    MarketParams[N] mp;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 0, address(0));
        hub = new MinterHub(usd, Gov.tl(governor), treasury, TOTAL, EXOTIC, EXOTIC, 3);
        usd.wire(address(new HasCode()), address(hub), address(new HasCode()));
        irm = new MockIrm();
        irm.set(uint256(0.1e18) / 365 days); // 10% a year
        mm = new MockMorpho(address(irm), feeTo);
        morpho = IMorpho(address(mm));
        lender = new MorphoLender(morpho, IMinterHub(address(hub)), treasury, Gov.tl(governor), address(irm), allocator, calendar, pulse);
        faucet = new TestSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](2);
        list[0] = MinterHub.NewSpoke(address(faucet), 1_000_000e18, false, 0);
        list[1] = MinterHub.NewSpoke(address(lender), LENDER_HUB_CAP, true, 2_000);
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), list));
        _pass(48 hours);
        Gov.exec(address(hub), 0x10);

        seeder = new StockMarketSeeder(morpho);
        liq = new StockLiquidator(morpho, IMorphoLender(address(lender)), usd, operator, governor, treasury);
        faucet.mint(address(liq), 50_000e18); // the float
        for (uint256 i; i < N; ++i) {
            stock[i] = new MockERC20(string.concat("STK", vm.toString(i)), 18);
            oracle[i] = _mockOracle(address(stock[i]), address(usd));
            mp[i] = MarketParams(address(usd), address(stock[i]), address(oracle[i]), address(irm), LLTV);
            _seed(mp[i]);
            _approve(mp[i], 100_000e18);
        }
        address[3] memory who = [alice, bob, outsider];
        for (uint256 k; k < 3; ++k) {
            faucet.mint(who[k], 200_000e18);
            vm.startPrank(who[k]);
            usd.approve(address(morpho), type(uint256).max);
            for (uint256 i; i < N; ++i) {
                stock[i].mint(who[k], 100_000e18);
                stock[i].approve(address(morpho), type(uint256).max);
            }
            vm.stopPrank();
        }
    }

    /// @dev A mock StockOracle bound to this lender's governor, calendar and Pulse (what APPROVE checks).
    function _mockOracle(address tok, address loan) internal returns (MockStockOracle o) {
        o = new MockStockOracle(tok, loan, address(morpho), PX);
        o.bind(governor, calendar, pulse);
    }

    function _seed(MarketParams memory p) internal {
        faucet.mint(address(this), 1e18);
        MockERC20(p.collateralToken).mint(address(this), 10e18);
        usd.approve(address(seeder), 1e18);
        MockERC20(p.collateralToken).approve(address(seeder), 10e18);
        seeder.create(p, 1e18, 10e18, 1e18);
    }

    function _approve(MarketParams memory p, uint128 cap) internal {
        vm.prank(governor);
        Gov.tlOf(address(lender)).queue(address(lender), abi.encode(APPROVE, p, cap));
        _pass(48 hours);
        Gov.execNotBy(stranger, address(lender), APPROVE);
    }

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12 + 1);
    }

    function _id(MarketParams memory p) internal pure returns (Id) {
        return Id.wrap(keccak256(abi.encode(p)));
    }

    function _row() internal view returns (MinterHub.Spoke memory s) {
        (s.spoke, s.exotic, s.frozen, s.reserveShareBps, s.cap, s.outstanding, s.bad, s.mark, s.covered) = hub.rows(1);
    }

    function _principal(uint256 i) internal view returns (uint256 p) {
        (,, p) = lender.marketOf(i);
    }

    function _cap(uint256 i) internal view returns (uint256 c) {
        (, c,) = lender.marketOf(i);
    }

    function _shares(uint256 i) internal view returns (uint256) {
        return morpho.position(_id(mp[i]), address(lender)).supplyShares;
    }

    /// @dev The lender's claim in market i as Morpho reads it now (stored state, no accrual).
    function _claimStored(uint256 i) internal view returns (uint256) {
        Market memory m = morpho.market(_id(mp[i]));
        return _shares(i) * (uint256(m.totalSupplyAssets) + 1) / (uint256(m.totalSupplyShares) + 1e6);
    }

    function _supply(uint256 i, uint256 x) internal {
        vm.prank(allocator);
        lender.supply(i, x);
    }

    /// @dev alice borrows `debt` against `coll` tokens in market i.
    function _borrow(uint256 i, uint256 coll, uint256 debt) internal {
        vm.startPrank(alice);
        morpho.supplyCollateral(mp[i], coll, alice, "");
        morpho.borrow(mp[i], debt, 0, alice, alice);
        vm.stopPrank();
    }

    /// @dev The price falls so alice is under water; an outside liquidator takes ALL her collateral (bad debt realised).
    function _badDebtByOutsider(uint256 i, uint256 newPx) internal {
        oracle[i].set(newPx);
        uint256 coll = morpho.position(_id(mp[i]), alice).collateral;
        vm.prank(outsider);
        morpho.liquidate(mp[i], alice, coll, 0, "");
    }
}
