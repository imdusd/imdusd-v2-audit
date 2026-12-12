// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {SettlementCommon} from "../../../../src/common/SettlementCommon.sol";
import {LedgerCommon} from "../../../../src/common/LedgerCommon.sol";
import {ParametersRulesCommon} from "../../../../src/common/ParametersRulesCommon.sol";
import {ParametersCommon} from "../../../../src/common/ParametersCommon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {System} from "../../utils/System.sol";
import {MockERC20, MockFeed} from "../../utils/Mocks.sol";
import {ParametersBase} from "../../../../src/house/ParametersBase.sol";
import {ParametersRules} from "../../../../src/house/ParametersRules.sol";
import {Governed} from "../../../../src/Governed.sol";
import {LedgerBase} from "../../../../src/house/LedgerBase.sol";
import {LedgerSettlement} from "../../../../src/house/LedgerSettlement.sol";
import {IFeed} from "../../../../src/interfaces/IFeed.sol";
import {Adjust} from "../../../../src/house/interfaces/IPositions.sol";
import {Gov} from "../../../utils/Gov.sol";

/// @notice A collateral token with a sender hook (ERC777 tokensToSend-style): calls the sender before moving funds.
contract HookToken is ERC20 {
    constructor() ERC20("HOOK", "HOOK") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function transferFrom(address from, address to, uint256 a) public override returns (bool) {
        if (from.code.length != 0) IHookReceiver(from).tokensToSend();
        return super.transferFrom(from, to, a);
    }
}

interface IHookReceiver {
    function tokensToSend() external;
}

interface ILedgerLike {
    function addFor(uint256 id, uint256 amount, bool viaAsset) external;
}

interface ILiquidatorLike {
    function liquidate(uint256 id) external returns (uint256, uint256, uint256);
}

/// @notice As Griefer, but liquidates the victim inside the hook: the victim's debt comes back after the liquidation paid it.
contract LiqGriefer is IHookReceiver {
    ILedgerLike ledger;
    ILiquidatorLike liq;
    uint256 victim;
    bool armed;

    constructor(ILedgerLike l, ILiquidatorLike q, IERC20 hook) {
        (ledger, liq) = (l, q);
        hook.approve(address(l), type(uint256).max);
    }

    function attack(uint256 v) external {
        victim = v;
        armed = true;
        ledger.addFor(v, 1, false);
    }

    function tokensToSend() external {
        if (!armed) return;
        armed = false;
        liq.liquidate(victim);
    }

    function liquidateAgain(uint256 v) external {
        liq.liquidate(v);
    }
}

