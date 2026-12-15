// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {ParametersCommon} from "src/common/ParametersCommon.sol";
import {Parameters} from "src/Parameters.sol";
import {ParametersRules} from "src/ParametersRules.sol";
import {Pricer} from "src/Pricer.sol";
import {Treasury, ICoverable} from "src/Treasury.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {Ledger, IPulse, Adjust} from "src/Ledger.sol";
import {LedgerSettlement} from "src/LedgerSettlement.sol";
import {Redeemer} from "src/Redeemer.sol";
import {Liquidator} from "src/Liquidator.sol";
import {MinterHub} from "src/hub/MinterHub.sol";
import {Join} from "src/Join.sol";
import {SortedPositions} from "src/SortedPositions.sol";
import {IFeed} from "src/interfaces/IFeed.sol";
import {Timelock} from "src/gov/Timelock.sol";

contract PToken_L10 is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract PFeed_L10 is IFeed {
    uint256 public value;
    uint64 public at;

    constructor(uint256 v) {
        value = v;
        at = uint64(block.timestamp);
    }

    function latestValue() external view returns (uint256, uint64) {
        return (value, at);
    }

    function isStale() external pure returns (bool) {
        return false;
    }

    function maxAge() external pure returns (uint256) {
        return 1 hours;
    }
}

/// @dev The core system, deployed in the deploy script's order (as test/utils/System.sol does), one plain ETH type.
abstract contract PermProofBase_L10 is Test {
    bytes32 constant ETH = "ETH";
    address governor = makeAddr("governor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address mallory = makeAddr("mallory");
    Timelock tl;
    ImdUSD usd;
    Parameters params;
    Pricer pricer;
    Ledger ledger;
    PToken_L10 weth;
    uint256 aliceId;
    uint256 bobId;

    function _riskRecord(uint128 dust) internal pure returns (ParametersBase.Risk memory) {
        return ParametersBase.Risk({
            mat: 1.4e18,
            chop: 0.1e18,
            cut: 0.5e18,
            chip: 0.1e18,
            rateFloor: 0.01e18,
            yieldFee: 0,
            skew: 0.05e18,
            pegFloor: 0,
            line: 1_000_000e18,
            dust: dust,
            redeemFloor: 0.005e18,
            redeemDivisor: 2
        });
    }

    function setUp() public {
        vm.warp(1_800_000_000);
        tl = new Timelock(governor);
        usd = new ImdUSD(address(this), 10_000_000e18, address(0));
        params = new Parameters(address(tl), address(this), new ParametersRules(address(tl)));
        pricer = new Pricer(params);
        Treasury treasury = new Treasury(address(tl), IERC20(address(usd)), address(this));
        PositionNFT nft = new PositionNFT(address(this));
        // the settlement module is made for the Ledger's address (the next creation after it) and its SortedPositions
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        LedgerSettlement s = new LedgerSettlement(
            usd, params, pricer, address(treasury), address(this), IPulse(address(0)),
            SortedPositions(vm.computeCreateAddress(next, 1)), nft, next
        );
        ledger = new Ledger(usd, params, pricer, address(treasury), address(this), IPulse(address(0)), nft, s);
        require(address(ledger) == next, "predicted Ledger address");
        nft.bind(address(ledger));
        ledger.wire(address(new Redeemer(ledger)), address(new Liquidator(ledger, pricer)));
        MinterHub hub = new MinterHub(usd, address(tl), address(treasury), 1_000_000_000e18, 1_000_000_000e18, 1_000_000_000e18, 3);
        usd.wire(address(ledger), address(hub), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));

        weth = new PToken_L10();
        PFeed_L10 feed = new PFeed_L10(2000e18);
        Join join = new Join(address(weth), address(this));
        join.wire(address(ledger));
        params.addGenesisIlk(
            ETH,
            ParametersBase.Config({
                token: address(weth),
                join: address(join),
                median: feed,
                spot: feed,
                yieldRate: address(0),
                pegAggregator: address(0),
                redeemable: true
            }),
            _riskRecord(100e18)
        );
        params.seal();

        weth.mint(alice, 1000e18);
        weth.mint(bob, 1000e18);
        vm.startPrank(alice);
        weth.approve(address(ledger), type(uint256).max);
        aliceId = ledger.open(ETH, 0, Adjust(int256(100e18), int256(10_000e18), 0.1e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        vm.startPrank(bob);
        weth.approve(address(ledger), type(uint256).max);
        bobId = ledger.open(ETH, 0, Adjust(int256(10e18), int256(250e18), 0.1e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
    }
}

/// A stranger's zero-amount repayFor must not change what the owner comes to owe: the Ledger states simple interest on the
/// recorded debt, and a touch that repays nothing should leave the recorded debt and its clock alone.
contract W8bL10Test is PermProofBase_L10 {
    function test_strangerZeroRepayFor_mustNotRaiseOwnersDebt() public {
        uint256 snap = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        uint256 untouched = ledger.debtOf(aliceId);
        vm.revertToState(snap);
        for (uint256 d; d < 365; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            vm.prank(mallory); // no rights on the position, no imdUSD, no allowance
            try ledger.repayFor(aliceId, 0) {} catch {} // a fix may refuse the empty touch or make it a no-op: both pass
        }
        uint256 touched = ledger.debtOf(aliceId);
        emit log_named_decimal_uint("debt after 365 d, untouched       ", untouched, 18);
        emit log_named_decimal_uint("debt after 365 d, stranger-touched", touched, 18);
        assertLe(touched, untouched, "a stranger's zero-amount repayFor raised the owner's debt");
    }
}