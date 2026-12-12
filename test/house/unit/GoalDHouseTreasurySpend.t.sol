// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

// Goal audit CBS-1, the house twin: the Safe's timelocked imdUSD payout, applied by anyone, is refused while the house
// Ledger has bad debt booked (FAILS before the fix: it paid out the cover). Other assets (the sleeve's in-kind first loss the Safe
// sells) are not held to it.
import {TreasuryCommon} from "src/common/TreasuryCommon.sol";
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Treasury, ICoverable} from "src/house/Treasury.sol";
import {Gov} from "../../utils/Gov.sol";

contract HTTok is ERC20 {
    constructor(string memory n) ERC20(n, n) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
}

contract HTLedger {
    uint256 public totalBadDebt;
    function book(uint256 b) external { totalBadDebt = b; }
}

contract GoalDHouseTreasurySpendTest is Test {
    HTTok usd;
    HTLedger ledger;
    Treasury t;
    address gov = address(0x5AFE);

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new HTTok("imdUSD");
        ledger = new HTLedger();
        t = new Treasury(Gov.tl(gov), IERC20(address(usd)), address(this));
        t.wire(ICoverable(address(ledger)));
    }

    function testFuzz_CBS1_housePayoutRefusedWhileBadDebtBooked(uint96 bal, uint96 amt, uint96 bad) public {
        bal = uint96(bound(bal, 1, type(uint96).max));
        amt = uint96(bound(amt, 1, bal));
        usd.mint(address(t), bal);
        vm.prank(gov);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(address(usd), gov, uint256(amt)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        ledger.book(bad);
        vm.prank(gov); // goal-2 TGE-1: an imdUSD payout is governor-applied
        if (bad != 0) {
            vm.expectRevert(TreasuryCommon.BadDebtOutstanding.selector);
            Gov.exec(address(t));
        } else {
            Gov.exec(address(t));
            assertEq(usd.balanceOf(gov), amt);
        }
    }

    function test_CBS1_otherAssetsUnaffected() public {
        HTTok simd = new HTTok("sIMD");
        simd.mint(address(t), 10e18);
        ledger.book(1e18);
        vm.prank(gov);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(address(simd), gov, uint256(10e18)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(t));
        assertEq(simd.balanceOf(gov), 10e18);
    }
}
