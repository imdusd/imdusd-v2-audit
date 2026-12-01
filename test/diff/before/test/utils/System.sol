// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Modules} from "./Modules.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../shared/ImdUSD.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {Pricer} from "../../src/Pricer.sol";
import {Treasury, ICoverable} from "../../src/Treasury.sol";
import {PositionNFT} from "../../src/PositionNFT.sol";
import {Ledger, IPulse} from "../../src/Ledger.sol";
import {Redeemer} from "../../src/Redeemer.sol";
import {Liquidator} from "../../src/Liquidator.sol";
import {Migrator} from "../../shared/Migrator.sol";
import {MinterHub} from "../../shared/hub/MinterHub.sol";
import {IMinterHub} from "../../shared/hub/IMinterHub.sol";
import {Join} from "../../src/Join.sol";
import {SortedPositions} from "../../src/SortedPositions.sol";
import {IFeed} from "../../src/interfaces/IFeed.sol";

interface IBridgeNet {
    function netMinted() external view returns (int256);
}

/// @notice Deploys and wires the whole system in deploy-script order. Tests and the deploy script share it.
abstract contract System is Test {
    address internal governor = makeAddr("governor");

    ImdUSD internal usd;
    Parameters internal params;
    Pricer internal pricer;
    Treasury internal treasury;
    Ledger internal ledger;
    Redeemer internal redeemer;
    Liquidator internal liquidator;
    MinterHub internal hub;
    Migrator internal migrator;
    SortedPositions internal sorted;

    function _deploySystem(IERC20 v1) internal {
        usd = new ImdUSD(address(this), 10_000_000e18);
        params = Modules.newParameters(governor, address(this));
        pricer = new Pricer(params);
        treasury = new Treasury(governor, IERC20(address(usd)), address(this));
        PositionNFT nft_ = new PositionNFT(address(this));
        ledger = Modules.newLedger(usd, params, pricer, address(treasury), address(this), _pulse(), nft_);
        nft_.bind(address(ledger));
        sorted = ledger.sorted();
        redeemer = new Redeemer(ledger);
        liquidator = new Liquidator(ledger, pricer);
        ledger.wire(address(redeemer), address(liquidator));
        (uint128 total_, uint128 exotic_, uint128 floor_, uint32 multiple_) = _hubNumbers();
        hub = new MinterHub(usd, governor, address(treasury), total_, exotic_, floor_, multiple_);
        migrator = new Migrator(v1, usd, IMinterHub(address(hub)));
        usd.wire(address(ledger), address(hub), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));
    }

    /// @dev The minter hub's constructor numbers: roomy unless a suite overrides them (the hub suites do).
    function _hubNumbers() internal virtual returns (uint128 total, uint128 exotic, uint128 floor, uint32 multiple) {
        return (Modules.HUB_TOTAL, Modules.HUB_TOTAL, Modules.HUB_TOTAL, 3);
    }

    /// @dev The Ledger's Pulse: none unless a suite overrides it (Robinhood suites do).
    function _pulse() internal virtual returns (IPulse) {
        return IPulse(address(0));
    }

    /// @dev The supply equation's bridge term: received − sent through the token's bridge minter (0 when unwired).
    function _bridgeNet() internal view returns (int256) {
        address b = usd.bridge();
        return b == address(0) ? int256(0) : IBridgeNet(b).netMinted();
    }

    function _addIlk(
        bytes32 ilk,
        address token,
        IFeed median,
        IFeed spot,
        IFeed nhi,
        address yieldRate,
        address peg,
        bool redeemable,
        ParametersBase.Risk memory risk
    ) internal returns (Join join) {
        return _addIlk(ilk, token, median, spot, nhi, yieldRate, peg, IFeed(address(0)), redeemable, risk);
    }

    function _addIlk(
        bytes32 ilk,
        address token,
        IFeed median,
        IFeed spot,
        IFeed nhi,
        address yieldRate,
        address peg,
        IFeed liveSpot,
        bool redeemable,
        ParametersBase.Risk memory risk
    ) internal returns (Join join) {
        join = new Join(token, address(this));
        join.wire(address(ledger));
        params.addGenesisIlk(
            ilk,
            ParametersBase.Config({
                token: token,
                join: address(join),
                median: median,
                spot: spot,
                nhi: nhi,
                yieldRate: yieldRate,
                pegAggregator: peg,
                liveSpot: liveSpot,
                redeemable: redeemable,
                auction: false
            }),
            risk
        );
    }

    /// @dev The supply equation's hub term (day 1): Σ used over the hub's spokes, the Migrator's included.
    /// It took the place of the Migrator's and the peg keeper's own terms.
    function _hubUsed() internal view returns (uint256) {
        return hub.totalUsed();
    }

    /// @dev Give the Migrator its row in the hub (was `params.setGenesisMigratorLine`): 48 h proposal, clock put back.
    function _openMigrator(uint256 cap) internal {
        Modules.addSpoke(hub, address(migrator), cap, true);
    }

    /// @dev Add any contract as a spoke of the hub (48 h proposal, clock put back). Returns its row index.
    function _addSpoke(address spoke, uint256 cap, bool exotic) internal returns (uint256) {
        return Modules.addSpoke(hub, spoke, cap, exotic);
    }

    function _risk(uint64 mat, uint128 line) internal pure returns (ParametersBase.Risk memory) {
        return ParametersBase.Risk({
            mat: mat,
            chop: 0.1e18,
            cut: 0.5e18,
            chip: 0.1e18,
            rateFloor: 0.01e18,
            yieldFee: 0,
            skew: 0.05e18,
            pegFloor: 0,
            line: line,
            dust: 100e18,
            redeemFloor: 0.005e18,
            redeemDivisor: 2,
            redeemCap: 0
        });
    }
}
