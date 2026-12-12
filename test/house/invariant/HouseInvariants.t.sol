// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {Faucet} from "../utils/Modules.sol";
import {MockFeed} from "../utils/Mocks.sol";
import {Ledger} from "../../../src/house/Ledger.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {MinterHub} from "../../../src/hub/MinterHub.sol";
import {ImdUSD} from "../../../src/ImdUSD.sol";
import {Adjust} from "../../../src/house/interfaces/IPositions.sol";
import {Gov} from "../../utils/Gov.sol";

/// @notice Random house actions, hub freezes and governance orders. Properties are checked after every
/// action from the hub's own counters and recorded, not reverted, so a hollow `fail_on_revert = false` run cannot hide them:
/// B2 (the house's used rises only inside a borrow, by the amount borrowed), B1 (used never above the cap in force at the
/// last mint), B3 (a funded full repayment and a liquidation payment never fail for want of a mint).
contract HouseHandler is Test {
    Ledger immutable ledger;
    Liquidator immutable liquidator;
    MinterHub immutable hub;
    Parameters immutable params;
    ImdUSD immutable usd;
    Faucet immutable faucet;
    MockFeed immutable ethFeed;
    MockFeed immutable simdFeed;
    address immutable governor;
    uint256 immutable row;
    address[4] users;
    address immutable stranger;
    bytes32[2] ilks = [bytes32("ETH"), bytes32("SIMD")];

    uint256 public brokeB2;
    uint256 public brokeB1;
    uint256 public brokeB3;
    uint256 public okBorrow;
    uint256 public okRepay;
    uint256 public okLiquidate;
    uint256 public okReport;
    uint256 public okGov;
    uint256 public okLift;
    uint256 public okCover;

    constructor(HouseRigView r) {
        ledger = r.ledger_();
        liquidator = r.liquidator_();
        hub = r.hub_();
        params = r.params_();
        usd = r.usd_();
        faucet = r.faucet_();
        ethFeed = r.ethFeed_();
        simdFeed = r.simdFeed_();
        governor = r.governor_();
        row = r.houseRow_();
        users = [r.alice_(), r.bob_(), r.carol_(), r.dave_()];
        stranger = makeAddr("stranger");
    }

    function _used() internal view returns (uint256) {
        return hub.usedOf(row);
    }

    function _cap() internal view returns (uint256 cap) {
        (,,,, cap,,,,) = hub.rows(row);
    }

    function _fresh() internal {
        ethFeed.set(ethFeed.value());
        simdFeed.set(simdFeed.value());
    }

    /// @dev Any action other than a borrow: the house's used must not rise.
    modifier noMint() {
        uint256 u0 = _used();
        _;
        if (_used() > u0) ++brokeB2;
    }

    function borrow(uint256 u, uint256 k, uint256 amt) external {
        address who = users[u % 4];
        bytes32 ilk = ilks[k % 2];
        uint256 price = k % 2 == 0 ? ethFeed.value() : simdFeed.value();
        amt = bound(amt, 100e18, 50_000e18);
        uint256 coll = amt * 3e18 / price + 1e18; // ~300%
        uint256 u0 = _used();
        vm.prank(who);
        try ledger.open(ilk, 0, Adjust(int256(coll), int256(amt), 0.1e18, 0, 0, false, type(uint256).max, address(0))) {
            ++okBorrow;
            if (_used() != u0 + amt) ++brokeB2;
            if (_used() > _cap()) ++brokeB1;
        } catch {
            if (_used() != u0) ++brokeB2;
        }
    }

    function repayAll(uint256 u, uint256 k) external noMint {
        address who = users[u % 4];
        bytes32 ilk = ilks[k % 2];
        uint256 id = ledger.positionId(who, ilk, 0);
        uint256 debt = ledger.debtOf(id);
        if (debt == 0) return;
        if (usd.balanceOf(who) < debt) {
            try faucet.give(who, debt - usd.balanceOf(who)) {} catch {
                return; // the faucet's own row may be capped by a governance order: unfunded, not a B3 case
            }
        }
        vm.prank(who);
        try ledger.adjust(id, Adjust(0, -type(int256).max, 0, 0, 0, false, type(uint256).max, address(0))) {
            ++okRepay;
        } catch {
            ++brokeB3;
        }
    }

    function movePrice(uint256 k, uint256 bps) external noMint {
        bps = bound(bps, 2_000, 15_000);
        MockFeed f = k % 2 == 0 ? ethFeed : simdFeed;
        f.set(f.value() * bps / 10_000 + 1);
    }

    function passTime(uint256 dt) external noMint {
        vm.warp(vm.getBlockTimestamp() + bound(dt, 1, 30 days));
        _fresh();
    }

    function liquidate(uint256 u, uint256 k) external noMint {
        uint256 id = ledger.positionId(users[u % 4], ilks[k % 2], 0);
        (bool ok, bool priced) = ledger.healthy(id);
        if (ok || !priced || ledger.debtOf(id) == 0) return;
        try faucet.give(stranger, ledger.debtOf(id) * 2) {} catch {
            return;
        }
        vm.prank(stranger);
        try liquidator.liquidate(id) {
            ++okLiquidate;
        } catch (bytes memory err) {
            // a liquidation that reverts for a reason other than its own rules (unhealthy at the target, the edge bid
            // refusal path) would be a B3 failure: no mint can be what it waits for
            if (bytes4(err) == MinterHub.Frozen.selector || bytes4(err) == MinterHub.OverCap.selector) ++brokeB3;
        }
    }

    function report(uint256 k) external noMint {
        vm.prank(stranger);
        try ledger.reportLoss(ilks[k % 2]) {
            ++okReport;
        } catch {}
    }

    function coverAtHub(uint256 amt) external noMint {
        (uint256 bad,) = hub.lossOf(address(ledger));
        if (bad == 0) return;
        amt = bound(amt, 1, bad);
        try faucet.give(stranger, amt) {} catch {
            return;
        }
        vm.startPrank(stranger);
        try hub.cover(row, amt) {
            ++okCover;
        } catch {}
        vm.stopPrank();
    }

    function lift(uint256 u, uint256 k) external noMint {
        ledger.lift(ledger.positionId(users[u % 4], ilks[k % 2], 0));
        ++okLift;
    }

    /// Governance: instant tightenings, 48 h loosenings applied by anyone, and a floor raise on the house's Parameters.
    function govern(uint256 op, uint256 x) external noMint {
        op %= 8;
        vm.startPrank(governor);
        if (op == 0) hub.lowerCap(row, uint128(bound(x, 0, _used() + 100_000e18)));
        else if (op == 1) hub.freeze(row);
        else if (op == 2) hub.markLoss(row, uint128(bound(x, 1, 1_000e18)));
        else if (op == 3) hub.lowerTotalCap(uint128(bound(x, hub.totalUsed(), hub.totalCap())));
        vm.stopPrank();
        if (op >= 4) {
            uint8 kind;
            bytes memory p;
            if (op == 4) (kind, p) = (hub.UNFREEZE() | uint8(row), abi.encode(hub.UNFREEZE() | uint8(row)));
            else if (op == 5) (kind, p) = (hub.LOWER_MARK() | uint8(row), abi.encode(hub.LOWER_MARK() | uint8(row), uint128(0)));
            else if (op == 6) {
                kind = hub.SET_CAP() | uint8(row);
                p = abi.encode(kind, uint128(_cap() + bound(x, 1, 1_000_000e18)));
            } else {
                ParametersBase.Risk memory r = params.storedRisk(ilks[x % 2]);
                r.rateFloor = uint64(bound(x, 0.01e18, 0.3e18));
                vm.prank(governor);
                try Gov.tlOf(address(params)).queue(address(params), abi.encode(params.SET_RISK(), ilks[x % 2], r)) {} catch {}
                vm.warp(vm.getBlockTimestamp() + 48 hours);
                _fresh();
                Gov.asGov(address(params)); try Gov.tlOf(address(params)).execute(Gov.idOf(address(params))) {} catch {}
                ++okGov;
                return;
            }
            vm.prank(governor);
            try Gov.tlOf(address(hub)).queue(address(hub), p) {} catch {}
            vm.warp(vm.getBlockTimestamp() + 48 hours);
            _fresh();
            Gov.asGov(address(hub)); try Gov.tlOf(address(hub)).execute(Gov.idOf(address(hub), kind)) {} catch {}
        }
        ++okGov;
    }
}

