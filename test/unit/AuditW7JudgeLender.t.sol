// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";
import {LenderBase} from "../utils/LenderBase.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {IMorphoLender} from "../../src/morpho/IMorphoLender.sol";

/// WAVE 7, panel 4 (Morpho lender + StockLiquidator), judge job 94f14292-18e2-4c65-8397-abb29b502d09.
/// M1  P10: the backstop never pays above the operator's maximum price maxRepaid / seizedAssets, in every Morpho mode.
/// L7  C10: a stranger's liquidation in front (1 wei) never makes the backstop's whole-collateral seize revert.
/// L3  P8: `pull` (anyone) and `withdraw` take principal out as far as Morpho's idle, before any interest is harvested.
/// D   (dropped specialist lead, kept): a liquidation that succeeds has run the lender's settle, at any gas limit.
contract AuditW7JudgeLenderTest is LenderBase {
    function _underWater() internal {
        _supply(0, 100_000e18);
        _borrow(0, 100e18, 6_000e18);
    }

    /// M1: the keeper read $40; at inclusion the oracle prices $50 (a held price over the latest answer). In repaidShares mode
    /// Morpho seizes repaid x LIF / $50: the float paid more than the seized stock is worth at the price the operator named.
    function test_M1_repaidSharesModeNeverPaysAboveTheOperatorsPrice() public {
        _underWater();
        uint256 keeperPx = 40e36;
        oracle[0].set(50e36);
        Market memory m = morpho.market(_id(mp[0]));
        uint256 shares = uint256(1_000e18) * m.totalBorrowShares / m.totalBorrowAssets; // ~1,000 imdUSD of debt
        uint256 maxRepaid = 1_001e18;
        vm.prank(operator);
        try liq.liquidate(mp[0], alice, 0, shares, maxRepaid) returns (uint256 seized, uint256 repaid) {
            assertLe(repaid, seized * keeperPx / 1e36, "float paid above the operator's price: maxRepaid does not cap it");
        } catch {}
        assertEq(usd.allowance(address(liq), address(morpho)), 0);
    }

    /// M1 + L7 property over any stranger seize in front and any price at inclusion: whatever lands pays at most
    /// maxRepaid / seizedAssets per token seized, and never leaves an allowance behind.
    function testFuzz_M1L7_priceBoundHoldsAfterAnyFrontRun(uint256 front, uint256 pxUsd, uint256 wantRaw) public {
        _underWater();
        pxUsd = bound(pxUsd, 20, 59);
        oracle[0].set(pxUsd * 1e36);
        front = bound(front, 0, 99e18);
        if (front != 0) {
            vm.prank(outsider);
            try morpho.liquidate(mp[0], alice, front, 0, "") {} catch {}
        }
        uint256 want = bound(wantRaw, 1e18, 100e18);
        uint256 maxRepaid = want * 40; // the operator's price: $40 per whole token
        vm.prank(operator);
        try liq.liquidate(mp[0], alice, want, 0, maxRepaid) returns (uint256 seized, uint256 repaid) {
            assertLe(seized, want, "seized more than asked");
            assertLe(repaid * want, maxRepaid * seized + want, "paid above maxRepaid / seizedAssets per token");
        } catch {}
        assertEq(usd.allowance(address(liq), address(morpho)), 0);
    }

    /// L7: an outsider liquidates 1 wei of the position before the backstop's whole-collateral seize (the read is stale by
    /// 1 wei). The backstop still lands, takes what is left, and the bad debt is realised and reported in the same call.
    function test_L7_dustLiquidationInFrontDoesNotBlockTheFullSeize() public {
        _underWater();
        oracle[0].set(40e36);
        vm.prank(outsider);
        morpho.liquidate(mp[0], alice, 1, 0, "");
        uint256 principalBefore = _principal(0);
        vm.prank(operator);
        (bool ok,) = address(liq).call(abi.encodeCall(liq.liquidate, (mp[0], alice, 100e18, 0, 100e18 * 40)));
        assertTrue(ok, "the backstop's full seize was blocked by a 1 wei liquidation");
        assertEq(morpho.position(_id(mp[0]), alice).collateral, 0, "collateral left: bad debt not realised");
        assertLt(_principal(0), principalBefore, "the realised loss was not reported in the same call");
    }

    /// L3 / P8: a fully borrowed market accrues interest it cannot harvest; the Safe freezes it; 1,000 comes back. A
    /// stranger's pull must burn that 1,000 of principal, not pay it out as interest first.
    function test_L3_pullTakesPrincipalBeforeInterest() public {
        _fullyBorrowedFor60Days();
        vm.prank(governor);
        lender.lowerCap(0, 0);
        _repay(1_000e18);
        uint256 idle = _idle();
        uint256 before = _principal(0);
        vm.prank(stranger);
        uint256 burned = lender.pull(0);
        assertGe(burned + 1e6, idle, "the idle paid interest out before any principal left the frozen market");
        assertEq(before - _principal(0), burned);
    }

    /// L3: a bare settle by a stranger in front of the pull must not take the idle first either.
    function test_L3_strangerSettleInFrontOfPull() public {
        _fullyBorrowedFor60Days();
        vm.prank(governor);
        lender.lowerCap(0, 0);
        _repay(1_000e18);
        uint256 idle = _idle();
        vm.prank(stranger);
        lender.settle(0);
        vm.prank(stranger);
        uint256 burned = lender.pull(0);
        assertGe(burned + 1e6, idle, "a stranger's settle spent the idle owed to the pull");
    }

    /// L3: the allocator's withdraw under the cap gets the idle as principal too.
    function test_L3_withdrawTakesPrincipalBeforeInterest() public {
        _fullyBorrowedFor60Days();
        _repay(1_000e18);
        uint256 idle = _idle();
        vm.prank(allocator);
        uint256 burned = lender.withdraw(0, 1_000e18);
        assertGe(burned + 1e6, idle < 1_000e18 ? idle : 1_000e18, "withdraw harvested interest before principal");
    }

    /// L3 liveness: interest beyond what exits are owed is still harvested (the Treasury and the reserve still get it).
    function test_L3_interestBeyondTheOwedIdleIsStillHarvested() public {
        _fullyBorrowedFor60Days();
        _repay(20_000e18); // more idle than any exit is owed (cap not lowered: owed 0 on a bare settle)
        uint256 t = usd.balanceOf(treasury);
        vm.prank(stranger);
        lender.settle(0);
        assertGt(usd.balanceOf(treasury), t, "no interest harvested");
    }

    function _fullyBorrowedFor60Days() internal {
        _supply(0, 100_000e18);
        uint256 idle = _idle();
        vm.startPrank(alice);
        morpho.supplyCollateral(mp[0], 5_000e18, alice, "");
        morpho.borrow(mp[0], idle, 0, alice, alice);
        vm.stopPrank();
        assertEq(_idle(), 0);
        _pass(60 days);
        lender.settle(0); // harvests nothing: no idle
        assertEq(_idle(), 0);
    }

    function _repay(uint256 a) internal {
        vm.prank(alice);
        morpho.repay(mp[0], a, 0, alice, "");
    }

    function _idle() internal view returns (uint256) {
        Market memory m = morpho.market(_id(mp[0]));
        return uint256(m.totalSupplyAssets) - m.totalBorrowAssets;
    }
}

