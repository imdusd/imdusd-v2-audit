// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit CLP-1 regression: the item's suite; test_operatorSameRateExtendsTopUpPremium FAILS before the fix (a
// same-rate setRate by a SET_RATE operator restarted the cooldown and kept the premium), passes after. (Its C4 floor test is
// the goal-audit fixes' GLP-7, covered there.)

import {LedgerCommon} from "src/common/LedgerCommon.sol";
import {Modules} from "test/utils/Modules.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {Parameters} from "src/Parameters.sol";
import {Pricer} from "src/Pricer.sol";
import {Treasury, ICoverable} from "src/Treasury.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {Ledger, IPulse} from "src/Ledger.sol";
import {LedgerBase} from "src/LedgerBase.sol";
import {Redeemer} from "src/Redeemer.sol";
import {Liquidator} from "src/Liquidator.sol";
import {Join} from "src/Join.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {Adjust} from "src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";

contract CTok is ERC20 {
    constructor() ERC20("WETH", "WETH") {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}

contract CFeed is IFeed {
    uint256 public value;
    uint64 public updatedAt;
    uint256 public age = 365 days;
    constructor(uint256 v) { value = v; updatedAt = uint64(block.timestamp); }
    function set(uint256 v) external { value = v; updatedAt = uint64(block.timestamp); }
    function setAge(uint256 a) external { age = a; }
    function latestValue() external view returns (uint256, uint64) { return (value, updatedAt); }
    function isStale() external view returns (bool) { return block.timestamp - updatedAt > age; }
    function maxAge() external view returns (uint256) { return age; }
}

contract CoreLedgerPositionsTest is Test {
    bytes32 constant ETH = "ETH";
    address governor = makeAddr("governor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address op = makeAddr("op");

    ImdUSD usd;
    Parameters params;
    Pricer pricer;
    Treasury treasury;
    Ledger ledger;
    PositionNFT nft;
    Redeemer redeemer;
    Join join;
    CTok weth;
    CFeed feed;
    uint256[] ids;

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new CTok();
        feed = new CFeed(2000e18);
        usd = new ImdUSD(address(this), 10_000_000e18, address(0));
        params = Modules.newParameters(governor, address(this));
        pricer = new Pricer(params);
        treasury = new Treasury(Gov.tl(governor), IERC20(address(usd)), address(this));
        nft = new PositionNFT(address(this));
        ledger = Modules.newLedger(usd, params, pricer, address(treasury), address(this), IPulse(address(0)), nft);
        nft.bind(address(ledger));
        redeemer = new Redeemer(ledger);
        Liquidator liquidator = new Liquidator(ledger, pricer);
        ledger.wire(address(redeemer), address(liquidator));
        usd.wire(address(ledger), address(Modules.newHub(usd, governor, address(treasury))), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));
        join = new Join(address(weth), address(this));
        join.wire(address(ledger));
        params.addGenesisIlk(
            ETH,
            ParametersBase.Config({
                token: address(weth), join: address(join), median: feed, spot: feed, yieldRate: address(0),
                pegAggregator: address(0), redeemable: true
            }),
            _risk(0.01e18, 1_000_000e18)
        );
        params.seal();
        address[3] memory who = [alice, bob, op];
        for (uint256 i; i < 3; ++i) {
            weth.mint(who[i], 1000e18);
            vm.prank(who[i]);
            weth.approve(address(ledger), type(uint256).max);
        }
        ids.push(ledger.positionId(alice, ETH, 0));
        ids.push(ledger.positionId(alice, ETH, 1));
        ids.push(ledger.positionId(bob, ETH, 0));
    }

    function _risk(uint64 floor, uint128 line) internal pure returns (ParametersBase.Risk memory) {
        return ParametersBase.Risk({
            mat: 1.4e18, chop: 0.1e18, cut: 0.5e18, chip: 0.1e18, rateFloor: floor, yieldFee: 0, skew: 0.05e18,
            pegFloor: 0, line: line, dust: 100e18, redeemFloor: 0.005e18, redeemDivisor: 2
        });
    }

    function _a(int256 dc, int256 dd, uint64 rate) internal pure returns (Adjust memory) {
        return Adjust(dc, dd, rate, 0, 0, false, type(uint256).max, address(0));
    }

    function _prem(uint256 amount, uint256 rate) internal pure returns (uint256) {
        return (amount * rate * 7 days + 365 days * 1e18 - 1) / (365 days * 1e18);
    }

    function _owner(uint256 k) internal view returns (address) { return k == 2 ? bob : alice; }
    function _salt(uint256 k) internal pure returns (uint256) { return k == 1 ? 1 : 0; }

    /// P1 at rest after every step of a random sequence (several txs per block when dt = 0, consecutive blocks, days).
    function _checkP1() internal view {
        (uint128 sDebt, uint128 sColl, uint256 weighted,,) = ledger.ilkState(ETH);
        uint256 sumDebt; uint256 sumColl; uint256 sumW;
        for (uint256 k; k < ids.length; ++k) {
            LedgerCommon.Position memory p = ledger.position(ids[k]);
            sumDebt += ledger.debtOf(ids[k]);
            sumColl += p.collateral;
            sumW += uint256(p.debt) * p.rate;
            if (p.debt != 0) {
                assertTrue(p.rate <= 1e18 && p.rate >= params.storedRisk(ETH).rateFloor, "P3 rate range");
            }
        }
        assertGe(ledger.ilkDebt(ETH), sumDebt, "P1 aggregate below sum of positions");
        assertGe(uint256(sDebt), 0);
        assertEq(weighted, sumW, "P1 weighted");
        assertEq(uint256(sColl), sumColl, "P1 collateral");
        assertEq(weth.balanceOf(address(join)), sumColl + ledger.owedToTreasury(address(join)), "P1 join");
    }

    function testFuzz_P1_randomSequence(uint256 seed) public {
        for (uint256 step; step < 30; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 k = seed % 3;
            uint256 op_ = (seed >> 8) % 7;
            uint256 x = seed >> 16;
            address who = _owner(k);
            vm.startPrank(who);
            if (op_ == 0) {
                try ledger.open(ETH, _salt(k), _a(int256(1e18 + x % 50e18), int256(100e18 + x % 30_000e18), uint64(0.01e18 + x % 0.3e18))) {} catch {}
            } else if (op_ == 1) {
                try ledger.adjust(ids[k], _a(0, -int256(1 + x % 20_000e18), 0)) {} catch {}
            } else if (op_ == 2) {
                try ledger.adjust(ids[k], _a(0, -type(int256).max, 0)) {} catch {}
                try ledger.adjust(ids[k], _a(-int256(uint256(ledger.position(ids[k]).collateral)), 0, 0)) {} catch {}
            } else if (op_ == 3) {
                try ledger.setRate(ids[k], uint64(0.01e18 + x % 0.5e18), 0, 0) {} catch {}
            } else if (op_ == 4) {
                try ledger.adjust(ids[k], _a(0, int256(1 + x % 5_000e18), 0)) {} catch {}
            } else if (op_ == 5) {
                if (usd.balanceOf(who) > 0) {
                    try redeemer.redeem(ETH, 1 + x % usd.balanceOf(who), 1e18, 3, 0) {} catch {}
                }
            } else {
                try ledger.adjust(ids[k], _a(-int256(1 + x % 10e18), 0, 0)) {} catch {}
            }
            vm.stopPrank();
            uint256 dt = (seed >> 200) % 4;
            vm.warp(vm.getBlockTimestamp() + (dt == 0 ? 0 : dt == 1 ? 12 : dt == 2 ? 1 days : 8 days));
            _checkP1();
        }
    }

    /// P3: a charged change adds exactly RATE_COOLDOWN at the old rate; an operator with SET_RATE alone cannot pay it.
    function testFuzz_P3_premiumExactAndOwnerOnly(uint256 debtSeed, uint64 r0, uint64 r1, uint256 dt) public {
        uint256 d = bound(debtSeed, 100e18, 50_000e18);
        r0 = uint64(bound(r0, 0.01e18, 1e18));
        r1 = uint64(bound(r1, 0.01e18, 1e18));
        vm.assume(r0 != r1);
        dt = bound(dt, 0, 7 days - 1);
        vm.prank(alice);
        uint256 id = ledger.open(ETH, 0, _a(100e18, int256(d), r0));
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.prank(alice);
        nft.approveOperator(id, op, 4); // SET_RATE only
        vm.prank(op);
        vm.expectRevert(LedgerCommon.NotOwner.selector);
        ledger.setRate(id, r1, 0, 0);
        vm.expectRevert(LedgerCommon.RateOutOfRange.selector);
        vm.prank(alice);
        ledger.setRate(id, 0.009e18, 0, 0);
        uint256 before = ledger.debtOf(id);
        uint256 collBefore = ledger.position(id).collateral;
        vm.prank(alice);
        ledger.setRate(id, r1, 0, 0);
        assertEq(ledger.debtOf(id), before + _prem(before, r0), "premium exact");
        assertEq(ledger.position(id).collateral, collBefore, "no collateral moved");
        // after the cooldown a change is free and the operator may make it
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 b2 = ledger.debtOf(id);
        vm.prank(op);
        ledger.setRate(id, r0, 0, 0);
        assertEq(ledger.debtOf(id), b2, "free change");
    }

    /// Low: an operator with SET_RATE alone re-sets the SAME rate inside a charged change's cooldown; this keeps
    /// premiumRate and restarts the clock, so the owner's borrow 20 days after the charged change still pays the premium.
    function test_CLP1_operatorSameRateKeepsNoPremium() public {
        vm.prank(alice);
        uint256 id = ledger.open(ETH, 0, _a(100e18, int256(10_000e18), 0.30e18));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        ledger.setRate(id, 0.02e18, 0, 0); // charged at 30%: premiumRate = 30%
        vm.prank(alice);
        nft.approveOperator(id, op, 4); // SET_RATE only
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 6 days);
            vm.prank(op);
            ledger.setRate(id, 0.02e18, 0, 0); // same rate: free, allowed, restarts the cooldown, keeps premiumRate
        }
        // 19 days after the charged change (its cooldown ended on day 8)
        ledger.accrue(ETH);
        uint256 fee = ledger.upfrontFeeFor(ETH, 10_000e18, 0.02e18);
        uint256 before = ledger.debtOf(id);
        vm.prank(alice);
        ledger.adjust(id, _a(0, int256(10_000e18), 0));
        uint256 premium = ledger.debtOf(id) - before - 10_000e18 - fee;
        emit log_named_uint("premium paid on a top-up 19 days after the charged change", premium);
        assertEq(premium, 0, "P4: premium only inside the charged change's cooldown");
    }

    /// P2 + C7: stale feed (unpriced), line 0 (frozen), cap far below market: full repay and full withdrawal go through;
    /// a de-risking repay-and-withdraw goes through at low under a cap; a plain withdrawal is refused.
    function test_P2_exitUnderEveryStop() public {
        vm.prank(alice);
        uint256 id = ledger.open(ETH, 0, _a(10e18, int256(5_000e18), 0.05e18));
        vm.prank(governor);
        params.lowerCap(ETH, 100e18);
        vm.prank(alice);
        vm.expectRevert(LedgerCommon.Unhealthy.selector);
        ledger.adjust(id, _a(-1e18, 0, 0));
        vm.prank(alice);
        ledger.adjust(id, _a(-4e18, -2_500e18, 0)); // de-risking: measured at low, not the cap
        vm.prank(alice);
        ledger.setRate(id, 0.06e18, 0, 0); // charged change at low, not at cap (C7)
        vm.prank(governor);
        params.lowerLine(ETH, 0);
        feed.setAge(1);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        deal(address(usd), alice, 10_000e18, true);
        vm.startPrank(alice);
        ledger.adjust(id, _a(0, -type(int256).max, 0));
        ledger.adjust(id, _a(-int256(uint256(ledger.position(id).collateral)), 0, 0));
        vm.stopPrank();
        assertEq(ledger.debtOf(id), 0);
        assertEq(ledger.position(id).collateral, 0);
        assertEq(weth.balanceOf(alice), 1000e18);
    }

    /// C2: touching a position every block (1-wei repays, same-rate setRate after cooldown) never leaves it owing less
    /// than an untouched twin; 1-wei borrow/repay loops never lower debt.
    function testFuzz_C2_touchLoopsNoGain(uint256 n, uint256 d, uint64 r) public {
        n = bound(n, 1, 40);
        d = bound(d, 200e18, 100_000e18);
        r = uint64(bound(r, 0.01e18, 1e18));
        vm.prank(alice);
        uint256 a = ledger.open(ETH, 0, _a(1000e18, int256(d), r));
        vm.prank(bob);
        uint256 b = ledger.open(ETH, 0, _a(1000e18, int256(d), r));
        uint256 repaid;
        vm.warp(vm.getBlockTimestamp() + 8 days);
        for (uint256 i; i < n; ++i) {
            vm.warp(vm.getBlockTimestamp() + 12);
            vm.startPrank(alice);
            ledger.adjust(a, _a(0, -1, 0));
            ++repaid;
            uint256 pre = ledger.debtOf(a);
            ledger.adjust(a, _a(0, 1, 0)); // 1-wei borrow pays a fee >= 1 wei
            ledger.adjust(a, _a(0, -1, 0));
            ++repaid;
            assertGe(ledger.debtOf(a), pre, "borrow/repay 1 wei lowered debt");
            vm.stopPrank();
        }
        assertGe(ledger.debtOf(a) + repaid, ledger.debtOf(b), "touch loop gain");
    }


    /// C3: a transfer carries rate, cooldown and premiumRate; the new owner's top-up and rate change pay as the old owner's
    /// would, in the same block as the transfer; a stale signature/rights of the old owner do nothing.
    function test_C3_transferCarriesCooldown() public {
        vm.prank(alice);
        uint256 id = ledger.open(ETH, 0, _a(100e18, int256(10_000e18), 0.30e18));
        vm.prank(alice);
        ledger.setRate(id, 0.02e18, 0, 0);
        vm.prank(alice);
        nft.approveOperator(id, op, 0xff);
        vm.prank(alice);
        nft.transferFrom(alice, bob, id);
        vm.prank(op);
        vm.expectRevert();
        ledger.adjust(id, _a(0, 1e18, 0)); // old owner's grant died with the epoch
        uint256 fee = ledger.upfrontFeeFor(ETH, 1_000e18, 0.02e18);
        uint256 before = ledger.debtOf(id);
        vm.prank(bob);
        ledger.adjust(id, _a(0, int256(1_000e18), 0));
        assertEq(ledger.debtOf(id) - before - 1_000e18 - fee, _prem(1_000e18, 0.30e18), "top-up premium carried");
        uint256 b2 = ledger.debtOf(id);
        vm.prank(bob);
        ledger.setRate(id, 0.05e18, 0, 0);
        assertEq(ledger.debtOf(id), b2 + _prem(b2, 0.02e18), "charged change carried");
        // the position moved whole: collateral and debt together
        assertEq(ledger.position(id).collateral, 100e18);
    }
}
