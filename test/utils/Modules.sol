// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {Parameters} from "src/Parameters.sol";
import {ParametersRules} from "src/ParametersRules.sol";
import {Pricer} from "src/Pricer.sol";
import {Ledger} from "src/Ledger.sol";
import {LedgerSettlement} from "src/LedgerSettlement.sol";
import {IPulse} from "src/LedgerBase.sol";
import {SortedPositions} from "src/SortedPositions.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {MinterHub} from "src/hub/MinterHub.sol";
import {Gov} from "./Gov.sol";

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
