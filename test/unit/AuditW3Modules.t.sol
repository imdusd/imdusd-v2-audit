// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LedgerActions} from "src/common/LedgerActions.sol";
import {ParametersCommon} from "src/common/ParametersCommon.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {Parameters} from "src/Parameters.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {ParametersRules} from "src/ParametersRules.sol";
import {Pricer} from "src/Pricer.sol";
import {Treasury} from "src/Treasury.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {Ledger} from "src/Ledger.sol";
import {LedgerSettlement} from "src/LedgerSettlement.sol";
import {IPulse} from "src/LedgerBase.sol";
import {SortedPositions} from "src/SortedPositions.sol";
import {Gov} from "../utils/Gov.sol";

/// @notice PROPERTY (audit wave 3, separate module deploys): Parameters and the Ledger can only be bound to a module that
/// serves them. Parameters refuses a rules module with no code or for another governor. The Ledger refuses a settlement
/// module whose argument-fixed immutables differ from its own (fuzzed over which one differs); the deploy (StageCore)
/// refuses to keep a Ledger whose module was made for another Ledger address or another SortedPositions.
contract AuditW3ModulesTest is Test {
    address gov = makeAddr("gov");
    ImdUSD usd;
    Parameters params;
    Pricer pricer;
    Treasury treasury;
    PositionNFT nft;

    function setUp() public {
        usd = new ImdUSD(address(this), 0, address(0));
        params = new Parameters(Gov.tl(gov), address(this), new ParametersRules(Gov.tl(gov)));
        pricer = new Pricer(params);
        treasury = new Treasury(Gov.tl(gov), IERC20(address(usd)), address(this));
        nft = new PositionNFT(address(this));
    }

    function test_parametersRefusesARulesModuleThatIsNotItsOwn() public {
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        new Parameters(Gov.tl(gov), address(this), ParametersRules(address(0x1234)));
        ParametersRules other = new ParametersRules(Gov.tl(makeAddr("another governor")));
        vm.expectRevert(ParametersCommon.BadConfig.selector);
        new Parameters(Gov.tl(gov), address(this), other);
    }

    function testFuzz_ledgerRefusesASettlementWithOtherImmutables(uint8 which) public {
        which %= 7;
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        SortedPositions sorted = SortedPositions(vm.computeCreateAddress(next, 1));
        address other = makeAddr("other");
        LedgerSettlement s = new LedgerSettlement(
            which == 0 ? ImdUSD(other) : usd,
            which == 1 ? Parameters(other) : params,
            which == 2 ? Pricer(other) : pricer,
            which == 3 ? other : address(treasury),
            which == 4 ? other : address(this),
            which == 5 ? IPulse(other) : IPulse(address(0)),
            sorted,
            which == 6 ? PositionNFT(other) : nft,
            next
        );
        vm.expectRevert(LedgerActions.BadSettlement.selector);
        new Ledger(usd, params, pricer, address(treasury), address(this), IPulse(address(0)), nft, s);
    }

    // (testFuzz_deployCheckRefusesAModuleForAnotherLedgerOrList retired with the resume-by-adoption tooling:
    // compares every piece by its exact code hash, so a module made for another Ledger fails the prefix check.)
}
