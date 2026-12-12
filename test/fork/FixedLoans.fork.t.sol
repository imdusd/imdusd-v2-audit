// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {IERC4626Min} from "../../src/interfaces/IERC4626Min.sol";
import {TestSpoke} from "../utils/HubKit.sol";
import {EthConfig} from "../../script/DeployConfig.sol";
import {Gov} from "../utils/Gov.sol";

contract Code {}

interface IStakedImd is IERC4626Min, IERC20 {
    function decimals() external view returns (uint8);
    function owner() external view returns (address);
    function paused() external view returns (bool);
}

/// @notice Fixed loans against the REAL sIMD and IMD on mainnet: shares minted in the same block, a dust sender
/// stamping the hold on the spoke in every block, the receivers' one-block unwrap delay, rounding, a vault donation. The launch
/// config's own settings; imdUSD and the hub are deployed here.
contract FixedLoansForkTest is Test {
    IStakedImd simd = IStakedImd(EthConfig.SIMD);
    IERC20 imd;
    ImdUSD usd;
    MinterHub hub;
    TestSpoke faucet;
    FixedLoans fl;
    address governor = makeAddr("safe");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address duster = makeAddr("duster");
    uint256 constant MAX = type(uint256).max;
    // in the held block StakedIMD's maxRedeem is 0, so Solady's `redeem` refuses with this before `SameBlockRedeem` is reached
    bytes4 constant HELD = bytes4(keccak256("RedeemMoreThanMax()"));

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC_URL"));
        imd = IERC20(simd.asset());
        usd = new ImdUSD(address(this), 0, address(0));
        hub = new MinterHub(usd, Gov.tl(governor), treasury, 2_000_000e18, 100_000e18, 100_000e18, 3);
        usd.wire(address(new Code()), address(hub), address(new Code()));
        fl = new FixedLoans(
            IMinterHub(address(hub)), IERC20(address(simd)), treasury, Gov.tl(governor), EthConfig.get().fixedLoans.lendPrice,
            EthConfig.get().fixedLoans.terms, EthConfig.get().fixedLoans.limits
        );
        faucet = new TestSpoke(hub);
        MinterHub.NewSpoke[] memory list = new MinterHub.NewSpoke[](2);
        list[0] = MinterHub.NewSpoke(address(faucet), 1_000_000e18, false, 0);
        list[1] = MinterHub.NewSpoke(address(fl), EthConfig.get().launch.fixedCap, true, EthConfig.get().launch.fixedReserveBps);
        vm.prank(governor);
        Gov.tlOf(address(hub)).queue(address(hub), abi.encode(uint8(0x10), list));
        _pass(48 hours);
        Gov.exec(address(hub), 0x10);
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        address[3] memory who = [alice, bob, duster];
        for (uint256 i; i < 3; ++i) {
            deal(address(imd), who[i], 10_000e18);
            faucet.mint(who[i], 50_000e18);
            vm.startPrank(who[i]);
            imd.approve(address(simd), MAX);
            simd.approve(address(fl), MAX);
            usd.approve(address(fl), MAX);
            vm.stopPrank();
        }
    }

    function _pass(uint256 dt) internal {
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12 + 1);
    }

    /// @dev The dust sender stamps the spoke's hold in THIS block (a fresh share, 1 raw unit of it).
    function _stamp() internal {
        vm.startPrank(duster);
        simd.deposit(1e15, duster);
        simd.transfer(address(fl), 1);
        vm.stopPrank();
        // the stamp is real: the spoke could not redeem now
        vm.prank(address(fl));
        (bool ok,) = address(simd).call(abi.encodeCall(simd.redeem, (1, address(fl), address(fl))));
        assertFalse(ok, "the hold stands on the spoke");
    }

    function _heldNow(address who, uint256 shares) internal {
        vm.prank(who);
        vm.expectRevert(HELD);
        simd.redeem(shares, who, who);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 b0 = imd.balanceOf(who);
        vm.prank(who);
        simd.redeem(shares, who, who);
        assertGt(imd.balanceOf(who), b0, "one block later it unwraps");
    }

    function test_fork_factsTheSpokeRelies() public view {
        assertEq(simd.decimals(), 24);
        assertEq(simd.owner(), address(0), "renounced: pause and rescue are dead");
        assertFalse(simd.paused());
        assertEq(address(imd), simd.asset());
    }

    function test_fork_lifecycleUnderAStampInEveryBlock() public {
        vm.startPrank(alice);
        uint256 s = simd.deposit(600e18, alice); // minted in this block ...
        uint256 g0 = gasleft();
        uint256 id = fl.open(s, 0); // ... and pledged in it
        emit log_named_uint("gas open", g0 - gasleft());
        vm.stopPrank();
        FixedLoans.Loan memory l = fl.loan(id);
        assertLe(uint256(l.debt) * 1e18, simd.convertToAssets(s) * fl.lendPrice());
        assertApproxEqAbs(l.debt, 420e18, 10, "600 IMD at 0.70");
        assertEq(l.debt, hub.usedOf(1));

        _pass(1 days);
        vm.startPrank(alice);
        uint256 id2 = fl.open(simd.deposit(400e18, alice), 0);
        vm.stopPrank();

        // partial and full repayment, the spoke stamped in the same block; the borrower's unwrap waits one block, no more
        _pass(12);
        _stamp();
        vm.prank(alice); // wave-6 swarm J1: a partial repayment is the borrower's
        g0 = gasleft();
        fl.repay(id, 100e18);
        emit log_named_uint("gas repay (part)", g0 - gasleft());
        vm.prank(alice);
        g0 = gasleft();
        vm.expectRevert(FixedLoans.ExtendTooEarly.selector);
        fl.extend(id, MAX);
        _pass(fl.loan(id).expiry - fl.extendWindow() - vm.getBlockTimestamp());
        {
            bytes32 h_ = fl.configHash();
            vm.prank(governor);
            fl.affirm(h_);
        }
        vm.prank(alice);
        g0 = gasleft();
        fl.extend(id, MAX);
        emit log_named_uint("gas extend", g0 - gasleft());
        _stamp();
        vm.prank(bob);
        g0 = gasleft();
        fl.repay(id, MAX);
        emit log_named_uint("gas repay (full)", g0 - gasleft());
        uint256 back = simd.balanceOf(alice);
        assertEq(back, s);
        _heldNow(alice, back);

        // forfeit and sell the other, stamped in every block
        vm.warp(uint256(fl.loan(id2).expiry) + fl.loan(id2).grace + 1);
        vm.roll(vm.getBlockNumber() + 100_000);
        _stamp();
        g0 = gasleft();
        fl.forfeit(id2);
        emit log_named_uint("gas forfeit", g0 - gasleft());
        _pass(12 hours);
        _stamp();
        uint256 lot = fl.loan(id2).lotShares;
        uint256 lotDebt = fl.loan(id2).lotDebt;
        vm.prank(bob);
        g0 = gasleft();
        (, uint256 paid) = fl.take(id2, lot / 4, MAX);
        emit log_named_uint("gas take (part)", g0 - gasleft());
        assertApproxEqRel(paid, lotDebt / 2, 1e12, "a quarter of the lot at 2x its debt");
        _heldNow(bob, lot / 4);
        _stamp();
        uint256 a0 = simd.balanceOf(alice);
        vm.prank(bob);
        g0 = gasleft();
        (uint256 got, uint256 paid2) = fl.take(id2, MAX, MAX);
        emit log_named_uint("gas take (pays the debt off, rest to the borrower)", g0 - gasleft());
        assertEq(paid + paid2, lotDebt, "P8: the lot brought exactly its debt");
        uint256 back2 = simd.balanceOf(alice) - a0;
        assertEq(got + back2, lot - lot / 4);
        assertApproxEqRel(back2, lot / 2, 1e12, "half the lot back to the borrower, in the take");
        _heldNow(alice, back2); // the borrower's shares came with the spoke's stamp: one block, as for a buyer (P10)
        assertEq(fl.loan(id2).state, 3);
        assertEq(hub.usedOf(1), 0);
        assertEq(usd.balanceOf(address(fl)), 0);
    }

    function test_fork_unsoldLotClosesUnderAStamp() public {
        vm.startPrank(alice);
        uint256 id = fl.open(simd.deposit(600e18, alice), 0);
        vm.stopPrank();
        vm.warp(uint256(fl.loan(id).expiry) + fl.loan(id).grace + 1);
        vm.roll(vm.getBlockNumber() + 100_000);
        fl.forfeit(id);
        _pass(72 hours);
        _stamp();
        uint256 sh = fl.loan(id).shares;
        uint256 debt = fl.loan(id).debt;
        uint256 res = hub.reserve();
        uint256 g0 = gasleft();
        fl.close(id);
        emit log_named_uint("gas close (loss reported)", g0 - gasleft());
        assertEq(simd.balanceOf(treasury), sh);
        // Since reserve-covered loss stays on its row: lossOf = bad + covered stays the whole debt against the row's cap; only
        // the part the reserve could not pay is unbacked.
        (uint256 loss,) = hub.lossOf(address(fl));
        uint256 c = res < debt ? res : debt;
        assertEq(loss, debt, "the whole loss stays counted against the row");
        assertEq(hub.totalCovered(), c, "the reserve-paid part is covered");
        assertEq(hub.unbacked(), debt - c, "only the rest is unbacked");
    }

    /// A donation to the vault between open and repay: the rate rises for everyone, the loan owes the same.
    function test_fork_donationChangesNoDebtAndNoShares() public {
        vm.startPrank(alice);
        uint256 s = simd.deposit(600e18, alice);
        uint256 id = fl.open(s, 0);
        vm.stopPrank();
        uint256 r0 = simd.convertToAssets(1e24);
        uint256 debt = fl.loan(id).debt;
        vm.prank(bob);
        imd.transfer(address(simd), 10_000e18);
        assertGe(simd.convertToAssets(1e24), r0);
        assertEq(fl.loan(id).debt, debt);
        vm.prank(alice);
        assertEq(fl.repay(id, MAX), s);
        assertGe(simd.convertToAssets(s), 600e18 - 10);
    }
}
