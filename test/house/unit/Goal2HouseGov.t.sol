// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ParametersCommon} from "../../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {HouseRig} from "../utils/HouseRig.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {PositionNFT} from "../../../src/PositionNFT.sol";
import {Governed} from "../../../src/Governed.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {Adjust} from "../../../src/house/interfaces/IPositions.sol";
import {Gov} from "../../utils/Gov.sol";
import {Timelock} from "../../../src/gov/Timelock.sol";

/// Goal audit 2 fixes, house half: XRR-1, LRH-1 (+ its siblings), M1, TGE-1 on the real house.
/// Every regression here was run on the code before the fix and FAILS there.
contract Goal2HouseGovTest is HouseRig {
    PositionNFT nft;
    address signer;
    uint256 signerKey;

    function setUp() public {
        _setUpHouse();
        nft = ledger.nft();
        (signer, signerKey) = makeAddrAndKey("signer");
        weth.mint(signer, 1_000_000e18);
        vm.prank(signer);
        weth.approve(address(ledger), type(uint256).max);
    }

    // ================================================================== XRR-1
    // PROPERTY (GLP-7 for the house): new house debt is never issued below the rate floor in force, whoever applied the floor
    // raise and whenever. SIBLING ROUTES issuing debt: Ledger._adjust borrow (adjust by the owner or a BORROW operator,
    // borrowFor by signature, open/openFor: a reopen checks the floor), setRate (refuses under the floor), the cooldown premium
    // and upfront fee (interest on a borrow, at the rate the borrow sets). Untouched positions keep their rate (`lift` moves
    // them).

    function _raiseFloor(uint64 floor) internal {
        ParametersBase.Risk memory nr = params.storedRisk(ETH);
        nr.rateFloor = floor;
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(1), ETH, nr));
        _skip(48 hours);
        Gov.execNotBy(stranger, address(params), 1);
    }

    function _borrowSig(uint256 id, uint256 amount, address to, uint256 deadline) internal view returns (bytes memory) {
        bytes32 h = keccak256(
            abi.encode(nft.BORROW_TYPEHASH(), signer, id, amount, to, type(uint256).max, nft.nonces(signer), deadline, nft.epochOf(id))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, MessageHashUtils.toTypedDataHash(nft.DOMAIN_SEPARATOR(), h));
        return abi.encodePacked(r, s, v);
    }

    /// XRR-1 regression (the verifier's test).
    function test_XRR1_houseBorrowUnderARaisedFloorMovesToIt() public {
        uint256 id = _open(alice, ETH, 500e18, 10_000e18, 0.01e18);
        _raiseFloor(0.2e18);
        _adjust(alice, id, 0, int256(400_000e18));
        assertGe(ledger.position(id).rate, 0.2e18, "XRR-1: new house debt issued below the floor in force");
    }

    function testFuzz_XRR1_noDebtIssuedBelowTheFloor(uint64 rate0, uint64 floor, uint256 amount, bool sig, uint256 late) public {
        uint64 f0 = params.storedRisk(ETH).rateFloor;
        rate0 = uint64(bound(rate0, f0, 0.3e18));
        floor = uint64(bound(floor, f0, 0.3e18));
        amount = bound(amount, 1e18, 100_000e18);
        uint256 id = _open(signer, ETH, 500e18, 10_000e18, rate0);
        _raiseFloor(floor);
        _skip(bound(late, 0, 30 days));
        assertEq(ledger.position(id).rate, rate0, "an untouched position keeps its rate (lift moves it)");
        if (sig) {
            uint256 deadline = vm.getBlockTimestamp() + 1 days;
            bytes memory s = _borrowSig(id, amount, signer, deadline);
            vm.prank(stranger);
            nft.borrowFor(id, amount, signer, type(uint256).max, deadline, s);
        } else {
            _adjust(signer, id, 0, int256(amount));
        }
        uint64 r = ledger.position(id).rate;
        assertGe(r, floor, "new debt below the floor in force");
        assertEq(r, rate0 > floor ? rate0 : floor, "moved exactly to the floor, never above it");
    }

    // ================================================================== LRH-1
    // PROPERTY (P4, liq-record-house): interest is split (edge sleeve / Treasury) by the edge flag and premium in force when it
    // accrued, whoever applies a change and in whatever order against an accrue. SIBLING ROUTES writing what the split reads
    // (`edgeIlk`, `edgePremium`, `edgeBackstop`): ADD_SLEEVE_ILK apply (anyone: accrues the type first, fixed here),
    // setGenesisEdgeIlk (pre-seal: accrues first, fixed here; Goal2HousePreSealTest), SET_EDGE_PREMIUM apply (accrues all,
    // since goal audit), lowerEdgePremium (the Safe, instant: accrues the edge types first, fixed here), setGenesisBackstops
    // (once, before any edge type exists). disableSleeveIlk changes no split (edgeIlk stays; stated M14-2).

    function _edgeBookedFor(bool accrueFirst, uint8 route) internal returns (uint256) {
        uint256 e0 = ledger.bookedEdge();
        if (accrueFirst) {
            ledger.accrue(ETH);
            ledger.accrue(SIMD);
        }
        if (route == 0) {
            Gov.execNotBy(stranger, address(params), 26); // ADD_SLEEVE_ILK(ETH, edge)
        } else if (route == 1) {
            vm.prank(governor);
            params.lowerEdgePremium(0.05e18);
        } else {
            Gov.execNotBy(stranger, address(params), 23); // SET_EDGE_PREMIUM 0.4
        }
        ledger.accrue(ETH);
        ledger.accrue(SIMD);
        return ledger.bookedEdge() - e0;
    }

    function testFuzz_LRH1_splitIsOrderIndependent(uint8 route, uint256 idle, uint256 debt) public {
        route = route % 3;
        debt = bound(debt, 100_000e18, 10_000_000e18);
        _open(alice, ETH, 10_000e18, debt, 0.1e18);
        _open(bob, SIMD, 4_000_000e18, debt / 2, 0.1e18);
        ledger.accrue(ETH);
        ledger.accrue(SIMD);
        if (route == 0) {
            vm.prank(governor);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(26), ETH, true, uint128(50_000_000e18), type(uint128).max, uint128(0)));
        } else if (route == 2) {
            vm.prank(governor);
            Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(23), uint64(0.4e18)));
        }
        _skip(48 hours + bound(idle, 0, 7 days)); // nobody touched the types: their interest is not booked yet
        uint256 snap = vm.snapshotState();
        uint256 accrueFirst = _edgeBookedFor(true, route);
        vm.revertToState(snap);
        uint256 actFirst = _edgeBookedFor(false, route);
        assertEq(actFirst, accrueFirst, "P4: interest accrued before the change is split as it accrued");
    }

    // ================================================================== M1 (house)
    // Same PROPERTY and routes as the core (Goal2CoreGov): lowerCap vs SET_CAP (fixed), lowerLine vs SET_RISK, lowerEdgePremium
    // vs SET_EDGE_PREMIUM, lowerDepthLine / lowerDepthK / postLowerDepth vs SET_RISK / SET_DEPTH_K / SET_DEPTH (no relative
    // guard: a figure at or above the standing one is a no-op), disableSleeveIlk vs ADD_SLEEVE_ILK (cancels).

    /// Converted (the structure pass): a stranger cannot land the matured raise, so the Safe's repeated halt meets the
    /// cap it read and lands (the pre-raise record that made it land AFTER a stranger's apply is removed).
    function test_M1_house_strangerCannotRaiseInFront_haltHolds() public {
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, uint256(2000e18)));
        _skip(48 hours);
        Gov.strangerCannotExec(address(params), 21);
        Gov.clear(address(params));
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        assertEq(params.cap(ETH), 1e18, "P1: the halt holds");
        vm.prank(alice);
        vm.expectRevert();
        ledger.open(ETH, 1, Adjust(int256(1e18), int256(1_000e18), 0.08e18, 0, 0, false, type(uint256).max, address(0)));
    }

    function testFuzz_M1_house_lowersLandWhateverAStrangerTried(uint256 low, uint256 raise, uint256 figure, uint64 prem, bool strangerTries)
        public
    {
        low = bound(low, 1e12, 1000e18);
        raise = bound(raise, low + 1, 2000e18);
        figure = bound(figure, low / 100 + 1, 10_000e18);
        prem = uint64(bound(prem, 0, 0.5e18));
        vm.prank(governor);
        params.lowerCap(ETH, low);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, raise));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(23), uint64(0.5e18)));
        _skip(48 hours);
        uint256 premBefore = params.edgePremium();
        if (strangerTries) {
            Gov.strangerCannotExec(address(params), 21);
            Gov.strangerCannotExec(address(params), 23);
        }
        Gov.clear(address(params)); // the Safe's batch: [timelock.cancelAll(params), lowerCap, lowerEdgePremium]
        vm.startPrank(governor);
        params.lowerCap(ETH, figure);
        params.lowerEdgePremium(prem);
        vm.stopPrank();
        assertEq(params.cap(ETH), figure < low ? figure : low, "cap = min(the Safe's figure, the cap standing)");
        assertEq(params.edgePremium(), prem < premBefore ? prem : premBefore);
        (, uint256 e21) = Gov.pendingOf(address(params), 21);
        (, uint256 e23) = Gov.pendingOf(address(params), 23);
        assertEq(e21 + e23, 0, "nothing left queued");
    }

    // ================================================================== lowerCap's unit guard (house; the structure pass)
    // Same PROPERTY as the core (Goal2CoreGov): lowerCap lands iff its figure is non-zero and at least 1/100 of the cap
    // STANDING. REPLACES the house FR2-1 tests (the pre-raise record is removed): DELETED
    // test_FR21_house_guardReadsTheCapBeforeTheLastRaise, test_FR21_house_newRaiseProposedClearsTheRecord,
    // testFuzz_FR21_house_guardReadsTheCapTheSafeCouldSee.

    function _houseRaiseApplied(uint256 to) internal {
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, to));
        _skip(48 hours);
        Gov.execNotBy(stranger, address(params), 21);
    }

    function test_G2_house_guardReadsTheCapStanding() public {
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        _houseRaiseApplied(2e18);
        _skip(30 days);
        _houseRaiseApplied(4e18);
        vm.startPrank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        params.lowerCap(ETH, 0.03e18); // under 1/100 of the 4e18 standing (it landed under the removed pre-raise record: 2e18)
        params.lowerCap(ETH, 0.04e18);
        assertEq(params.cap(ETH), 0.04e18);
        vm.stopPrank();
    }

    function testFuzz_G2_house_guardReadsOnlyTheCapStanding(uint256 seed) public {
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 act = r % 6;
            r >>= 8;
            uint256 cur = params.cap(ETH);
            (, uint256 eta) = Gov.pendingOf(address(params), 21);
            uint256 t = vm.getBlockTimestamp();
            if (act == 0) {
                if (eta != 0) continue;
                vm.prank(governor);
                Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(21), ETH, cur + 1 + r % cur));
            } else if (act == 1) {
                _skip(r % 20 days);
            } else if (act == 2) {
                if (eta == 0 || t < eta || t > eta + 7 days) continue;
                Gov.execNotBy(stranger, address(params), 21);
            } else if (act == 3 || act == 4) {
                uint256 k = r % 4;
                uint256 f = k == 0 ? cur / 100 : k == 1 ? (cur / 100 == 0 ? 0 : cur / 100 - 1) : 1 + (r >> 8) % (2 * cur);
                bool expect = f != 0 && f >= cur / 100;
                vm.prank(governor);
                try params.lowerCap(ETH, f) {
                    assertTrue(expect, "landed under 1/100 of the cap standing");
                    assertEq(params.cap(ETH), f < cur ? f : cur);
                    if (params.cap(ETH) == 0) return;
                } catch (bytes memory e) {
                    assertFalse(expect, "refused a lower at or over 1/100 of the cap standing");
                    assertEq(bytes4(e), ParametersCommon.OutOfBounds.selector);
                    assertEq(params.cap(ETH), cur);
                }
            } else {
                vm.prank(governor);
                Gov.cancel(address(params), 21);
            }
        }
    }

    // ================================================================== FR2-D2 (house)
    // Same PROPERTY as the core (Goal2CoreGov FR2-D2): ADD_ILK refuses a yield source that does not answer highRate().

    function test_D2_house_addIlkRefusesAYieldSourceWithoutHighRate() public {
        ParametersBase.Config memory c = params.config(ETH);
        ParametersBase.Risk memory r = params.risk(ETH);
        c.yieldRate = address(weth);
        bytes memory noHigh = abi.encode(params.ADD_ILK(), bytes32("ETH-Y"), c, r);
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        Gov.tlOf(address(params)).queue(address(params), noHigh);
        c.yieldRate = address(new D2HouseHighRate());
        bytes memory ok = abi.encode(params.ADD_ILK(), bytes32("ETH-Y"), c, r);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), ok);
    }

    // ================================================================== TGE-1 (house Treasury)

    function testFuzz_TGE1_house_onlyTheGovernorAppliesAnImdUSDPayout(uint8 actorSeed, uint96 amount) public {
        amount = uint96(bound(amount, 1, 1_000e18));
        deal(address(usd), address(treasury), 1_000e18);
        vm.prank(governor);
        Gov.tlOf(address(treasury)).queue(address(treasury), abi.encode(address(usd), governor, uint256(amount)));
        _skip(48 hours);
        address actor = actorSeed % 2 == 0 ? governor : stranger;
        vm.prank(actor);
        (bool ok,) = address(Gov.tlOf(address(treasury))).call(abi.encodeCall(Timelock.execute, (Gov.idOf(address(treasury)))));
        assertEq(ok, actor == governor, "imdUSD leaves only as the governor applies it");
        assertEq(usd.balanceOf(address(treasury)), ok ? 1_000e18 - uint256(amount) : 1_000e18);
    }

    function test_TGE1_house_otherAssetsAlsoNeedTheSafe() public {
        weth.mint(address(treasury), 10e18);
        vm.prank(governor);
        Gov.tlOf(address(treasury)).queue(address(treasury), abi.encode(address(weth), governor, uint256(10e18)));
        _skip(48 hours);
        Gov.execNotBy(stranger, address(treasury));
        assertEq(weth.balanceOf(governor), 10e18);
    }
}

