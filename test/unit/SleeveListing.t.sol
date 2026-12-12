// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {BackstopCommon} from "../../src/common/BackstopCommon.sol";
import {ParametersCommon} from "../../src/common/ParametersCommon.sol";
import {PricerOracleCommon} from "../../src/common/PricerOracleCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {System} from "../utils/System.sol";
import {MockERC20, MockFeed} from "../utils/Mocks.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Governed} from "../../src/Governed.sol";
import {Backstop} from "../../src/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "../../src/backstop/IBackstop.sol";
import {PricerOracle} from "../../src/backstop/PricerOracle.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";
import {LedgerBase} from "../../src/LedgerBase.sol";
import {Join} from "../../src/Join.sol";
import {Adjust} from "../../src/interfaces/IPositions.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice A type listed after launch can still get a standing bid. PricerOracle maps NEW tokens only, and after
/// its seal only through Parameters' timelocked ADD_SLEEVE_ILK; uncovering is instant by the governor.
contract SleeveListingTest is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant WBTC = "WBTC"; // registered at genesis, NOT covered at genesis
    bytes32 constant SIMD = "SIMD";
    bytes32 constant LATE = "LATE"; // a type covered later

    MockERC20 weth;
    MockERC20 wbtc;
    MockERC20 simd;
    MockERC20 late;
    PricerOracle oracle;
    Backstop blue;

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        simd = new MockERC20("sIMD", 18);
        late = new MockERC20("LATE", 18);
        _deploySystem(IERC20(address(new MockERC20("imdUSDv1", 18))));
        MockFeed f = new MockFeed(2000e18);
        _addIlk(ETH, address(weth), f, f, address(0), address(0), true, _risk(1.4e18, 1_000_000e18));
        _addIlk(WBTC, address(wbtc), f, f, address(0), address(0), true, _risk(1.5e18, 1_000_000e18));
        ParametersBase.Risk memory ir = _risk(1.7e18, 1_000_000e18);
        ir.chop = 0.2e18;
        _addIlk(SIMD, address(simd), f, f, address(0), address(0), true, ir);
        _addIlk(LATE, address(late), f, f, address(0), address(0), true, ir);

        oracle = new PricerOracle(pricer, address(params));
        oracle.setIlk(address(weth), ETH);
        oracle.setIlk(address(simd), SIMD);
        oracle.seal();
        blue = new Backstop(IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), "blue", "bB");
        blue.wire(address(liquidator), address(params));
        blue.addIlk(ETH, address(weth));
        blue.addIlk(SIMD, address(simd));
        blue.seal();
        params.setGenesisBackstops(address(blue));
        params.seal();
    }

    function _list(bytes32 ilk) internal {
        bytes memory p = abi.encode(params.ADD_SLEEVE_ILK(), ilk);
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), p);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(params), params.ADD_SLEEVE_ILK());
    }

    function test_oracleMapsNewTokensOnlyAndOnlyThroughParametersAfterSeal() public {
        vm.expectRevert(PricerOracleCommon.Unauthorized.selector);
        oracle.setIlk(address(wbtc), WBTC); // the deployer has no power after the seal
        vm.prank(address(params));
        oracle.setIlk(address(wbtc), WBTC);
        assertEq(oracle.ilkOf(address(wbtc)), WBTC);
        vm.prank(address(params));
        vm.expectRevert(PricerOracleCommon.Exists.selector);
        oracle.setIlk(address(wbtc), LATE); // never repointed
        vm.prank(address(params));
        vm.expectRevert(PricerOracleCommon.Exists.selector);
        oracle.setIlk(address(weth), WBTC);
    }

    function test_addSleeveIlkCoversALaterType() public {
        (address listed,,) = blue.ilks(WBTC);
        assertEq(listed, address(0), "not covered at genesis");
        _list(WBTC);
        (address t,, bool on) = blue.ilks(WBTC);
        assertTrue(t == address(wbtc) && on, "listed in blue");
        assertEq(oracle.ilkOf(address(wbtc)), WBTC, "oracle maps the token");
        assertGt(blue.bidRoom(WBTC) + 1, 0);
    }

    function test_addSleeveIlkValidation() public {
        uint8 k = params.ADD_SLEEVE_ILK(); // read first: an expectRevert must hit propose itself
        vm.startPrank(governor);
        vm.expectRevert(ParametersCommon.UnknownIlk.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, bytes32("NOPE")));
        vm.expectRevert(ParametersCommon.BadConfig.selector); // ETH is already in blue
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, ETH));
        vm.expectRevert(ParametersCommon.BadConfig.selector); // SIMD too: a live listing is never listed twice
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, SIMD));
        vm.stopPrank();
    }

    /// Audit wave 1: a NEW type in a sleeve already listing MAX_ILKS would revert at apply (TooManyTokens) after holding the
    /// slot 48 h; propose refuses it.
    function test_auditW1_addSleeveIlkRefusesAFullSleeve() public {
        // ParametersRules writes Backstop's limits out as constants (code size): they must stay equal.
        assertEq(blue.MAX_TOKENS(), 10, "ParametersRules.SLEEVE_MAX_TOKENS");
        assertEq(blue.MAX_ILKS(), 12, "ParametersRules.SLEEVE_MAX_ILKS");
        uint8 k = params.ADD_SLEEVE_ILK();
        assertEq(blue.ilkCount(), 2);
        vm.mockCall(address(blue), abi.encodeWithSelector(BackstopCommon.ilkCount.selector), abi.encode(blue.MAX_ILKS()));
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, WBTC));
    }

    function test_disableSleeveIlkIsInstantAndGovernorOnly() public {
        vm.expectRevert(Governed.NotGovernor.selector);
        params.disableSleeveIlk(ETH);
        vm.prank(governor);
        params.disableSleeveIlk(ETH);
        (,, bool on) = blue.ilks(ETH);
        assertFalse(on, "no standing bid on ETH");
        assertEq(blue.bidRoom(ETH), 0);
    }

    /// Disabling a type used to be final (no re-listing). The same timelocked ADD_SLEEVE_ILK now lists it
    /// again.
    function test_disabledSleeveIlkCanBeRelisted() public {
        vm.prank(governor);
        params.disableSleeveIlk(SIMD);
        assertEq(blue.bidRoom(SIMD), 0, "disabled: no room");
        _list(SIMD);
        (address t,, bool on) = blue.ilks(SIMD);
        assertTrue(t == address(simd) && on, "re-listed");
        assertEq(blue.ilkList(1), SIMD);
        vm.expectRevert();
        blue.ilkList(2); // not listed twice
        uint8 k = params.ADD_SLEEVE_ILK();
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.BadConfig.selector); // live again: not re-listable
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, SIMD));
    }

    // ---------------------------------------------------------------- listing checked at propose

    /// (a) The blue sleeve holds at most MAX_TOKENS tokens (mainnet lists six of ten at genesis). A listing of a NEW token
    /// in a full sleeve used to pass propose and revert TooManyTokens at apply, holding the slot; now it is refused at
    /// propose. A type whose token the sleeve already holds still lists.
    function test_panelG3_fullSleeveRefusedAtPropose() public {
        for (uint256 i = blue.tokenCount(); i < blue.MAX_TOKENS(); ++i) {
            MockERC20 t = new MockERC20("FILL", 18);
            vm.prank(address(params));
            blue.addIlk(bytes32(uint256(0x100 + i)), address(t));
        }
        assertEq(blue.tokenCount(), blue.MAX_TOKENS(), "blue is full");
        uint8 k = params.ADD_SLEEVE_ILK();
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, WBTC));
    }


    // ---------------------------------------------------------------- re-check: a reverting feed and the instant cap

    /// The recheck's PoC turned round. The emergency lever must work exactly when a feed misbehaves. Unreadable, the 1/100
    /// floor does not apply (no live low to compare with).
    function test_RD_lowerCapOnRevertingFeed() public {
        ParametersBase.Config memory c = params.config(ETH);
        vm.mockCallRevert(address(c.median), abi.encodeWithSelector(IFeed.latestValue.selector), "feed down");
        vm.prank(governor);
        params.lowerCap(ETH, 1e18); // far under 1/100 of the last price
        assertEq(params.cap(ETH), 1e18);
    }

    function test_RD_lowerCapOnFeedWhoseStaleReadReverts() public {
        ParametersBase.Config memory c = params.config(ETH);
        vm.mockCallRevert(address(c.median), abi.encodeWithSelector(IFeed.isStale.selector), "feed down");
        vm.prank(governor);
        params.lowerCap(ETH, 1e18);
        assertEq(params.cap(ETH), 1e18);
    }

    /// Only the spot leg down: the median still reads, so the unit-error floor still applies.
    function test_RD_lowerCapSpotDownKeepsTheFloor() public {
        MockFeed spot = new MockFeed(2000e18);
        bytes32 two = "TWOLEGS";
        _addTwoLegType(two, spot);
        (uint256 m,) = params.config(two).median.latestValue();
        vm.mockCallRevert(address(spot), abi.encodeWithSelector(IFeed.latestValue.selector), "spot down");
        // goal audit GIA-1: the unit guard reads no price, so a leg down (or a spike) never refuses the Safe's cap; with no cap
        // standing any non-zero figure lands, and a later lower is held to 1/100 of the one standing
        vm.prank(governor);
        params.lowerCap(two, m / 100 - 1);
        assertEq(params.cap(two), m / 100 - 1);
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        params.lowerCap(two, (m / 100 - 1) / 100 - 1);
    }

    function _addTwoLegType(bytes32 ilk, MockFeed spot) private {
        MockERC20 t = new MockERC20("TWO", 18);
        bytes memory add = abi.encode(
            params.ADD_ILK(),
            ilk,
            _twoLegConfig(t, spot),
            _risk(1.5e18, 1_000_000e18)
        );
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), add);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(params), params.ADD_ILK());
        spot.set(2000e18);
        MockFeed(address(params.config(ilk).median)).set(2000e18);
    }

    function _twoLegConfig(MockERC20 t, MockFeed spot) private returns (ParametersBase.Config memory) {
        Join j = new Join(address(t), address(this));
        j.wire(address(ledger));
        return ParametersBase.Config({
            token: address(t),
            join: address(j),
            median: IFeed(address(new MockFeed(2000e18))),
            spot: IFeed(address(spot)),
            yieldRate: address(0),
            pegAggregator: address(0),
            redeemable: true
        });
    }

    /// SET_CAP past 2x needs a readable low; with the feed down a raise stays within 2x, and validates rather than reverts.
    function test_RD_setCapOnRevertingFeed() public {
        vm.prank(governor);
        params.lowerCap(ETH, 1_000e18);
        ParametersBase.Config memory c = params.config(ETH);
        vm.mockCallRevert(address(c.median), abi.encodeWithSelector(IFeed.latestValue.selector), "feed down");
        uint8 k = params.SET_CAP();
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, ETH, uint256(2_001e18)));
        vm.prank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, ETH, uint256(2_000e18)));
    }

    /// Second re-check: the instant disable cancels a pending re-list of that type, or anyone's applyPending turns the bid on.
    function test_R2_disableCancelsPendingRelist() public {
        uint8 k = params.ADD_SLEEVE_ILK();
        vm.startPrank(governor);
        Gov.clear(address(params));
        params.disableSleeveIlk(SIMD);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, SIMD));
        Gov.clear(address(params));
        params.disableSleeveIlk(SIMD); // the incident
        vm.stopPrank();
        (, uint256 eta) = Gov.pendingOf(address(params), k);
        assertEq(eta, 0, "cancelled");
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.expectRevert(Timelock.NothingPending.selector);
        Gov.exec(address(params), k);
    }

    function test_R2_disableLeavesAnotherTypesListing() public {
        uint8 k = params.ADD_SLEEVE_ILK();
        vm.startPrank(governor);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(k, WBTC));
        params.disableSleeveIlk(ETH);
        vm.stopPrank();
        (, uint256 eta) = Gov.pendingOf(address(params), k);
        assertGt(eta, 0, "another type's listing stays");
    }

}
