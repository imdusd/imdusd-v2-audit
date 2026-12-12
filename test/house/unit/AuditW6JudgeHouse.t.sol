// SPDX-License-Identifier: MIT
// Wave-6 swarm audit, panel 3 (IMD house), judge findings J0 + J1 (job ad4f75ab). The judge's proofs, kept, plus the fixed
// expectations. Both FAIL before the wave-6 fixes.
// J0 PROPERTY (P5, C2): no unprivileged actor makes the edge sleeve's in-kind first loss skip: while a HELD token's type is
// priced but the oracle refuses it (the one-leg-above shape a pushed proof makes), the loss report waits (reverts
// FirstLossOwed; the liquidation still settles, the bad debt stays booked) instead of passing the sleeve's share to the
// Treasury and the hub. A dead feed (unpriced, low 0) is still skipped.
// J1 PROPERTY: after deployment the deployer holds no power over the house Treasury's imdUSD: wireNotes is refused once the
// Ledger is wired (the house has no fee notes).
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {Treasury, ICoverable} from "src/house/Treasury.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ParametersBase} from "src/house/ParametersBase.sol";
import {Parameters} from "src/house/Parameters.sol";
import {Pricer} from "src/house/Pricer.sol";
import {PricerOracle} from "src/house/backstop/PricerOracle.sol";
import {Backstop} from "src/house/backstop/Backstop.sol";
import {ILedgerCover, IBackstopOracle} from "src/house/backstop/IBackstop.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {Gov} from "../../utils/Gov.sol";

contract W6HTok {
    string public name = "t";
    string public symbol = "t";
    uint8 public decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
        totalSupply += a;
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
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// A fresh feed. `isProven` marks the spot leg as the proven pool price (FeedTraits.proven), as sIMD's is.
contract W6HFeed is IFeed {
    uint256 public v;
    bool public immutable isProven;

    constructor(uint256 v_, bool p) {
        v = v_;
        isProven = p;
    }

    function set(uint256 v_) external {
        v = v_;
    }

    function latestValue() external view returns (uint256, uint64) {
        return (v, uint64(block.timestamp));
    }

    function isStale() external pure returns (bool) {
        return false;
    }

    function maxAge() external pure returns (uint256) {
        return 1 days;
    }

    function proven() external view returns (bool) {
        return isProven;
    }
}

/// The Parameters reads Pricer and PricerOracle make (config, storedRisk, cap).
contract W6HParams {
    ParametersBase.Config internal c;
    ParametersBase.Risk internal r;

    constructor(address token, IFeed median, IFeed spot) {
        c.token = token;
        c.join = address(1);
        c.median = median;
        c.spot = spot;
        r.mat = 1.7e18;
        r.skew = 0.05e18;
    }

    function config(bytes32) external view returns (ParametersBase.Config memory) {
        return c;
    }

    function storedRisk(bytes32) external view returns (ParametersBase.Risk memory) {
        return r;
    }

    function cap(bytes32) external pure returns (uint256) {
        return 0;
    }
}

/// The Ledger as the sleeve sees it inside `Ledger.reportLoss` (reporting() true while the cover runs).
contract W6HLedgerStub {
    W6HTok public immutable usd;
    address public treasury = address(0x7EA5);
    uint128 public bad;
    bool public reporting;

    constructor(W6HTok u) {
        usd = u;
    }

    function setLoss(uint128 b, bool rep) external {
        bad = b;
        reporting = rep;
    }

    function collectable() external pure returns (uint256) {
        return type(uint256).max; // wave-7 L5: the in-kind cap, unbounded in this stub
    }

    /// @dev HEFL-1: when the type's bad debt last rose from 0 (an earlier block here: a report that ends a wait).
    function badSince(bytes32) external pure returns (uint256) {
        return 1;
    }

    function ilkState(bytes32) external view returns (uint128, uint128, uint256, uint64, uint128) {
        return (0, 0, 0, 0, bad);
    }

    function cover(bytes32, uint256 amount) external {
        if (amount > bad) amount = bad;
        bad -= uint128(amount);
        usd.transferFrom(msg.sender, address(this), amount);
    }

    function pull(address from, uint256 amount) external {
        usd.transferFrom(from, address(this), amount);
    }
}

/// FINDING: a pool pusher + prover (no key) makes the edge sleeve's in-kind first loss skip sIMD. A proven spot pushed
/// above `median x (1 + skew)` makes PricerOracle report sIMD `ok = false`; Backstop.coverBadDebt then `continue`s past
/// the sIMD it holds, the loss passes to the Treasury / hub reserve / hub, and the sleeve's depositors keep the sIMD.
contract W6HInKindSkipByPushTest is Test {
    bytes32 constant SIMD = "SIMD";
    W6HTok usd;
    W6HTok simd;
    W6HFeed median;
    W6HFeed spot;
    Pricer pricer;
    PricerOracle oracle;
    W6HLedgerStub ledger;
    Backstop sleeve;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new W6HTok();
        simd = new W6HTok();
        median = new W6HFeed(5e18, false);
        spot = new W6HFeed(5e18, true);
        W6HParams p = new W6HParams(address(simd), median, spot);
        pricer = new Pricer(Parameters(address(p)));
        oracle = new PricerOracle(pricer, address(p));
        oracle.setIlk(address(simd), SIMD);
        oracle.seal();
        ledger = new W6HLedgerStub(usd);
        sleeve = new Backstop(
            IERC20(address(usd)), ILedgerCover(address(ledger)), IBackstopOracle(address(oracle)), true, "edge", "eB"
        );
        sleeve.wire(address(this), address(p), address(0)); // this test acts as the Liquidator
        sleeve.addIlk(SIMD, address(simd), 0, type(uint128).max, 0);
        sleeve.seal();

        // The sleeve holds 1,000 imdUSD, vested.
        usd.mint(address(sleeve), 1_000e18);
        sleeve.sync();
        vm.warp(block.timestamp + 7 days);
        // A standing bid spends 999 imdUSD for 250 sIMD (worth 1,250 at 5): the sleeve now holds sIMD, ~no imdUSD.
        this.standingBid();
        assertEq(sleeve.coll(address(simd)), 250e18);
    }

    /// The bid runs in one call (transient storage; isolated top-level calls).
    function standingBid() external {
        sleeve.openBid(SIMD);
        ledger.pull(address(sleeve), 999e18);
        simd.mint(address(sleeve), 250e18);
        sleeve.closeBid(SIMD, 999e18);
    }

    /// Control: unpushed, a 500 imdUSD loss inside the report takes 100 sIMD (500 / 5) in kind to the Treasury.
    function test_control_inKindPaysWhenPriced() public {
        ledger.setLoss(500e18, true);
        sleeve.coverBadDebt(SIMD);
        assertEq(simd.balanceOf(ledger.treasury()), 100e18);
    }

    /// The same loss with the proven spot pushed 10% above the median (skew 5%): the in-kind leg must still pay (or the
    /// report must wait, reverting), never return having skipped the sIMD the sleeve holds.
    function test_pushedProofSkipsTheInKindFirstLoss() public {
        spot.set(5.5e18); // one pushed-up proof, no key
        (,, bool ok) = oracle.priceOf(address(simd));
        assertFalse(ok, "PricerOracle reads sIMD unpriced");
        (bool priced, uint256 low) = _quote();
        assertTrue(priced, "while the Pricer still prices the type: liquidation goes on");
        assertEq(low, 5.5e18);

        ledger.setLoss(500e18, true);
        try sleeve.coverBadDebt(SIMD) {
            assertGt(
                simd.balanceOf(ledger.treasury()),
                0,
                "the in-kind first loss was skipped: the sleeve keeps 250 sIMD while 500 of loss passes to the Treasury/hub"
            );
        } catch (bytes memory e) {
            // fixed: the report waits (reverts) while a held token's type is priced but the oracle refuses it
            assertEq(bytes4(e), Backstop.FirstLossOwed.selector);
        }
        assertEq(sleeve.coll(address(simd)), 250e18, "the sleeve still holds what it owes");
        // A newer proof brings the legs back together: the same report pays in kind.
        spot.set(5e18);
        sleeve.coverBadDebt(SIMD);
        assertEq(simd.balanceOf(ledger.treasury()), 100e18, "paid in kind once the legs agree");
    }

    /// A dead feed (the type unpriced, low 0) no longer skips a held, unretired, non-dust token (goal audit HEFL-2): the report
    /// waits for a price (or for the Safe's RETIRE_SLEEVE_TOKEN), as for a refused one. It used to be skipped.
    function test_deadFeedWaitsUnlessRetired() public {
        median.set(0); // no median: the type is unpriced (low 0)
        ledger.setLoss(500e18, true);
        vm.expectRevert(Backstop.FirstLossOwed.selector);
        sleeve.coverBadDebt(SIMD);
        assertEq(simd.balanceOf(ledger.treasury()), 0);
    }

    function _quote() internal view returns (bool, uint256) {
        Pricer.Quote memory q = pricer.quote(SIMD);
        return (q.priced, q.low);
    }
}
contract W6HPlainToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// What the house Treasury reads on its Ledger: no bad debt booked (the state at rest).
contract W6HLedgerAtRest {
    function totalBadDebt() external pure returns (uint256) { return 0; }
}

