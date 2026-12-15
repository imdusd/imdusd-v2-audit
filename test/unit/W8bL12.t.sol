// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {PermProofBaseD_L9} from "./W8bL9.t.sol";
import {ParametersBase} from "src/ParametersBase.sol";
import {PositionNFT} from "src/PositionNFT.sol";
import {Adjust} from "src/Ledger.sol";

/// Wave 8b L12 (documented on PositionNFT.BORROW_TYPEHASH, no format change): a BorrowFor signed BEFORE a harsher SET_RISK is
/// queued, relayed right after its execute, rebinds the position to the version still in its grace and moves the whole debt
/// to the new rate floor; a nonce bump when the SET_RISK is queued voids it.
contract W8bL12Test is PermProofBaseD_L9 {
    function test_relayedBorrowLandsUnderTheStoredRecord_documented() public {
        (address carol, uint256 pk) = makeAddrAndKey("carol");
        weth.mint(carol, 10e18);
        vm.startPrank(carol);
        weth.approve(address(ledger), type(uint256).max);
        uint256 id = ledger.open(ETH, 7, Adjust(int256(10e18), int256(5_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        PositionNFT nft = PositionNFT(address(ledger.nft()));
        uint256 deadline = vm.getBlockTimestamp() + 30 days;
        bytes32 h = keccak256(
            abi.encode(nft.BORROW_TYPEHASH(), carol, id, uint256(7_300e18), carol, type(uint256).max, nft.nonces(carol), deadline, nft.epochOf(id))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", nft.DOMAIN_SEPARATOR(), h)));

        ParametersBase.Risk memory harsh = _riskRecord(100e18);
        harsh.mat = 1.6e18;
        harsh.rateFloor = 0.1e18;
        bytes memory payload = abi.encode(params.SET_RISK(), ETH, harsh);
        vm.prank(governor);
        uint256 pid = tl.queue(address(params), payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(governor);
        tl.execute(pid);
        vm.warp(vm.getBlockTimestamp() + 12);

        vm.prank(mallory); // any relayer
        nft.borrowFor(id, 7_300e18, carol, type(uint256).max, deadline, abi.encodePacked(r, s, v));
        emit log_named_uint("version after the relayed borrow", ledger.position(id).version);
        emit log_named_uint("rate after the relayed borrow", ledger.position(id).rate);
        assertEq(ledger.position(id).rate, 0.1e18, "documented: the whole debt moves to the floor in force");
        assertEq(ledger.position(id).version, 1, "documented: rebinds to the newest version");
    }

    /// the stated defence: the owner bumps her nonce when a SET_RISK is queued, and the old signature is void
    function test_nonceBumpVoidsTheOldSignature() public {
        (address carol, uint256 pk) = makeAddrAndKey("carol");
        weth.mint(carol, 10e18);
        vm.startPrank(carol);
        weth.approve(address(ledger), type(uint256).max);
        uint256 id = ledger.open(ETH, 7, Adjust(int256(10e18), int256(5_000e18), 0.05e18, 0, 0, false, type(uint256).max, address(0)));
        vm.stopPrank();
        PositionNFT nft = PositionNFT(address(ledger.nft()));
        uint256 deadline = vm.getBlockTimestamp() + 30 days;
        bytes32 h = keccak256(
            abi.encode(nft.BORROW_TYPEHASH(), carol, id, uint256(7_300e18), carol, type(uint256).max, nft.nonces(carol), deadline, nft.epochOf(id))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", nft.DOMAIN_SEPARATOR(), h)));
        uint256 n = nft.nonces(carol) + 1;
        vm.prank(carol);
        nft.bumpNonce(n);
        vm.prank(mallory);
        vm.expectRevert();
        nft.borrowFor(id, 7_300e18, carol, type(uint256).max, deadline, abi.encodePacked(r, s, v));
    }
}
