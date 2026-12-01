// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Multicall3's aggregate3 for offline suites (etched at 0xcA11bde05977b3631167028862bE2a173976CA11, where every
/// real chain has Multicall3): the deploy stages send the toll hook's CREATE2 and the pool's initialize through it with
/// allowFailure. Same semantics: a failing call with allowFailure is recorded, one without reverts the whole.
contract MiniMulticall3 {
    struct Call3 {
        address target;
        bool allowFailure;
        bytes callData;
    }

    struct Result {
        bool success;
        bytes returnData;
    }

    function aggregate3(Call3[] calldata calls) external payable returns (Result[] memory r) {
        r = new Result[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            (r[i].success, r[i].returnData) = calls[i].target.call(calls[i].callData);
            require(calls[i].allowFailure || r[i].success, "Multicall3: call failed");
        }
    }
}
