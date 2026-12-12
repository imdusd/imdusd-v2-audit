// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit CBS-1 regression: the verifier's port; FAILS before the fix (a stranger's apply of the Safe's imdUSD payout
// spent the bad-debt cover), passes after: the payout reverts BadDebtOutstanding while bad debt is booked.
// Verifier port of CBS-1 (the item ran on a pragma-0.8.30 copy): the REAL src/Treasury.sol at ff1c192, Ledger and notes mocked
// exactly as the item's mocks (test/scratch/p/test/Mocks.sol).
import {TreasuryCommon} from "src/common/TreasuryCommon.sol";
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Treasury, ICoverable} from "src/Treasury.sol";
import {Gov} from "../utils/Gov.sol";

contract TreasurySpendTest is Test {
    Tok usd;
    LedgerT ledger;
    Notes notes;
    Treasury t;
    address gov = address(0x5AFE);
    address stranger = address(0xBAD);

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new Tok("imdUSD");
        ledger = new LedgerT(usd);
        notes = new Notes();
        t = new Treasury(Gov.tl(gov), IERC20(address(usd)), address(this));
        t.wire(ICoverable(address(ledger)));
        t.wireNotes(address(notes));
    }
    /// C5 / P2 route missed by the sheet: the timelocked payout (_apply, Treasury.sol:187-193) spends the same imdUSD with
    /// neither guard. A matured payout applied by ANY account after a liquidation booked bad debt spends the cover
    /// (and the notes' face), where retireReserve and payNote would both revert BadDebtOutstanding.
    function testFuzz_C5_payoutSpendsCoverWhileBadDebtBooked(uint96 bal, uint96 bad) public {
        bal = uint96(bound(bal, 2, type(uint96).max));
        bad = uint96(bound(bad, 1, bal));
        usd.mint(address(t), bal);
        notes.set(bal); // all of it is notes' face
        vm.prank(gov);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(address(usd), gov, uint256(bal))); // Safe's routine payout, no bad debt at propose
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        ledger.book(bad); // a liquidation books bad debt (its own-tx cover found nothing or was starved)
        // property: Treasury imdUSD never leaves (other than to cover) while core bad debt is booked (goal-2 TGE-1: an imdUSD
        // payout is the governor's to apply, so the guard is checked as the Safe applies it)
        vm.expectRevert(TreasuryCommon.BadDebtOutstanding.selector);
        Gov.exec(address(t));
    }

    /// CBS-1, the notes leg: with no bad debt the payout lands only while the notes' outstanding face stays (NotesShort past it),
    /// and a payout that leaves it lands; another asset is not held to either rule.
    function testFuzz_CBS1_payoutKeepsTheNotesFace(uint96 bal, uint96 face, uint96 amt) public {
        bal = uint96(bound(bal, 1, type(uint96).max));
        face = uint96(bound(face, 0, bal));
        amt = uint96(bound(amt, 1, bal));
        usd.mint(address(t), bal);
        notes.set(face);
        vm.prank(gov);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(address(usd), gov, uint256(amt)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(gov); // goal-2 TGE-1: governor-applied
        if (uint256(amt) + face > bal) {
            vm.expectRevert(TreasuryCommon.NotesShort.selector);
            Gov.exec(address(t));
        } else {
            Gov.exec(address(t));
            assertGe(usd.balanceOf(address(t)), face, "the notes' face stays");
        }
    }

    function test_CBS1_otherAssetsUnaffected() public {
        Tok other = new Tok("WETH");
        other.mint(address(t), 10e18);
        ledger.book(1e18);
        vm.prank(gov);
        Gov.tlOf(address(t)).queue(address(t), abi.encode(address(other), gov, uint256(10e18)));
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        Gov.exec(address(t));
        assertEq(other.balanceOf(gov), 10e18);
    }
}

contract Tok is ERC20 {
    mapping(address => bool) public blocked;
    constructor(string memory n) ERC20(n, n) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
    function burn(address from, uint256 a) external { _burn(from, a); }
    function setBlocked(address a, bool b) external { blocked[a] = b; }
    function _update(address f, address t, uint256 v) internal override {
        require(!blocked[f] && !blocked[t], "blocked");
        super._update(f, t, v);
    }
}
/// Core Ledger stand-in for the Treasury: cover/retire burn the caller's imdUSD exactly like Ledger.sol:354-369.
contract LedgerT {
    Tok public token;
    uint256 public totalBadDebt;
    uint128 public bad;
    uint256 public reserveBacked;
    constructor(Tok t) { token = t; }
    function book(uint128 b) external { bad += b; totalBadDebt += b; }
    function setReserve(uint256 r) external { reserveBacked = r; }
    function ilkState(bytes32) external view returns (uint128, uint128, uint256, uint64, uint128) { return (0, 0, 0, 0, bad); }
    function cover(bytes32, uint256 amount) external {
        if (amount > bad) amount = bad;
        bad -= uint128(amount); totalBadDebt -= amount; token.burn(msg.sender, amount);
    }
    function retire(uint256 amount) external {
        if (amount > reserveBacked) amount = reserveBacked;
        reserveBacked -= amount; token.burn(msg.sender, amount);
    }
}
contract Notes {
    uint256 public outstanding;
    function set(uint256 o) external { outstanding = o; }
}