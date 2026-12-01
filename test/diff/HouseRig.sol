// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "./before/test/utils/System.sol";
import {MockERC20, MockFeed} from "./before/test/utils/Mocks.sol";
import {ParametersBase} from "./before/src/ParametersBase.sol";
import {IFeed} from "./before/src/interfaces/IFeed.sol";
import {Adjust} from "./before/src/interfaces/IPositions.sol";
import {Backstop} from "./before/src/backstop/Backstop.sol";
import {PricerOracle} from "./before/src/backstop/PricerOracle.sol";
import {IBackstopOracle, ILedgerCover} from "./before/src/backstop/IBackstop.sol";

/// @notice One side of the core strip's differential fuzz: a whole system with the
/// blue-chip shapes only (ETH: one Chainlink-style leg; BTC: two legs with a skew; a blue Backstop sleeve), driven by
/// `act` with the same call sequence as its twin, and read back whole by `state`. This one: the pre-strip system, FROZEN in test/diff/before/ (the house mirror as it stood when the
/// strip was applied: the audited 07b1a00 code + the minter hub; src/house itself has since changed by design).
contract HouseRig is System {
    bytes32 public constant ETH = "ETH";
    bytes32 public constant BTC = "BTC";
    uint256 public constant USERS = 4;

    MockERC20 public weth;
    MockERC20 public wbtc;
    MockFeed public ethFeed;
    MockFeed public btcMedian;
    MockFeed public btcSpot;
    Backstop public blue;
    address[4] public users;
    address public depositor;

    constructor() {
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        ethFeed = new MockFeed(2_000e18);
        btcMedian = new MockFeed(60_000e28); // per 1e18 raw units of an 8-decimal token
        btcSpot = new MockFeed(60_000e28);
        _deploySystem(IERC20(address(new MockERC20("v1", 18))));
        ParametersBase.Risk memory er = _risk(1.4e18, 50_000_000e18);
        er.skew = 0.02e18;
        ParametersBase.Risk memory br = _risk(1.5e18, 50_000_000e18);
        br.chop = 0.12e18;
        br.skew = 0.02e18;
        _addIlk(ETH, address(weth), ethFeed, ethFeed, IFeed(address(0)), address(0), address(0), true, er);
        _addIlk(BTC, address(wbtc), btcMedian, btcSpot, IFeed(address(0)), address(0), address(0), true, br);
        PricerOracle oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(weth), ETH);
        oracle.setIlk(address(wbtc), BTC);
        oracle.seal();
        blue = new Backstop(IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), false, "blue", "bB");
        blue.addIlk(ETH, address(weth), 0, 0, 0); // no seller: the Allocator is not deployed
        blue.addIlk(BTC, address(wbtc), 0, 0, 0);
        params.setGenesisBackstops(address(blue), address(0), 0);
        blue.wire(address(liquidator), address(params), address(0));
        blue.seal();
        params.seal();
        depositor = makeAddr("depositor");
        for (uint256 i; i < USERS; ++i) {
            users[i] = makeAddr(string(abi.encodePacked("user", vm.toString(i))));
            _fund(users[i]);
        }
        _fund(depositor);
        vm.prank(depositor);
        usd.approve(address(blue), type(uint256).max);
    }

    function _fund(address u) internal {
        weth.mint(u, 1_000_000e18);
        wbtc.mint(u, 100_000e8);
        vm.startPrank(u);
        weth.approve(address(ledger), type(uint256).max);
        wbtc.approve(address(ledger), type(uint256).max);
        usd.approve(address(ledger), type(uint256).max);
        usd.approve(address(redeemer), type(uint256).max);
        vm.stopPrank();
    }

    function ilkAt(uint256 k) public pure returns (bytes32) {
        return k % 2 == 0 ? ETH : BTC;
    }

    function idOf(uint256 u, uint256 k) public view returns (uint256) {
        return uint256(keccak256(abi.encode(users[u % USERS], ilkAt(k), uint256(0))));
    }

    /// @notice Prices: both rigs' feeds take the same values at the same time (the test warps the shared clock).
    function setPrices(uint256 eth, uint256 btcM, uint256 btcS) external {
        ethFeed.set(eth);
        btcMedian.set(btcM);
        btcSpot.set(btcS);
    }

    function refresh() external {
        ethFeed.set(ethFeed.value());
        btcMedian.set(btcMedian.value());
        btcSpot.set(btcSpot.value());
    }

    /// @notice One user action. Returns whether it succeeded and its return or revert data.
    function act(uint8 op, uint256 u, uint256 k, int256 dColl, int256 dDebt, uint64 rate) external returns (bool ok, bytes memory ret) {
        address who = users[u % USERS];
        bytes32 ilk = ilkAt(k);
        uint256 id = idOf(u, k);
        op = op % 7;
        if (op == 0) {
            (uint256 p, uint256 n) = sorted.findInsertPosition(ilk, rate);
            vm.prank(who);
            (ok, ret) = address(ledger).call(
                abi.encodeCall(ledger.open, (ilk, 0, Adjust(dColl, dDebt, rate, p, n, false, type(uint256).max, address(0))))
            );
        } else if (op == 1) {
            vm.prank(who);
            (ok, ret) = address(ledger).call(abi.encodeCall(ledger.setRate, (id, rate, 0, 0)));
        } else if (op == 2) {
            vm.prank(who);
            (ok, ret) = address(redeemer).call(
                abi.encodeCall(redeemer.redeem, (ilk, uint256(dDebt < 0 ? -dDebt : dDebt), 0.05e18, 10, 0))
            );
        } else if (op == 3) {
            vm.prank(who);
            (ok, ret) = address(liquidator).call(abi.encodeWithSignature("liquidate(uint256)", idOf(u + 1, k)));
        } else if (op == 4) {
            vm.prank(depositor);
            (ok, ret) = address(blue).call(abi.encodeCall(blue.deposit, (uint256(dDebt < 0 ? -dDebt : dDebt) % 50_000e18, depositor)));
        } else if (op == 5) {
            (ok, ret) = address(blue).call(abi.encodeCall(blue.realize, (depositor)));
        } else {
            // borrow imdUSD for the depositor so the sleeve can be funded
            (uint256 p, uint256 n) = sorted.findInsertPosition(ETH, 0.05e18);
            vm.prank(depositor);
            (ok, ret) = address(ledger).call(
                abi.encodeCall(ledger.open, (ETH, 0, Adjust(100e18, 50_000e18, 0.05e18, p, n, false, type(uint256).max, address(0))))
            );
        }
    }

    function accrue() external {
        ledger.accrue(ETH);
        ledger.accrue(BTC);
    }

    /// @notice Everything both systems must agree on, as one blob.
    function state() external view returns (bytes memory s) {
        for (uint256 k; k < 2; ++k) {
            bytes32 ilk = ilkAt(k);
            (uint128 debt, uint128 coll, uint256 weighted, uint64 last, uint128 bad) = ledger.ilkState(ilk);
            s = abi.encodePacked(s, debt, coll, weighted, last, bad, redeemer.decayedBaseRate(ilk));
            for (uint256 u; u < USERS; ++u) {
                uint256 id = idOf(u, k);
                (, bytes memory pos) = address(ledger).staticcall(abi.encodeWithSignature("position(uint256)", id));
                (, bytes memory mark) = address(liquidator).staticcall(abi.encodeWithSignature("marks(uint256)", id));
                s = abi.encodePacked(s, ledger.debtOf(id), pos, mark);
            }
        }
        for (uint256 u; u < USERS; ++u) {
            address a = users[u];
            s = abi.encodePacked(s, usd.balanceOf(a), weth.balanceOf(a), wbtc.balanceOf(a));
        }
        s = abi.encodePacked(
            s,
            usd.totalSupply(),
            usd.balanceOf(address(treasury)),
            weth.balanceOf(address(treasury)),
            wbtc.balanceOf(address(treasury)),
            ledger.totalBadDebt(),
            ledger.reserveBacked()
        );
        s = abi.encodePacked(
            s, blue.vested(), blue.tracked(), blue.staged(), blue.totalSupply(), blue.coll(address(weth)), blue.coll(address(wbtc))
        );
    }
}
