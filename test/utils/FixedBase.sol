// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MockERC20} from "./Mocks.sol";
import {MockStakedImd} from "./MockStakedImd.sol";
import {TestSpoke} from "./HubKit.sol";
import {Gov} from "./Gov.sol";

contract WithCode {}

/// @notice A real ImdUSD + MinterHub (rows: 0 = a faucet spoke for test imdUSD, 1 = FixedLoans, exotic, cap 10,000, 50%
/// share), the sIMD stand-in with 8 IMD per 1.0 sIMD, and FixedLoans at the spec's starting numbers, affirmed, bucket full.
abstract contract FixedBase is Test {
    uint128 constant CAP = 10_000e18;
    uint128 constant PRICE = 0.7e18;
    uint128 constant DAILY = 1_000e18;
    uint128 constant SURGE = 3_000e18;
    uint256 constant ONE = 1e24; // 1.0 sIMD

    address governor = makeAddr("safe");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice"); // borrower
    address bob = makeAddr("bob"); // payer / buyer
    address carol = makeAddr("carol"); // second buyer
    address stranger = makeAddr("stranger");

    ImdUSD usd;
    MinterHub hub;
    TestSpoke faucet;
    MockERC20 imd;
    MockStakedImd simd;
    FixedLoans fl;

    function _terms() internal pure returns (FixedLoans.Terms memory) {
        return FixedLoans.Terms(14 days, 24 hours, 100, 3, 80_000, 6 hours, 72 hours, 5_000);
    }

    function _limits() internal pure returns (FixedLoans.Limits memory) {
        return FixedLoans.Limits(DAILY, SURGE, 50e18, 7 days);
    }

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        vm.roll(20_000_000);
        usd = new ImdUSD(address(this), 1_000_000e18, address(0));
        hub = new MinterHub(usd, Gov.tl(governor), treasury, 5_000_000e18, 500_000e18, 500_000e18, 3);
        usd.wire(address(new WithCode()), address(hub), address(new WithCode()));
        imd = new MockERC20("IMD", 18);
        simd = new MockStakedImd(imd);
        fl = new FixedLoans(IMinterHub(address(hub)), IERC20(address(simd)), treasury, Gov.tl(governor), PRICE, _terms(), _limits());
        faucet = new TestSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](2);
        list[0] = MinterHub.NewSpoke(address(faucet), 4_000_000e18, false, 0);
        list[1] = MinterHub.NewSpoke(address(fl), CAP, true, 5_000);
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), list));
        _pass(48 hours);
        Gov.exec(address(hub), 0x10);
        // a vault others use too, at 8 IMD per 1.0 sIMD
        imd.mint(address(this), 1_000_000e18);
        imd.approve(address(simd), type(uint256).max);
        simd.deposit(100_000e18, address(0xBEEF));
        imd.transfer(address(simd), 700_000e18);
        address[4] memory who = [alice, bob, carol, stranger];
        for (uint256 i; i < 4; ++i) {
            faucet.mint(who[i], 500_000e18);
            imd.mint(who[i], 1_000_000e18);
            vm.startPrank(who[i]);
            imd.approve(address(simd), type(uint256).max);
            simd.deposit(800_000e18, who[i]);
            simd.approve(address(fl), type(uint256).max);
            usd.approve(address(fl), type(uint256).max);
            vm.stopPrank();
        }
        _affirm();
    }

    // ---------------------------------------------------------------- helpers

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12 + 1);
    }

    function _affirm() internal {
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
    }

    /// @dev Shares that borrow at least `debt` at the price in force.
    function _sharesFor(uint256 debt) internal view returns (uint256) {
        uint256 assets_ = (debt * 1e18 + fl.lendPrice() - 1) / fl.lendPrice();
        return simd.convertToShares(assets_) + 1e7;
    }

    function _open(address who, uint256 debt) internal returns (uint256 id) {
        uint256 s = _sharesFor(debt);
        vm.prank(who);
        id = fl.open(s, 0);
    }

    function _gov(bytes memory payload) internal {
        vm.prank(governor);
        Gov.tlOf(address(fl)).queue(address(fl), payload);
    }

    /// @dev Propose, wait, a stranger applies, the Safe affirms (wave-6 swarm J2/J3/J4: an applied change lends only after an
    /// affirm).
    function _govApply(bytes memory payload) internal {
        _gov(payload);
        _pass(48 hours);
        Gov.execNotBy(stranger, address(fl), abi.decode(payload, (uint8)));
        _affirm();
    }

    function _hubGov(bytes memory payload) internal {
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), payload);
    }

    /// @dev Into the window in which `extend(id)` is allowed, with the price affirmed.
    function _toExtend(uint256 id) internal {
        uint256 at = fl.loan(id).expiry - fl.extendWindow();
        if (vm.getBlockTimestamp() < at) _pass(at - vm.getBlockTimestamp());
        _affirm();
    }

    function _extend(address who, uint256 id) internal {
        _toExtend(id);
        vm.prank(who);
        fl.extend(id, type(uint256).max);
    }

    /// @dev To the first second `forfeit(id)` is allowed.
    function _toForfeit(uint256 id) internal {
        FixedLoans.Loan memory l = fl.loan(id);
        uint256 at = uint256(l.expiry) + l.grace + 1;
        if (vm.getBlockTimestamp() < at) _pass(at - vm.getBlockTimestamp());
    }

    function _forfeited(address who, uint256 debt) internal returns (uint256 id) {
        id = _open(who, debt);
        _toForfeit(id);
        vm.prank(stranger);
        fl.forfeit(id);
    }

    function _row() internal view returns (MinterHub.Spoke memory s) {
        (s.spoke, s.exotic, s.frozen, s.reserveShareBps, s.cap, s.outstanding, s.bad, s.mark, s.covered) = hub.rows(1);
    }

    /// @dev P3's identity (I1), read after every scenario that moves money.
    function _assertBooks() internal view {
        assertEq(uint256(fl.openDebt()) + fl.saleDebt(), _row().outstanding, "I1: sum of debts == hub outstanding");
        uint256 o;
        uint256 s;
        uint256 sh;
        for (uint256 id = 1; id < fl.nextId(); ++id) {
            FixedLoans.Loan memory l = fl.loan(id);
            if (l.state == 1) o += l.debt;
            if (l.state == 2) s += l.debt;
            sh += l.shares;
        }
        assertEq(o, fl.openDebt(), "openDebt");
        assertEq(s, fl.saleDebt(), "saleDebt");
        assertEq(simd.balanceOf(address(fl)), sh, "holds exactly the loans' shares");
        assertEq(usd.allowance(address(fl), address(hub)), 0, "no allowance left");
    }
}
