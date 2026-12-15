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

contract PTokenW_L11 is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract PFeedW_L11 is IFeed {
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
abstract contract WireBase_L11 is Test {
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
    PTokenW_L11 weth;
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
        // A first wire that names no Redeemer (a staged deploy that wires the Liquidator first, or the deployer key).
        Liquidator liq = new Liquidator(ledger, pricer);
        try ledger.wire(address(0), address(liq)) {} catch {}
        // Once that is refused (the fix), the deployment wires normally and both tests below hold.
        if (ledger.liquidator() == address(0)) ledger.wire(address(new Redeemer(ledger)), address(liq));
        MinterHub hub = new MinterHub(usd, address(tl), address(treasury), 1_000_000_000e18, 1_000_000_000e18, 1_000_000_000e18, 3);
        usd.wire(address(ledger), address(hub), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));

        weth = new PTokenW_L11();
        PFeedW_L11 feed = new PFeedW_L11(2000e18);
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


/// Ledger.wire must be one-shot whatever its first arguments were (the house Ledger refuses a zero Liquidator for this reason).
contract W8bL11Test is WireBase_L11 {
    function test_wireIsOneShot_evenAfterAZeroRedeemer() public {
        address first = ledger.liquidator();
        Redeemer r = new Redeemer(ledger);
        // the wirer (the deployer key; Parameters.seal() does not bind the Ledger) wires again
        try ledger.wire(address(r), mallory) {} catch {}
        assertEq(ledger.liquidator(), first, "the Liquidator was replaced by a second wire");
    }

    function test_replacedLiquidatorSeizesAtAnyPrice() public {
        try ledger.wire(address(new Redeemer(ledger)), mallory) {} catch {}
        vm.prank(alice);
        usd.transfer(mallory, 1e18); // the 100 wei of imdUSD the seizure "repays" at a price of 1 wei
        uint256 before = weth.balanceOf(mallory);
        vm.prank(mallory);
        try ledger.liquidatePosition(aliceId, 1, mallory, mallory) {} catch {}
        emit log_named_decimal_uint("WETH taken from alice's healthy position", weth.balanceOf(mallory) - before, 18);
        assertEq(weth.balanceOf(mallory), before, "a re-wired Liquidator seized a healthy position");
    }
}