/// Before the seal: LRC-1 (the house setGenesisTarget) and LRH-1's genesis sibling (setGenesisEdgeIlk), on a house that is
/// wired but not sealed (anyone may open a position then: `Ledger.open` has no seal gate).
contract Goal2HousePreSealTest is System {
    bytes32 constant ETH = "ETH";
    MockERC20 weth;
    MockFeed feed;
    address user = makeAddr("user");

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        feed = new MockFeed(2000e18);
        feed.setMaxAge(3650 days);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk(ETH, address(weth), feed, feed, IFeed(address(0)), address(0), address(0), false, _risk(1.4e18, 100_000_000e18));
        params.setGenesisTarget(ETH, 0.2e18);
        weth.mint(user, 1_000e18);
        vm.prank(user);
        weth.approve(address(ledger), type(uint256).max);
    }

    function _open(uint256 debt) internal returns (uint256 id) {
        vm.prank(user);
        id = ledger.open(ETH, 0, Adjust(int256(500e18), int256(debt), 0.1e18, 0, 0, false, type(uint256).max, address(0)));
    }

    /// LRC-1 (house): the in-place genesis rewrite is refused once the type has debt; the bound record is unchanged.
    function testFuzz_LRC1_house_genesisTargetOnlyWithNoDebt(uint64 b, bool open) public {
        b = uint64(bound(b, 0, params.MAX_TARGET_BUFFER()));
        uint256 id;
        if (open) id = _open(100_000e18);
        if (open) {
            vm.expectRevert(ParametersCommon.BadConfig.selector);
            params.setGenesisTarget(ETH, b);
            assertEq(params.boundRisk(ETH, ledger.position(id).version).buffer, 0.2e18, "bound record unchanged");
        } else {
            params.setGenesisTarget(ETH, b);
            assertEq(params.boundRisk(ETH, 0).buffer, b);
        }
    }

    /// LRH-1 genesis sibling: setGenesisEdgeIlk settles the type's interest first, so pre-flag interest is the Treasury's.
    function test_LRH1_genesisEdgeIlkSettlesFirst() public {
        MockERC20 s = new MockERC20("sIMD", 18);
        address edge = address(new EdgeStub());
        params.setGenesisBackstops(address(0), edge, 0.2e18);
        _open(500_000e18);
        ledger.accrue(ETH);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 e0 = ledger.bookedEdge();
        uint256 snap = vm.snapshotState();
        ledger.accrue(ETH);
        params.setGenesisEdgeIlk(ETH);
        ledger.accrue(ETH);
        uint256 accrueFirst = ledger.bookedEdge() - e0;
        vm.revertToState(snap);
        params.setGenesisEdgeIlk(ETH);
        ledger.accrue(ETH);
        assertEq(ledger.bookedEdge() - e0, accrueFirst, "P4: interest before the flag is the Treasury's");
        s;
    }
}

