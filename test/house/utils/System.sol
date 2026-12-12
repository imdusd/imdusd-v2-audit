// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Modules, Faucet} from "test/house/utils/Modules.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImdUSD} from "../../../src/ImdUSD.sol";
import {ParametersBase} from "../../../src/house/ParametersBase.sol";
import {Parameters} from "../../../src/house/Parameters.sol";
import {Pricer} from "../../../src/house/Pricer.sol";
import {Treasury, ICoverable} from "../../../src/house/Treasury.sol";
import {PositionNFT} from "../../../src/PositionNFT.sol";
import {Ledger, IPulse} from "../../../src/house/Ledger.sol";
import {Liquidator} from "../../../src/house/Liquidator.sol";
import {Migrator} from "../../../src/Migrator.sol";
import {MinterHub} from "../../../src/hub/MinterHub.sol";
import {IMinterHub} from "../../../src/hub/IMinterHub.sol";
import {Join} from "../../../src/Join.sol";
import {SortedPositions} from "../../../src/SortedPositions.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";
import {Gov} from "../../utils/Gov.sol";

interface IBridgeNet {
    function netMinted() external view returns (int256);
}

/// @notice Deploys and wires the HOUSE as a hub spoke: the token (with a core-Ledger stand-in as its Ledger
/// minter), the hub, and the house Ledger added to the hub by the hub's own 48 h ADD_SPOKE (clock put back).
abstract contract System is Test {
    address internal governor = makeAddr("governor");

    ImdUSD internal usd;
    Parameters internal params;
    Pricer internal pricer;
    Treasury internal treasury;
    Ledger internal ledger;
    Liquidator internal liquidator;
    MinterHub internal hub;
    Migrator internal migrator;
    SortedPositions internal sorted;

    function _deploySystem(IERC20 v1) internal {
        usd = new ImdUSD(address(this), 10_000_000e18, address(0));
        params = Modules.newParameters(governor, address(this));
        pricer = new Pricer(params);
        treasury = new Treasury(Gov.tl(governor), IERC20(address(usd)), address(this));
        PositionNFT nft_ = new PositionNFT(address(this));
        ledger = Modules.newLedger(usd, params, pricer, address(treasury), address(this), _pulse(), nft_);
        nft_.bind(address(ledger));
        sorted = ledger.sorted();
        liquidator = new Liquidator(ledger, pricer);
        ledger.wire(address(liquidator));
        (uint128 total_, uint128 exotic_, uint128 floor_, uint32 multiple_) = _hubNumbers();
        hub = new MinterHub(usd, Gov.tl(governor), address(treasury), total_, exotic_, floor_, multiple_);
        migrator = new Migrator(v1, usd, IMinterHub(address(hub)));
        core = Modules.newCoreStandIn(address(treasury));
        usd.wire(core, address(hub), address(params));
        params.wire(address(ledger), address(usd));
        treasury.wire(ICoverable(address(ledger)));
        houseRow = Modules.addSpoke(hub, address(ledger), _houseCap(), true);
        faucet = new Faucet(hub);
        Modules.addSpoke(hub, address(faucet), Modules.HUB_TOTAL / 4, false);
        _approveCommonActors();
    }

    /// @dev The core Ledger's place in the token (a stand-in here).
    address internal core;
    /// @dev The house Ledger's row in the hub.
    uint256 internal houseRow;
    /// @dev A test-only spoke that mints imdUSD to anyone (`_fund`).
    Faucet internal faucet;

    /// @dev Give `to` `amount` imdUSD minted through the hub (a test-only spoke; never the house Ledger).
    function _fund(address to, uint256 amount) internal {
        faucet.give(to, amount);
    }

    /// @dev Interest the house has booked and not yet paid out, plus what the Treasury already holds: where
    /// a test used to read the Treasury's minted interest.
    function _treasuryEarned() internal view returns (uint256) {
        return ledger.bookedTreasury() + ledger.bookedEdge() + usd.balanceOf(address(treasury));
    }

    /// @dev The house's hub cap in a test: roomy unless a suite overrides it.
    function _houseCap() internal virtual returns (uint256) {
        return Modules.HUB_TOTAL / 2; // room left for the Migrator row some suites open as a source of imdUSD
    }

    /// @dev The hub's outstanding for the house row (used − reported loss).
    function _houseOutstanding() internal view returns (uint256) {
        (uint256 bad,) = hub.lossOf(address(ledger));
        return hub.usedOf(houseRow) - bad;
    }

    /// @dev HOUSE identity B6 plus the supply rule with the house as a spoke: `ledgerSide` = Σ debt + Σ bad debt
    /// + reserveBacked equals the hub's outstanding for the house + booked interest; and every imdUSD was minted through the
    /// hub (the core stand-in mints none), so supply == Σ used over the hub's rows (+ the bridge net, 0 here).
    function _assertHouse(uint256 ledgerSide, string memory what) internal view {
        assertEq(ledgerSide, _houseOutstanding() + ledger.bookedEdge() + ledger.bookedTreasury(), what);
        assertEq(int256(usd.totalSupply()), int256(_hubUsed()) + _bridgeNet(), "supply == hub used");
    }

    function _approveCommonActors() internal {
        Modules.approveCommon(usd, address(ledger));
    }

    /// @dev The minter hub's constructor numbers: roomy unless a suite overrides them.
    function _hubNumbers() internal virtual returns (uint128 total, uint128 exotic, uint128 floor, uint32 multiple) {
        return (Modules.HUB_TOTAL, Modules.HUB_TOTAL, Modules.HUB_TOTAL, 3);
    }

    /// @dev The Ledger's Pulse: none in the house (no Pulse deployed); kept as a hook.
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
                redeemable: false && redeemable, // HOUSE (B4): the house lists no redeemable type
                auction: false
            }),
            risk
        );
    }

    /// @dev The supply equation's hub term (day 1): Σ used over the hub's spokes, the Migrator's included.
    /// It took the place of the Migrator's and the peg keeper's own terms.
    function _hubUsed() internal view returns (uint256) {
        return hub.totalUsed() - hub.totalCovered(); // covered loss is burned supply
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