/// @dev What the handler reads from the rig (internal state exposed).
interface HouseRigView {
    function ledger_() external view returns (Ledger);
    function liquidator_() external view returns (Liquidator);
    function hub_() external view returns (MinterHub);
    function params_() external view returns (Parameters);
    function usd_() external view returns (ImdUSD);
    function faucet_() external view returns (Faucet);
    function ethFeed_() external view returns (MockFeed);
    function simdFeed_() external view returns (MockFeed);
    function governor_() external view returns (address);
    function houseRow_() external view returns (uint256);
    function alice_() external view returns (address);
    function bob_() external view returns (address);
    function carol_() external view returns (address);
    function dave_() external view returns (address);
}

contract HouseInvariantsTest is HouseRig {
    HouseHandler handler;

    function ledger_() external view returns (Ledger) { return ledger; }
    function liquidator_() external view returns (Liquidator) { return liquidator; }
    function hub_() external view returns (MinterHub) { return hub; }
    function params_() external view returns (Parameters) { return params; }
    function usd_() external view returns (ImdUSD) { return usd; }
    function faucet_() external view returns (Faucet) { return faucet; }
    function ethFeed_() external view returns (MockFeed) { return ethFeed; }
    function simdFeed_() external view returns (MockFeed) { return simdFeed; }
    function governor_() external view returns (address) { return governor; }
    function houseRow_() external view returns (uint256) { return houseRow; }
    function alice_() external view returns (address) { return alice; }
    function bob_() external view returns (address) { return bob; }
    function carol_() external view returns (address) { return carol; }
    function dave_() external view returns (address) { return dave; }

    function setUp() public {
        _setUpHouse();
        handler = new HouseHandler(HouseRigView(address(this)));
        // the handler's stranger pays liquidations and covers: it approves the Ledger and the hub's cover burns its own
        vm.startPrank(makeAddr("stranger"));
        usd.approve(address(ledger), type(uint256).max);
        vm.stopPrank();
        targetContract(address(handler));
    }

    function invariant_B6_identity() public {
        _checkB6();
    }

    function invariant_B2_onlyABorrowMints() public view {
        assertEq(handler.brokeB2(), 0, "used rose outside a borrow, or by another amount");
    }

    function invariant_B1_usedInsideTheCap() public view {
        assertEq(handler.brokeB1(), 0, "a mint left used above the cap");
        assertLe(hub.unbacked(), hub.totalUsed());
    }

    function invariant_B3_exitsNeverWaitForAMint() public view {
        assertEq(handler.brokeB3(), 0, "a funded repayment or a liquidation failed on the hub");
    }

    /// The walk is not hollow: every kind of action lands.
    function test_houseHandlerNotHollow() public {
        handler.borrow(0, 0, 10_000e18);
        handler.borrow(1, 1, 5_000e18);
        handler.borrow(2, 1, 5_000e18);
        handler.passTime(20 days);
        handler.lift(0, 0);
        handler.govern(7, 0.2e18);
        handler.lift(0, 0);
        handler.movePrice(1, 2_000);
        handler.liquidate(1, 1);
        handler.report(1);
        handler.coverAtHub(1_000e18);
        handler.govern(1, 0);
        handler.repayAll(0, 0);
        handler.govern(4, 0);
        handler.govern(0, 0);
        handler.repayAll(2, 1);
        assertGt(handler.okBorrow(), 2);
        assertGt(handler.okLiquidate(), 0);
        assertGt(handler.okRepay(), 1);
        assertGt(handler.okLift(), 1);
        assertGt(handler.okGov(), 3);
        assertEq(handler.brokeB2() + handler.brokeB1() + handler.brokeB3(), 0);
        _checkB6();
    }
}
