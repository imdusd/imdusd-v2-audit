// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {IMinterHub} from "../../src/hub/IMinterHub.sol";
import {HookedToken, StubHub} from "../utils/FixedMocks.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice Replay: the real contract against the recorded hourly IMD prices (2026-08-17 .. 11-21), with a borrower who opens only at the worst decile of (lend price / market). Lend price = f x the
/// trailing 30-day low, 2 days old; he walks away when IMD is under it at expiry + grace; the lot's one buyer values IMD at
/// 95% of the hour's close and takes the whole lot as soon as the sale's price is there. Each loan's loss must be what
/// replay_fixture.py computed for the same rule.
contract FixedLoansReplayTest is Test {
    HookedToken usd;
    HookedToken coll;
    StubHub hub;
    uint256 constant MAX = type(uint256).max;
    uint256 constant H = 1 hours;

    function setUp() public {
        usd = new HookedToken("USD");
        coll = new HookedToken("COLL");
        hub = new StubHub(usd);
        coll.mint(address(this), 1e40);
        usd.mint(address(this), 1e40);
    }

    function _json() internal view returns (string memory) {
        return vm.readFile("test/fixtures/fixed-loans/replay.json");
    }

    function test_replay_f04_noLoss() public {
        assertEq(_run(0), 0);
    }

    function test_replay_f05_noLoss() public {
        assertEq(_run(1), 0);
    }

    function test_replay_f06_adverse() public {
        assertApproxEqAbs(_run(2), 21_200, 400, "2.1% of the amount lent (one-price table: 1.6%)");
    }

    function test_replay_f07_adverse() public {
        assertApproxEqAbs(_run(3), 79_100, 400, "7.9% (table: 7.1%)");
    }

    /// @return ppm average loss over the case's loans, in ppm of the amount lent.
    function _run(uint256 c) internal returns (uint256 ppm) {
        vm.pauseGasMetering(); // hundreds of deploys and 5-minute steps: over a test's gas limit
        string memory j_ = _json();
        uint256[] memory cl = vm.parseJsonUintArray(j_, ".close");
        string memory k = string.concat(".cases[", vm.toString(c), "]");
        uint256[] memory open_ = vm.parseJsonUintArray(j_, string.concat(k, ".open"));
        uint256[] memory lend = vm.parseJsonUintArray(j_, string.concat(k, ".lend"));
        uint256[] memory want = vm.parseJsonUintArray(j_, string.concat(k, ".lossPpm"));
        uint256 snap = vm.snapshotState();
        for (uint256 j; j < open_.length; ++j) {
            uint256 got = _loan(cl, open_[j], lend[j]);
            vm.revertToState(snap);
            assertApproxEqAbs(got, want[j], 30, string.concat("loan ", vm.toString(j)));
            ppm += got;
        }
        ppm /= open_.length;
        emit log_named_uint("average loss (ppm)", ppm);
    }

    function _loan(uint256[] memory close_, uint256 i, uint256 lend) internal returns (uint256 lossPpm) {
        uint256 t0 = 1_786_932_000;
        vm.warp(t0 + i * H - 1 days);
        FixedLoans fl = new FixedLoans(
            IMinterHub(address(hub)), IERC20(address(coll)), address(1), Gov.tl(address(this)), uint128(lend * 1e9),
            FixedLoans.Terms(14 days, 24 hours, 100, 3, 80_000, 6 hours, 72 hours, 5_000),
            FixedLoans.Limits(1_000_000e18, 1_000_000e18, 50e18, 7 days)
        );
        coll.approve(address(fl), MAX);
        usd.approve(address(fl), MAX);
        vm.warp(t0 + i * H);
        fl.affirm(fl.configHash());
        uint256 shares = 1_000e24;
        uint256 id = fl.open(shares, 0);
        uint256 debt = fl.loan(id).debt;
        uint256 end = i + 14 * 24 + 24;
        if (close_[end] >= lend) {
            vm.warp(t0 + end * H); // expiry + grace exactly: the last moment nobody can forfeit
            fl.repay(id, MAX);
            return 0;
        }
        vm.warp(t0 + end * H + 1);
        fl.forfeit(id);
        for (uint256 k; k < 72 * 12; ++k) {
            vm.warp(t0 + end * H + 1 + k * 300);
            uint256 worth = close_[end + k / 12] * 1e9 * (shares * 8 / 1e6) / 1e18 * 95 / 100;
            if (fl.price(id) <= worth) {
                (, uint256 paid) = fl.take(id, MAX, MAX);
                assertEq(hub.bad(), paid < debt ? debt - paid : 0, "the loss is what the hub was told, at once");
                return hub.bad() * 1e6 / debt;
            }
        }
        vm.warp(t0 + end * H + 1 + 72 hours);
        fl.close(id);
        assertEq(hub.bad(), debt);
        return 1e6;
    }
}
