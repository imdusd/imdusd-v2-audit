// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {StockLiquidator} from "../../src/morpho/StockLiquidator.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {MockMorpho, MockIrm, MockStockOracle} from "./MockMorpho.sol";
import {Gov} from "./Gov.sol";

/// @notice Every actor of the lender's threat model, one action per call, with L1-L6 checked after each action. A broken
/// property is RECORDED (violations, lastViolation), never reverted, so `fail_on_revert = false` cannot hide it.
contract LenderHandler is Test {
    ImdUSD public usd;
    MinterHub public hub;
    MockMorpho public mm;
    MockIrm public irm;
    MorphoLender public lender;
    StockLiquidator public liq;
    MarketParams[] internal mps;
    MockStockOracle[] internal oracles;
    address public governor;
    address public allocator;
    address public operator;
    address public treasury;
    address public stranger = makeAddr("h stranger");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public outsider = makeAddr("outside liquidator");

    bytes public lastSupplyErr;
    bytes public lastLiqErr;
    bytes public lastLiqErr2;
    uint256 public okLiqNoBad;
    uint256 public liqTries;
    uint256 public violations;
    uint256 public lastKind;
    uint256 public lastIndex;
    string public lastViolation;
    // reach counters
    uint256 public okSupply;
    uint256 public okWithdraw;
    uint256 public okPull;
    uint256 public okSettle;
    uint256 public okLower;
    uint256 public okRaise;
    uint256 public okBadDebt;
    uint256 public okOurLiq;
    uint256 public okBorrow;
    uint256 public reportedLoss;
    uint256 public everMinted; // Σ supplies

    /// principal at the Safe's last lower of each market (I1's max)
    mapping(uint256 => uint256) public atLastLower;

    constructor(
        ImdUSD usd_,
        MinterHub hub_,
        MockMorpho mm_,
        MockIrm irm_,
        MorphoLender lender_,
        StockLiquidator liq_,
        MarketParams[] memory mps_,
        MockStockOracle[] memory oracles_,
        address[4] memory roles // governor, allocator, operator, treasury
    ) {
        (usd, hub, mm, irm, lender, liq) = (usd_, hub_, mm_, irm_, lender_, liq_);
        for (uint256 i; i < mps_.length; ++i) {
            mps.push(mps_[i]);
            oracles.push(oracles_[i]);
        }
        (governor, allocator, operator, treasury) = (roles[0], roles[1], roles[2], roles[3]);
    }

    function n() public view returns (uint256) {
        return mps.length;
    }

    // ------------------------------------------------------------------ the walk

    function act(uint256 seed) external {
        _act(seed, false);
    }

    // An internal review: the campaign's entry. Hashed seeds (forge's dictionary starves most kinds of `act`), and a
    // price move into the band where alice's loan is liquidatable but not under water past the incentive (or under water),
    // followed by an outside liquidation or ours (3 times in 4): the campaign never liquidated without bad debt (0 in 128
    // runs) and our liquidator ran once.
    uint256 internal _nonce;
    uint256 internal _follow;
    uint256 internal _follow2; // tried after _follow
    uint256 internal _followAt; // on this market
    uint256 public okBand;

    function actHashed(uint256 seed) external {
        _act(uint256(keccak256(abi.encode(seed, ++_nonce))), true);
    }

    function _act(uint256 seed, bool gates) internal {
        uint256 kind = seed % 17;
        if (kind == 9 && (seed >> 50) % 4 != 0) kind = 8; // repay less often than borrow
        if (gates && (kind == 10 || (kind == 15 && (seed >> 60) % 2 == 0))) kind = 17;
        uint256 i = (seed >> 8) % mps.length;
        if (gates && _follow != 0) {
            if ((seed >> 70) % 4 != 0) (kind, i) = (_follow, _followAt);
            (_follow, _follow2) = (_follow2, 0);
        }
        uint256 amt = (seed >> 16) % 60_000e18;
        (lastKind, lastIndex) = (kind, i);
        Snap memory s0 = _snap();
        bool lenderCall;
        bool isSupply;
        if (kind == 0) {
            (, uint256 c, uint256 pr) = lender.marketOf(i);
            // half the time inside the room (an honest allocator), half the time anything (a hostile one)
            if (seed % 2 == 0 && c > pr) amt = amt % (c - pr);
            vm.prank(allocator);
            try lender.supply(i, amt + 1) {
                ++okSupply;
                everMinted += amt + 1;
                lenderCall = true; // a refused supply changed nothing: L4 is checked after the lender's own calls only
            } catch (bytes memory e) {
                lastSupplyErr = e;
            }
            isSupply = true;
        } else if (kind == 1) {
            vm.prank(allocator);
            try lender.withdraw(i, amt) {
                ++okWithdraw;
            } catch {
                _bad("L3: withdraw reverted");
            }
            lenderCall = true;
        } else if (kind == 2) {
            (bool idle, bool excess) = _idleAndExcess(i);
            vm.prank(stranger);
            try lender.pull(i) {
                ++okPull;
            } catch {
                if (idle && excess) _bad("I4: pull reverted with idle liquidity and an excess");
                else _bad("pull reverted");
            }
            lenderCall = true;
        } else if (kind == 3) {
            vm.prank(stranger);
            try lender.settle(i) {
                ++okSettle;
            } catch {
                _bad("settle reverted");
            }
            lenderCall = true;
        } else if (kind == 4) {
            (,, uint256 p) = lender.marketOf(i);
            vm.prank(governor);
            try lender.lowerCap(i, uint128(amt)) {
                ++okLower;
                (, uint256 c,) = lender.marketOf(i);
                if (c > amt) _bad("lower left the cap above the value");
                atLastLower[i] = p;
            } catch {
                _bad("P5: lowerCap reverted");
            }
        } else if (kind == 5) {
            // the Safe withdraws a stale proposal (an expired one holds its slot), then proposes a raise
            if ((seed >> 30) % 2 == 0) {
                vm.prank(governor);
                Gov.cancel(address(lender), uint8(0x40 + i));
            }
            vm.prank(governor);
            try Gov.tlOf(address(lender)).queue(address(lender), abi.encode(uint8(0x40 + i), uint128(amt * 4 + 50_000e18))) {} catch {}
        } else if (kind == 6) {
            Gov.asGov(address(lender)); try Gov.tlOf(address(lender)).execute(Gov.idOf(address(lender), uint8(0x40 + i))) {
                ++okRaise;
            } catch {}
        } else if (kind == 7) {
            vm.startPrank(bob);
            if (seed % 2 == 0) {
                try mm.supply(mps[i], amt + 1, 0, bob, "") {} catch {}
            } else {
                try mm.withdraw(mps[i], amt, 0, bob, bob) {} catch {}
            }
            vm.stopPrank();
        } else if (kind == 8) {
            vm.startPrank(alice);
            try mm.supplyCollateral(mps[i], 100e18, alice, "") {} catch {}
            // near the limit for the new collateral at today's price
            uint256 px = oracles[i].px();
            try mm.borrow(mps[i], 100e18 * px / 1e36 * 0.6e18 / 1e18, 0, alice, alice) {
                ++okBorrow;
            } catch {}
            vm.stopPrank();
        } else if (kind == 9) {
            Position memory p = mm.position(_id(i), alice);
            if (p.borrowShares != 0) {
                vm.prank(alice);
                try mm.repay(mps[i], 0, p.borrowShares / 16 + 1, alice, "") {} catch {}
            }
        } else if (kind == 10) {
            // the price moves; on the last market (a hostile oracle approved by mistake) to anything
            uint256 px = i == mps.length - 1 ? (seed >> 40) % 400e36 + 1 : 10e36 + (seed >> 40) % 120e36;
            oracles[i].set(px);
        } else if (kind == 11) {
            // a hostile outside liquidator takes ALL of alice's collateral: bad debt realised in Morpho
            Position memory p = mm.position(_id(i), alice);
            ++liqTries;
            if (p.collateral != 0 && p.borrowShares != 0) {
                vm.prank(outsider);
                try mm.liquidate(mps[i], alice, p.collateral, 0, "") {
                    ++okBadDebt;
                } catch (bytes memory e) {
                    lastLiqErr = e;
                    // not under water past the incentive: repay all instead (no bad debt)
                    vm.prank(outsider);
                    try mm.liquidate(mps[i], alice, 0, p.borrowShares, "") {
                        ++okLiqNoBad;
                    } catch (bytes memory e2) {
                        lastLiqErr2 = e2;
                    }
                }
            }
        } else if (kind == 12) {
            Position memory p = mm.position(_id(i), alice);
            if (p.collateral != 0 && p.borrowShares != 0) {
                vm.prank(operator);
                try liq.liquidate(mps[i], alice, p.collateral, 0, 1_000_000e18) {
                    ++okOurLiq;
                    // obligation (c): our own liquidation reports in its own transaction
                    (,, uint256 pr) = lender.marketOf(i);
                    if (pr > _claim(i)) _bad("L4: our liquidation left principal above the claim");
                } catch {}
            }
        } else if (kind == 17) {
            // alice's loan into (debt x LIF, debt / LLTV) per unit of collateral: liquidatable, the collateral still covers
            Position memory p = mm.position(_id(i), alice);
            Market memory m = mm.market(_id(i));
            if (p.collateral != 0 && p.borrowShares != 0 && m.totalBorrowShares != 0) {
                uint256 debt = uint256(p.borrowShares) * m.totalBorrowAssets / m.totalBorrowShares + 1;
                uint256 lltv = mps[i].lltv;
                uint256 lif = 1e36 / (1e18 - 0.3e18 * (1e18 - lltv) / 1e18);
                if (lif > 1.15e18) lif = 1.15e18;
                uint256 mid = (lif + 1e36 / lltv) / 2;
                // two in five: inside the band (an outsider then liquidates without bad debt); else under water at 80% of
                // debt x LIF (an outsider realises bad debt, or, two in five, our liquidator seizes it all)
                uint256 x = (seed >> 80) % 5;
                oracles[i].set(debt * 1e36 / p.collateral * (x < 2 ? mid : lif * 8 / 10) / 1e18);
                ++okBand;
                (_follow, _followAt) = (x >= 3 ? 12 : 11, i);
            } else {
                (_follow, _follow2, _followAt) = (8, 17, i); // no loan to move yet: alice borrows, then the band move
            }
        } else if (kind == 13) {
            uint256 dt = (seed >> 24) % 30 days;
            vm.warp(vm.getBlockTimestamp() + dt);
            vm.roll(vm.getBlockNumber() + 1);
        } else if (kind == 14) {
            // the hub freezes the lender (rarely: a frozen row never mints again in this walk)
            if ((seed >> 24) % 512 == 0) {
                vm.prank(governor);
                hub.freeze(1);
            }
        } else if (kind == 15) {
            irm.set((seed >> 24) % (uint256(1e18) / 365 days));
            mm.setFee(mps[i], (seed >> 32) % 0.25e18);
        } else {
            // a stranger supplies on the lender's behalf (donation) into an approved market
            vm.prank(bob);
            try mm.supply(mps[i], amt / 100 + 1, 0, address(lender), "") {} catch {}
        }
        _check(s0, lenderCall, isSupply, i);
    }

    // ------------------------------------------------------------------ the checks

    struct Snap {
        uint256 used;
        uint256[8] principal;
        uint256[8] others;
        uint256 treasury;
    }

    function _snap() internal view returns (Snap memory s) {
        (,,,,, uint128 out, uint128 bad,,) = hub.rows(1);
        s.used = uint256(out) + bad;
        for (uint256 i; i < mps.length; ++i) {
            (,, s.principal[i]) = lender.marketOf(i);
        }
        address[6] memory who = [stranger, allocator, governor, operator, outsider, bob];
        for (uint256 k; k < 6; ++k) {
            s.others[k] = usd.balanceOf(who[k]);
        }
        s.treasury = usd.balanceOf(treasury);
    }

    function _check(Snap memory s0, bool lenderCall, bool isSupply, uint256 touched) internal {
        (,,,, uint128 cap1, uint128 out, uint128 bad,,) = hub.rows(1);
        cap1;
        uint256 used = uint256(out) + bad;
        uint256 sum;
        for (uint256 i; i < mps.length; ++i) {
            (, uint256 c, uint256 p) = lender.marketOf(i);
            sum += p;
            // I1 / L1: principal <= max(cap, principal at the last lower)
            uint256 lim = c > atLastLower[i] ? c : atLastLower[i];
            if (p > lim) _bad("I1/L1: principal above max(cap, principal at the last lower)");
            if (!isSupply && p > s0.principal[i]) _bad("L1: principal rose outside a supply");
            if (p < s0.principal[i] && atLastLower[i] > p) atLastLower[i] = p;
        }
        // I3: the hub's outstanding for the lender is Σ principal at all times
        if (out != sum) _bad("I3: hub outstanding != Sum principal");
        // I5 / L6: nothing but a supply raises the hub's used for the lender
        if (!isSupply && used > s0.used) _bad("I5/L6: the hub's used rose outside a supply");
        // L5: used <= everything ever supplied (<= Σ caps at the supplies)
        if (used > everMinted) _bad("L5: more at risk than was ever supplied");
        if (bad > 0) reportedLoss = bad;
        // I6: nothing held, no allowance left
        if (usd.balanceOf(address(lender)) != 0) _bad("I6: the lender holds imdUSD at rest");
        if (usd.allowance(address(lender), address(mm)) != 0 || usd.allowance(address(lender), address(hub)) != 0) {
            _bad("I2: allowance left");
        }
        if (lenderCall) {
            // L4: after a lender call on market m, principal_m <= claim_m
            (,, uint256 p) = lender.marketOf(touched);
            if (p > _claim(touched)) _bad("L4: principal above the claim after a lender call");
            // L2 no leak: nobody but Morpho, the hub and the Treasury gains imdUSD from a lender call
            address[6] memory who = [stranger, allocator, governor, operator, outsider, bob];
            for (uint256 k; k < 6; ++k) {
                if (usd.balanceOf(who[k]) != s0.others[k]) _bad("L2: a lender call moved someone's imdUSD");
            }
            if (usd.balanceOf(treasury) < s0.treasury) _bad("L2: the Treasury lost imdUSD");
        }
        // assets() is exact: Σ claims (all markets accrued now); a balance held is never counted (panel-6 r1 item 6)
        uint256 a;
        for (uint256 i; i < mps.length; ++i) {
            a += lender.claimOf(i);
        }
        if (a != lender.assets()) _bad("assets() != Sum claims");
    }

    function _bad(string memory why) internal {
        ++violations;
        lastViolation = why;
    }

    // ------------------------------------------------------------------ reads

    function _id(uint256 i) internal view returns (Id) {
        return Id.wrap(keccak256(abi.encode(mps[i])));
    }

    function _claim(uint256 i) internal view returns (uint256) {
        Market memory m = mm.market(_id(i));
        uint256 sh = mm.position(_id(i), address(lender)).supplyShares;
        return sh * (uint256(m.totalSupplyAssets) + 1) / (uint256(m.totalSupplyShares) + 1e6);
    }

    function _idleAndExcess(uint256 i) internal view returns (bool idle, bool excess) {
        Market memory m = mm.market(_id(i));
        idle = m.totalSupplyAssets > m.totalBorrowAssets;
        (, uint256 c, uint256 p) = lender.marketOf(i);
        excess = p > c;
    }
}
