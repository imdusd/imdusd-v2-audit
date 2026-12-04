// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LenderBase} from "../utils/LenderBase.sol";
import {LenderHandler} from "../utils/LenderHandler.sol";
import {MarketParams, Position} from "../../src/vendor/morpho/IMorpho.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {MockStockOracle} from "../utils/MockMorpho.sol";
import {ReachGate} from "../utils/ReachGate.sol";

/// @notice Lender invariants (I1-I6) under every actor in any order: allocator and Safe in any governance
/// order, strangers settling / pulling / applying, outside suppliers, a borrower, a hostile outside liquidator creating bad
/// debt, our liquidator, interest and fee changes, time, the hub freezing the lender, donations, and a fourth market whose
/// oracle the attacker sets to anything (a hostile market approved by mistake).
contract LenderInvariantsTest is LenderBase, ReachGate {
    LenderHandler h;

    function setUp() public override {
        super.setUp();
        MockERC20 evilStock = new MockERC20("EVIL", 18);
        MockStockOracle evilOracle = _mockOracle(address(evilStock), address(usd));
        MarketParams memory evil = MarketParams(address(usd), address(evilStock), address(evilOracle), address(irm), LLTV);
        _seed(evil);
        _approve(evil, 20_000e18);
        address[3] memory who = [alice, bob, outsider];
        for (uint256 k; k < 3; ++k) {
            evilStock.mint(who[k], 100_000e18);
            vm.prank(who[k]);
            evilStock.approve(address(morpho), type(uint256).max);
        }
        MarketParams[] memory list = new MarketParams[](N + 1);
        MockStockOracle[] memory os = new MockStockOracle[](N + 1);
        for (uint256 i; i < N; ++i) {
            (list[i], os[i]) = (mp[i], oracle[i]);
        }
        (list[N], os[N]) = (evil, evilOracle);
        h = new LenderHandler(usd, hub, mm, irm, lender, liq, list, os, [governor, allocator, operator, treasury]);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](1);
        sel[0] = LenderHandler.actHashed.selector; // an internal review: hashed seeds + the liquidation band (see LenderHandler)
        targetSelector(FuzzSelector(address(h), sel));
    }

    function invariant_I1toI6_noPropertyBrokenByAnyAction() public view {
        assertEq(h.violations(), 0, h.lastViolation());
    }

    /// the campaign must liquidate without bad debt and by our own liquidator (ReachGate: over the whole campaign, each at
    /// least once); an outsider's bad-debt liquidation is counted and logged only (about 10 in 128 runs: too few to gate).
    function afterInvariant() public {
        string[] memory names = new string[](4);
        uint256[] memory counts = new uint256[](4);
        (names[0], counts[0]) = ("liqNoBadDebt", h.okLiqNoBad());
        (names[1], counts[1]) = ("ourLiquidation", h.okOurLiq());
        (names[2], counts[2]) = ("liqBadDebt", h.okBadDebt());
        (names[3], counts[3]) = ("bandMoves", h.okBand());
        _reach("LENDER", names, counts, 2);
    }

    /// forge-config: default.fuzz.runs = 128
    function testFuzz_I1toI6_everyActorAnyOrder(uint256 seed) public {
        for (uint256 k; k < 64; ++k) {
            h.act(uint256(keccak256(abi.encode(seed, k))));
            if (h.violations() != 0) {
                emit log_named_uint("step", k);
                emit log_named_uint("kind", h.lastKind());
                emit log_named_uint("market", h.lastIndex());
                break;
            }
        }
        assertEq(h.violations(), 0, h.lastViolation());
    }

    /// The walk is not hollow: on fixed seeds every kind of action really happens.
    function test_theWalkReachesEveryAction() public {
        for (uint256 k; k < 1500; ++k) {
            h.act(uint256(keccak256(abi.encode("reach", k))));
        }
        emit log_named_uint("supplies", h.okSupply());
        emit log_named_uint("withdraws", h.okWithdraw());
        emit log_named_uint("pulls", h.okPull());
        emit log_named_uint("settles", h.okSettle());
        emit log_named_uint("bad debt by outsiders", h.okBadDebt());
        emit log_named_uint("our liquidations", h.okOurLiq());
        emit log_named_uint("raises applied", h.okRaise());
        emit log_named_uint("borrows", h.okBorrow());
        emit log_named_bytes("last supply error", h.lastSupplyErr());
        emit log_named_bytes("last liquidation error", h.lastLiqErr());
        emit log_named_bytes("last liquidation error 2", h.lastLiqErr2());
        emit log_named_uint("liq no bad", h.okLiqNoBad());
        emit log_named_uint("liq tries", h.liqTries());
        for (uint256 i; i < N + 1; ++i) {
            (, uint256 c, uint256 p) = lender.marketOf(i);
            emit log_named_uint("cap", c);
            emit log_named_uint("principal", p);
        }
        for (uint256 i; i < N; ++i) {
            Position memory q = morpho.position(_id(mp[i]), alice);
            emit log_named_uint("alice coll", q.collateral);
            emit log_named_uint("alice debt", uint256(q.borrowShares) / 1e6);
            emit log_named_uint("px", oracle[i].px() / 1e36);
        }
        (,,,, uint128 hc, uint128 ho, uint128 hb,,) = hub.rows(1);
        emit log_named_uint("hub cap", hc);
        emit log_named_uint("hub out", ho);
        emit log_named_uint("hub bad", hb);
        assertEq(h.violations(), 0, h.lastViolation());
        assertGt(h.okSupply(), 20, "supplies");
        assertGt(h.okWithdraw(), 20, "withdraws");
        assertGt(h.okPull(), 20, "pulls");
        assertGt(h.okSettle(), 20, "settles");
        assertGt(h.okLower(), 10, "lowers");
        assertGt(h.okRaise(), 0, "raises applied by a stranger");
        assertGt(h.okBorrow(), 10, "borrows");
        assertGt(h.okBadDebt(), 0, "bad debt by an outsider");
        assertGt(h.okOurLiq(), 0, "our liquidations");
        assertGt(h.reportedLoss(), 0, "losses reported");
    }
}
