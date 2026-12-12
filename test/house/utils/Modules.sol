// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {Parameters} from "src/house/Parameters.sol";
import {ParametersRules} from "src/house/ParametersRules.sol";
import {Pricer} from "src/house/Pricer.sol";
import {Ledger} from "src/house/Ledger.sol";
import {LedgerSettlement} from "src/house/LedgerSettlement.sol";
import {IPulse} from "src/house/LedgerBase.sol";
import {SortedPositions} from "src/SortedPositions.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {MinterHub} from "src/hub/MinterHub.sol";
import {Gov} from "../../utils/Gov.sol";

/// @dev The token's Ledger minter slot in a house test: the CORE Ledger's place (the house Ledger is a hub spoke, never a
/// token minter, B9). A stand-in with code and the one view the token's bridge check reads.
contract CoreLedgerStandIn {
    address public immutable treasury;

    constructor(address treasury_) {
        treasury = treasury_;
    }
}

/// @dev A test-only hub spoke that mints to anyone: where a house test needs imdUSD that no borrower of its own holds (it was
/// the Treasury's minted interest, or `deal`). Keeps every imdUSD hub-minted, so supply == Σ used holds.
contract Faucet {
    MinterHub public immutable hub;

    constructor(MinterHub hub_) {
        hub = hub_;
    }

    function give(address to, uint256 amount) external {
        hub.mint(to, amount);
    }
}

/// @dev Tests build Parameters and Ledger as the deploy script does (audit wave 3): each module first, by the same deployer.
/// Internal library functions run in the caller's context, so the caller is the creator of both contracts.
library Modules {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev A minter hub with roomy totals and no rows (day 1): what a test system wires as the token's second minter.
    /// The exotic cap sits inside the floor, as the constructor requires.
    uint128 internal constant HUB_TOTAL = 1_000_000_000e18;

    function newHub(ImdUSD token, address governor, address treasury) internal returns (MinterHub) {
        return new MinterHub(token, Gov.tl(governor), treasury, HUB_TOTAL, HUB_TOTAL, HUB_TOTAL, 3);
    }

    /// @dev Add one row through the hub's own 48 h proposal, then put the clock back: a test's feeds and timers do not age.
    function addSpoke(MinterHub hub, address spoke, uint256 cap, bool exotic) internal returns (uint256 index) {
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(spoke, uint128(cap), exotic, 0);
        uint256 t0 = vm.getBlockTimestamp();
        uint8 kind = hub.ADD_SPOKE();
        bytes memory payload = abi.encode(kind, rows);
        address gov = hub.governor();
        vm.prank(gov);
        Gov.tlOf(address(hub)).queue(address(hub), payload);
        vm.warp(t0 + 48 hours);
        Gov.exec(address(hub), kind);
        vm.warp(t0);
        return hub.indexOf(spoke) - 1;
    }

    /// @dev HOUSE: the token's Ledger minter slot holds the core Ledger in production; a house test puts a stand-in with code
    /// there (the house Ledger is never a token minter, B9).
    function newCoreStandIn(address treasury) internal returns (address) {
        return address(new CoreLedgerStandIn(treasury));
    }

    /// @dev HOUSE: wire a house test system: the Ledger to its Liquidator (one-argument wire), the token to a core stand-in
    /// and a new hub, then the house Ledger added to the hub as an exotic spoke at `cap`, and the usual test actors approve
    /// the Ledger (it collects repayments, covers and liquidation payments).
    function wireHouse(ImdUSD token, Ledger ledger, address liquidator, address governor, address treasury, address params, uint256 cap)
        internal
        returns (MinterHub hub)
    {
        ledger.wire(liquidator);
        hub = newHub(token, governor, treasury);
        token.wire(newCoreStandIn(treasury), address(hub), params);
        addSpoke(hub, address(ledger), cap, true);
        approveCommon(token, address(ledger));
    }

    /// @dev HOUSE (mechanical): the usual test actors (the `makeAddr` names the suites use) and the caller
    /// approve `spender` once; a site batches approve + repay.
    function approveCommon(ImdUSD token, address spender) internal {
        string[24] memory names = [
            "alice", "bob", "carol", "dave", "eve", "taker", "anyone", "stranger", "keeper", "attacker", "mallory",
            "whale", "other", "marker", "buyer", "liquidator", "caller", "bot", "victim", "victim1", "victim2", "thief",
            "operator", "outsider"
        ];
        for (uint256 i; i < names.length; ++i) {
            vm.prank(vm.addr(uint256(keccak256(abi.encodePacked(names[i])))));
            token.approve(spender, type(uint256).max);
        }
        token.approve(spender, type(uint256).max);
    }

    function newParameters(address governor, address wirer) internal returns (Parameters) {
        return new Parameters(Gov.tl(governor), wirer, new ParametersRules(Gov.tl(governor)));
    }

    /// @dev The settlement is made for the Ledger's address (the creator's next nonce after it) and its SortedPositions
    /// (the Ledger's first creation).
    function newLedger(
        ImdUSD token,
        Parameters params,
        Pricer pricer,
        address treasury,
        address wirer,
        IPulse pulse,
        PositionNFT nft
    ) internal returns (Ledger l) {
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        LedgerSettlement s = new LedgerSettlement(
            token, params, pricer, treasury, wirer, pulse, SortedPositions(vm.computeCreateAddress(next, 1)), nft, next
        );
        l = new Ledger(token, params, pricer, treasury, wirer, pulse, nft, s);
        require(address(l) == next && address(l.sorted()) == address(s.sorted()), "Modules: predicted Ledger address");
    }
}