contract W7Tok {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// Morpho's seizedAssets-mode arithmetic at a fixed price ($100, LIF 1), with the borrower's collateral readable.
contract W7MorphoLiq {
    mapping(address => uint256) public coll;

    function setColl(address b, uint256 c) external {
        coll[b] = c;
    }

    function position(Id, address b) external view returns (Position memory p) {
        p.collateral = uint128(coll[b]);
    }

    function liquidate(MarketParams memory p, address b, uint256 seized, uint256, bytes memory)
        external
        returns (uint256, uint256)
    {
        coll[b] -= seized;
        uint256 repaid = seized * 100;
        W7Tok(p.loanToken).transferFrom(msg.sender, address(this), repaid);
        W7Tok(p.collateralToken).transfer(msg.sender, seized);
        return (seized, repaid);
    }
}

/// A lender whose settle costs ~300k gas (a real Morpho settle with a harvest and hub calls is of that order).
contract W7HungryLender {
    bool public settledOnce;

    function indexOf(Id) external pure returns (uint256) {
        return 1;
    }

    function settle(uint256) external {
        uint256 x;
        for (uint256 i; i < 1_200; ++i) {
            x = uint256(keccak256(abi.encode(x, i)));
            assembly {
                sstore(add(0x100, mod(i, 8)), x)
            }
        }
        settledOnce = true;
    }
}

/// Dropped specialist lead (wave 7 panel 4 economics, "settle skipped at the estimated gas"): kept as a property test.
contract AuditW7LiquidatorSettleGasTest is Test {
    function test_D_everySuccessfulLiquidationRanTheSettle() public {
        W7Tok usd = new W7Tok();
        W7Tok stk = new W7Tok();
        W7MorphoLiq m = new W7MorphoLiq();
        address op = address(0xB0B);
        address borrower = address(0xCAFE);
        uint256 firstOk;
        bool settledAtFirstOk;
        for (uint256 g = 100_000; g <= 1_500_000; g += 5_000) {
            W7HungryLender lender = new W7HungryLender();
            StockLiquidator liq = new StockLiquidator(
                IMorpho(address(m)), IMorphoLender(address(lender)), IERC20(address(usd)), op, address(1), address(2)
            );
            usd.mint(address(liq), 1_000e18);
            stk.mint(address(m), 1e18);
            m.setColl(borrower, 1e18);
            MarketParams memory p;
            p.loanToken = address(usd);
            p.collateralToken = address(stk);
            vm.prank(op);
            (bool ok,) = address(liq).call{gas: g}(abi.encodeCall(liq.liquidate, (p, borrower, 1e18, 0, 100e18)));
            if (ok) {
                firstOk = g;
                settledAtFirstOk = lender.settledOnce();
                break;
            }
        }
        assertGt(firstOk, 0, "never succeeded");
        emit log_named_uint("lowest gas that succeeds", firstOk);
        assertTrue(settledAtFirstOk, "liquidation succeeded at the lowest gas with the lender's settle skipped");
    }

    /// A settle that reverts by itself (not starved) never blocks the liquidation.
    function test_D_aRevertingSettleIsOnlyTried() public {
        W7Tok usd = new W7Tok();
        W7Tok stk = new W7Tok();
        W7MorphoLiq m = new W7MorphoLiq();
        address op = address(0xB0B);
        RevertingLender lender = new RevertingLender();
        StockLiquidator liq = new StockLiquidator(
            IMorpho(address(m)), IMorphoLender(address(lender)), IERC20(address(usd)), op, address(1), address(2)
        );
        usd.mint(address(liq), 1_000e18);
        stk.mint(address(m), 1e18);
        m.setColl(address(0xCAFE), 1e18);
        MarketParams memory p;
        p.loanToken = address(usd);
        p.collateralToken = address(stk);
        vm.prank(op);
        (uint256 seized,) = liq.liquidate(p, address(0xCAFE), 1e18, 0, 100e18);
        assertEq(seized, 1e18);
    }
}

contract RevertingLender {
    function indexOf(Id) external pure returns (uint256) {
        return 1;
    }

    function settle(uint256) external pure {
        revert("no");
    }
}