contract PanelSplitsRegressionTest is System {
    bytes32 constant ETH = "ETH";
    bytes32 constant HK = "HOOK";
    bytes32 constant HK2 = "HOOK2"; // same, not redeemable
    HookToken hook2;
    MockERC20 weth;
    HookToken hook;
    MockFeed ethFeed;
    MockFeed hookFeed;
    address victim = makeAddr("victim");
    address whale = makeAddr("whale");

    function setUp() public {
        vm.warp(1_800_000_000);
        weth = new MockERC20("WETH", 18);
        hook = new HookToken();
        ethFeed = new MockFeed(2000e18);
        hookFeed = new MockFeed(1e18);
        _deploySystem(IERC20(address(new MockERC20("v1", 18))));
        _addIlk(ETH, address(weth), ethFeed, ethFeed, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 100_000_000e18));
        _addIlk(HK, address(hook), hookFeed, hookFeed, IFeed(address(0)), address(0), address(0), true, _risk(1.4e18, 100_000_000e18));
        hook2 = new HookToken();
        _addIlk(HK2, address(hook2), hookFeed, hookFeed, IFeed(address(0)), address(0), address(0), false, _risk(1.4e18, 100_000_000e18));
        params.seal();
    }

    // ------------------------------------------------------------ wiring of the two modules

    function test_settlementImmutablesEqualLedgers() public view {
        LedgerSettlement s = LedgerSettlement(ledger.settlement());
        assertEq(s.ledger(), address(ledger));
        assertEq(address(s.token()), address(ledger.token()));
        assertEq(address(s.params()), address(ledger.params()));
        assertEq(address(s.pricer()), address(ledger.pricer()));
        assertEq(s.treasury(), ledger.treasury());
        assertEq(s.wirer(), ledger.wirer());
        assertEq(address(s.pulse()), address(ledger.pulse()));
        assertEq(address(s.sorted()), address(ledger.sorted()));
        assertEq(address(s.nft()), address(ledger.nft()));
        assertEq(address(ledger.sorted()).code.length > 0, true);
    }

    function test_rulesImmutables() public view {
        ParametersRules r = params.rules();
        assertEq(r.governor(), params.governor());
        assertEq(r.wirer(), address(1)); // never read on a delegated path (grep: wirer only in Parameters' genesis setters)
    }

    function test_directCallsRevert() public {
        LedgerSettlement s = LedgerSettlement(ledger.settlement());
        vm.expectRevert(SettlementCommon.DirectCall.selector);
        s.lift(1);
        vm.expectRevert(SettlementCommon.DirectCall.selector);
        s.liquidatePosition(1, 1, address(this), address(this), false);
        vm.expectRevert(SettlementCommon.DirectCall.selector);
        s.writeOff(1);
        ParametersRules r = params.rules();
        vm.expectRevert(ParametersRulesCommon.NotDelegated.selector);
        r.validateKind(abi.encode(uint8(14), uint256(1)));
        vm.expectRevert(ParametersRulesCommon.NotDelegated.selector);
        r.applyKind(abi.encode(uint8(14), uint256(1)));
    }

    /// The governor can drive the module's OWN inherited propose/apply (on the module's storage): nothing reaches Parameters.
    function test_rulesOwnGovernanceIsIsolated() public {
        ParametersRules r = params.rules();
        vm.prank(governor);
        Gov.tlOf(address(r)).queue(address(r), abi.encode(uint8(20), uint64(777))); // SET_MAX_LULL (kinds 14 and 19 are refused in the house since an internal review / wave 6)
        vm.warp(block.timestamp + 48 hours);
        Gov.exec(address(r), 20);
        assertEq(r.maxLull(), 777);
        assertTrue(params.maxLull() != 777);
        assertEq(Gov.kinds(address(params)), 0);
    }

    function test_revertBubblesAndReturnData() public {
        vm.expectRevert(LedgerCommon.UnknownPosition.selector);
        ledger.lift(1); // HOUSE: the module's lift bubbles its error (there is no redeemPosition)
        vm.expectRevert(LedgerCommon.Unauthorized.selector);
        ledger.liquidatePosition(1, 1, address(this), address(this), false);
        vm.expectRevert(LedgerCommon.UnknownPosition.selector);
        ledger.writeOff(1);
        // value is refused by the Ledger's non-payable dispatcher
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(ledger).call{value: 1}(abi.encodeCall(ledger.writeOff, (1)));
        assertFalse(ok);
        // Parameters: a validate failure bubbles the module's error unchanged
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.OutOfBounds.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(20), uint64(type(uint64).max))); // SET_MAX_LULL above MAX
        vm.prank(governor);
        vm.expectRevert(ParametersCommon.UnknownKind.selector);
        Gov.tlOf(address(params)).queue(address(params), abi.encode(uint8(99)));
    }

    /// Same hole through the Liquidator (on a NON-redeemable type: on a redeemable one `_relist` reverts NotListed): after the hooked liquidation the victim's full debt is written back (at rate 0) on a
    /// position with almost no collateral; liquidating it again books the PHANTOM debt as bad debt, which trips the
    /// unbacked brake (1% of supply) and stops all new borrowing on every type.
    function test_S1_reentrantLiquidationReverts() public {
        address other = makeAddr("other");
        hook2.mint(victim, 1_000_000e18);
        hook2.mint(other, 1_000_000e18);
        vm.prank(victim);
        hook2.approve(address(ledger), type(uint256).max);
        vm.prank(other);
        hook2.approve(address(ledger), type(uint256).max);
        _open(victim, HK2, 150_000e18, 100_000e18, 0.02e18);
        _open(other, HK2, 1_000_000e18, 150_000e18, 0.1e18);
        _open(whale, ETH, 1_000e18, 500_000e18, 0.05e18);
        LiqGriefer g = new LiqGriefer(ILedgerLike(address(ledger)), ILiquidatorLike(address(liquidator)), IERC20(address(hook2)));
        hook2.mint(address(g), 1);
        vm.prank(whale);
        usd.transfer(address(g), 200_000e18);
        // the victim falls under mat (1.4): 150k units at $0.9 = 135k < 140k
        hookFeed.set(0.9e18);
        ethFeed.set(2000e18);
        uint256 id = _id(HK2, victim);
        uint256 debtBefore = ledger.debtOf(id);

        vm.expectRevert(); // fixed: the re-entry hits the Ledger lock
        g.attack(id);
        return;
        uint256 debtAfter = ledger.debtOf(id);
        uint256 collAfter = ledger.position(id).collateral;
        emit log_named_decimal_uint("victim debt before    ", debtBefore, 18);
        emit log_named_decimal_uint("victim debt after liq ", debtAfter, 18);
        emit log_named_decimal_uint("victim coll after liq ", collAfter, 18);
        emit log_named_uint("victim rate after     ", ledger.position(id).rate);
        assertEq(debtAfter, debtBefore, "debt written back after the liquidation repaid it");

        g.liquidateAgain(id);
        emit log_named_decimal_uint("totalBadDebt          ", ledger.totalBadDebt(), 18);
        emit log_named_decimal_uint("unbacked              ", ledger.unbacked(), 18);
        assertGt(ledger.totalBadDebt(), 70_000e18);
        // the brake now refuses any new debt, on any type
        uint256 wid = _id(ETH, whale);
        vm.prank(whale);
        vm.expectPartialRevert(LedgerCommon.Braked.selector);
        ledger.adjust(wid, Adjust(0, 1_000e18, 0, 0, 0, false, type(uint256).max, address(0)));
    }

    function _id(bytes32 ilk, address u) internal view returns (uint256) {
        return ledger.positionId(u, ilk, 0);
    }

    function _open(address u, bytes32 ilk, uint256 coll, uint256 debt, uint64 rate) internal {
        if (ilk == ETH) {
            weth.mint(u, 1_000_000e18);
            vm.prank(u);
            weth.approve(address(ledger), type(uint256).max);
        }
        (uint256 p, uint256 n) = sorted.findInsertPosition(ilk, rate);
        vm.prank(u);
        ledger.open(ilk, 0, Adjust(int256(coll), int256(debt), rate, p, n, false, type(uint256).max, address(0)));
    }
}