/// Any contract the deployer names as "the fee notes".
contract W6HFakeNotes {
    function take(address treasury, address to, uint256 amount) external {
        (bool ok,) = treasury.call(abi.encodeWithSignature("payNote(address,uint256)", to, amount));
        ok;
    }
}

/// The house Treasury AS DEPLOYED by script/house/deploy/StageHouse.sol: `new Treasury(Gov.tl(governor), usd, me)`, then
/// `treasury.wire(ledger)`, and nothing else. The house has no fee notes, so `notes` stays zero and `wireNotes` stays open
/// to the deployer key `me` for the Treasury's whole life.
contract W6HHouseTreasuryWirerTest is Test {
    address governor = makeAddr("safe");
    address deployer = makeAddr("deployer (me)");
    address thief = makeAddr("thief");
    W6HPlainToken usd;
    Treasury treasury;

    function setUp() public {
        usd = new W6HPlainToken();
        treasury = new Treasury(Gov.tl(governor), IERC20(address(usd)), deployer);
        W6HLedgerAtRest ledger = new W6HLedgerAtRest();
        vm.prank(deployer);
        treasury.wire(ICoverable(address(ledger)));
        usd.mint(address(treasury), 10_000e18); // interest collected: the cover P5 names after the sleeve
    }

    /// Property: once deployed, the Treasury's imdUSD leaves only by cover / retire burns and the governor's 48 h payout.
    /// The deployer key holds no power over it.
    function test_deployerKeyCannotMoveHouseTreasuryImdUSD() public {
        // as deployed: the house wires no fee notes (read by low-level calls only, so a fix that removes the hook compiles)
        W6HFakeNotes fake = new W6HFakeNotes();
        vm.prank(deployer);
        (bool wired,) = address(treasury).call(abi.encodeWithSignature("wireNotes(address)", address(fake)));
        emit log_named_string("deployer's wireNotes after deployment", wired ? "accepted" : "refused");
        fake.take(address(treasury), thief, 10_000e18);
        emit log_named_uint("thief imdUSD", usd.balanceOf(thief));
        assertEq(usd.balanceOf(address(treasury)), 10_000e18, "the deployer key drained the house Treasury, no timelock");
    }
}