/// An edge sleeve that only takes the calls the Ledger makes on it in these tests.
contract EdgeStub {
    function sync() external {}

    function noteOwed() external {}

    function edgeCapacity(bytes32, uint256) external pure returns (uint256) {
        return type(uint256).max;
    }
}

contract Goal2DepthMock {
    address public params;
    uint256 public depth = 15_600e18;

    constructor(address p) {
        params = p;
    }

    function addSampler(address) external {}
}

/// LRH-3: postLowerDepth is bounded like every other writer of the posted depth (SET_DEPTH and setGenesisDepthRule refuse
/// past uint128 since GPA-1). PROPERTY (P5 / C7): every route that writes `depthCap` keeps it within uint128.
contract Goal2PostLowerDepthTest is System {
    function setUp() public {
        vm.warp(1_800_000_000);
        MockFeed f = new MockFeed(5e18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        _addIlk("SIMD", address(new MockERC20("sIMD", 18)), f, f, IFeed(address(0)), address(0), address(0), true, _risk(1.7e18, 1_000_000e18));
        params.setGenesisDepthRule("SIMD", 1e18, 0, 3_000e18, 0.2e18); // no posted ceiling: the measured depth alone
        params.setGenesisImdDepth(address(new Goal2DepthMock(address(params))), new address[](0));
        params.seal();
    }

    function testFuzz_LRH3_postedDepthStaysWithinUint128(uint256 depth) public {
        depth = bound(depth, 1, type(uint256).max);
        vm.prank(governor);
        (bool ok,) = address(params).call(abi.encodeCall(params.postLowerDepth, (depth)));
        assertEq(ok, depth <= type(uint128).max, "refused exactly past uint128");
        assertLe(params.depthCap(), type(uint128).max, "GPA-1 / C7: every writer of the posted depth is bounded");
    }
}

/// A yield source that answers highRate() (FR2-D2 tests).
contract D2HouseHighRate {
    function highRate() external pure returns (uint256) {
        return 0;
    }
}
