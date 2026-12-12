// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {Gov} from "../utils/Gov.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

contract W7FTok is ERC20 {
    constructor() ERC20("T", "T") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function burn(address from, uint256 a) external {
        _burn(from, a);
    }

    function convertToAssets(uint256 s) external pure returns (uint256) {
        return s;
    }
}

contract W7FHub {
    W7FTok public tok = new W7FTok();

    function token() external view returns (address) {
        return address(tok);
    }

    function mint(address to, uint256 a) external returns (bool) {
        tok.mint(to, a);
        return true;
    }

    function burn(uint256 a) external returns (bool) {
        tok.burn(msg.sender, a);
        return true;
    }

    function reportLoss(uint256 a) external pure returns (uint256) {
        return a;
    }

    function payReserve(uint256) external {}

    function room(address) external pure returns (uint256) {
        return type(uint128).max;
    }

    function reserveShare(address) external pure returns (uint256) {
        return 0;
    }
}

/// WAVE 7, panel 3 (fixed loans), judge job 4d56c477-4266-4883-bf12-a7783bc8b0c8. The test contract is the
/// governor (the Safe); a "signed Safe transaction" is a call from it that anyone may trigger.
/// L2  P6: the FL file lands whatever a stranger tries in front of it (a stranger cannot land a matured change).
/// L3  P3: a borrower can bind the numbers she read: an apply + the Safe's signed affirm executed in front never give her a
///     term, grace or sale curve she was not quoted (open and extend).
/// L4  C12: an extension is refused only for a set of numbers that refuses it (the last affirmed, or those in force), never
///     for a mix of their fields.
contract AuditW7JudgeFixedTest is Test {
    W7FHub hub;
    W7FTok usd;
    W7FTok coll;
    FixedLoans f;
    address borrower = address(0xB0B);
    address stranger = address(0x5712);
    uint256 constant MAX = type(uint256).max;

    function _limits(uint96 minDebt) internal pure returns (FixedLoans.Limits memory) {
        return FixedLoans.Limits(1_000_000e18, 10_000_000e18, minDebt, 7 days);
    }

    function _terms(uint32 term, uint32 grace) internal pure returns (FixedLoans.Terms memory) {
        return FixedLoans.Terms(term, grace, 100, 3, 15_000, 6 hours, 1 days, 5_000);
    }

    function setUp() public {
        vm.warp(1_800_000_000);
        hub = new W7FHub();
        usd = hub.tok();
        coll = new W7FTok();
        f = new FixedLoans(IMinterHub(address(hub)), IERC20(address(coll)), address(0x7EA5), Gov.tl(address(this)), 1e18, _terms(14 days, 1 days), _limits(50e18));
        skip(1 days);
        coll.mint(borrower, 1_000e18);
        vm.startPrank(borrower);
        coll.approve(address(f), type(uint256).max);
        usd.approve(address(f), type(uint256).max);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- L2

    /// The judge's case, converted (the structure pass: `lowerAndAffirm` is removed): built with nothing queued,
    /// then the Safe queues SET_TERMS while the file is being signed; it matures and a stranger TRIES to land it in front of
    /// the file (refused: only the Safe executes). The file [lowerLendPrice, affirm(h)] lands whole, on the numbers read.
    function test_L2_flFileLandsWhateverAStrangerTriesInFront() public {
        f.affirm(f.configHash());
        uint128 p = 0.8e18;
        bytes32 h = keccak256(abi.encode(p, f.terms(), f.limits())); // the FL file, built now
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(2), _terms(60 days, 1 days))); // queued while it is being signed
        skip(48 hours);
        Gov.strangerCannotExec(address(f), 2);
        f.lowerLendPrice(p);
        f.affirm(h);
        assertEq(f.lendPrice(), p, "the lower landed");
        assertEq(f.affirmedAt(), block.timestamp, "the affirm of the numbers read landed");
        assertEq(f.terms().term, 14 days, "terms nobody executed");
        // the one-call form is gone
        (bool ok,) = address(f).call(abi.encodeWithSignature("lowerAndAffirm(uint128,bytes32)", p, h));
        assertFalse(ok);
    }

    // ---------------------------------------------------------------- L3

    /// The judge's case: 14-day term quoted; a stranger applies SET_TERMS (1 day, grace 12 h) and executes the Safe's signed
    /// affirm of it in front of her open. Bound to what she read, her open is refused (ConfigChanged), never a 1-day loan.
    function test_L3_openBoundToWhatSheReadIsRefusedAfterAnApplyAndSignedAffirmInFront() public {
        f.affirm(f.configHash());
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(2), _terms(1 days, 12 hours)));
        skip(48 hours);
        bytes32 read = f.configHash(); // she reads the 14-day terms and quotes
        (, , uint256 out) = f.quote(100e18);
        Gov.execNotBy(stranger, address(f), 2);
        bytes32 after_ = keccak256(abi.encode(f.lendPrice(), f.terms(), f.limits()));
        f.affirm(after_); // the Safe's signed affirm, executed by the stranger
        vm.prank(borrower);
        (bool ok, bytes memory err) = address(f).call(abi.encodeWithSignature("open(uint256,uint256,bytes32)", 100e18, out, read));
        assertFalse(ok, "a loan on terms she was not quoted");
        assertEq(bytes4(err), FixedLoans.ConfigChanged.selector, "refused for the bound numbers");
        // with the numbers she reads now, it opens
        bytes32 now_ = f.configHash();
        vm.prank(borrower);
        (ok,) = address(f).call(abi.encodeWithSignature("open(uint256,uint256,bytes32)", 100e18, 0, now_));
        assertTrue(ok, "the bound open with the numbers in force");
    }

    /// L3 for extend: the numbers an extension uses (`extendHash`) change with a signed affirm executed in front.
    function test_L3_extendBoundToWhatSheReadIsRefusedAfterASignedAffirmInFront() public {
        f.affirm(f.configHash());
        vm.prank(borrower);
        uint256 id = f.open(100e18, 0);
        skip(5 days);
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(2), _terms(1 days, 12 hours)));
        skip(7 days); // 2 days before expiry: inside her window (and inside the Timelock's 7 days past the ETA)
        (bool okR, bytes memory h0) = address(f).staticcall(abi.encodeWithSignature("extendHash()"));
        bytes32 read = okR ? abi.decode(h0, (bytes32)) : bytes32(0);
        Gov.execNotBy(stranger, address(f), 2);
        f.affirm(f.configHash()); // the signed affirm of the 1-day term, executed in front
        vm.prank(borrower);
        (bool ok, bytes memory err) = address(f).call(abi.encodeWithSignature("extend(uint256,uint256,bytes32)", id, MAX, read));
        assertFalse(ok, "extended on terms she was not quoted");
        assertEq(bytes4(err), FixedLoans.ConfigChanged.selector, "refused for the bound numbers");
    }

    // ---------------------------------------------------------------- L4

    /// The judge's proof (MixedSet.t.sol): under the affirmed set (lend 0.8, min 50: pay down to 80) and under the set in
    /// force after two matured applies (lend 1.0, min 90: no pay-down, 100) the extension passes; the mix refused it.
    function test_L4_appliesInFrontDoNotRefuseWhatBothSetsAllow() public {
        f.affirm(f.configHash());
        vm.prank(borrower);
        uint256 id = f.open(100e18, 0);
        f.lowerLendPrice(0.8e18);
        f.affirm(f.configHash());
        skip(7 days);
        f.affirm(f.configHash());
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(1), uint128(1e18)));
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(3), _limits(90e18)));
        skip(5 days);
        Gov.execNotBy(stranger, address(f), 1);
        Gov.execNotBy(stranger, address(f), 3);
        vm.prank(borrower);
        try f.extend(id, MAX) returns (uint256) {}
        catch (bytes memory err) {
            assertEq(bytes4(err), FixedLoans.TooSmall.selector, "refused for another reason");
            assertTrue(false, "two applies in front closed an extension that both sets allow: TooSmall");
        }
        assertEq(f.loan(id).extensions, 1);
        assertLe(f.loan(id).minDebt, f.loan(id).debt, "a minimum above the loan's own debt");
    }

    /// L4, the other side: the last affirmed set refuses on its own (paid down to its price, under its minimum) while the
    /// set in force (a lowered minimum, applied after that affirm) would allow it: still refused (the extension rule).
    function test_L4_theAffirmedSetStillRefuses() public {
        f.affirm(f.configHash());
        vm.prank(borrower);
        uint256 id = f.open(60e18, 0); // expiry in 14 days
        f.lowerLendPrice(0.5e18);
        skip(9 days);
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(3), _limits(10e18))); // matures at day 11
        skip(1 days);
        f.affirm(f.configHash()); // day 10: affirmed lend 0.5, minimum 50 (paid down to 30 < 50)
        skip(1 days + 1);
        Gov.execNotBy(stranger, address(f), 3); // in force: minimum 10 (30 >= 10)
        skip(1 days); // inside her window, the affirm still live
        vm.prank(borrower);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        f.extend(id, MAX);
    }

    /// L4, the other side: the set in force refuses on its own (a raised minimum applied, no pay-down) while the last
    /// affirmed set would allow it: still refused (as at `open`, W5).
    function test_L4_theSetInForceStillRefuses() public {
        f.affirm(f.configHash());
        vm.prank(borrower);
        uint256 id = f.open(80e18, 0); // expiry in 14 days; affirmed minimum 50
        skip(9 days);
        Gov.tlOf(address(f)).queue(address(f), abi.encode(uint8(3), _limits(90e18))); // matures at day 11
        skip(1 days);
        f.affirm(f.configHash()); // day 10: affirmed lend 1.0, minimum 50 (80 >= 50)
        skip(1 days + 1);
        Gov.execNotBy(stranger, address(f), 3); // in force: minimum 90 (80 < 90)
        skip(1 days);
        vm.prank(borrower);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        f.extend(id, MAX);
    }

    /// L4, the other side: a set that refuses the extension on its own still refuses it (the affirmed minimum, no apply).
    function test_L4_aSetThatRefusesStillRefuses() public {
        f.affirm(f.configHash());
        vm.prank(borrower);
        uint256 id = f.open(60e18, 0);
        f.lowerLendPrice(0.5e18);
        skip(12 days);
        f.affirm(f.configHash()); // affirmed and in force alike: lend 0.5, minimum 50: paid down to 30 < 50 under both
        vm.prank(borrower);
        vm.expectRevert(FixedLoans.TooSmall.selector);
        f.extend(id, MAX);
    }
}
