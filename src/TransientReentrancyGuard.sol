// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice OpenZeppelin's ReentrancyGuard with the flag in transient storage (EIP-1153), which the EVM
/// clears when the transaction ends: about 300 gas per guarded call instead of a cold load and two
/// stores of a storage slot. The error and the modifier keep OpenZeppelin's names, so nothing that
/// reads them changes.
/// @dev The flag is a transient slot at keccak256("comp.TransientReentrancyGuard.entered"), set on entry
/// and cleared on exit of the outermost guarded call; a nested guarded call reverts. Cancun or later.
abstract contract TransientReentrancyGuard {
    error ReentrancyGuardReentrantCall();

    uint256 private constant ENTERED_SLOT = 0xfc4723845a22fb395e781c447f1e7cb5e1bbdcd35babb820c5627eff95b4858f;

    modifier nonReentrant() {
        _nonReentrantBefore();
        _;
        _nonReentrantAfter();
    }

    /// @dev Internal (wave-6 stable J4): StableModule takes the lock around an external call made by a permissionless apply.
    function _nonReentrantBefore() internal {
        bool entered;
        assembly ("memory-safe") {
            entered := tload(ENTERED_SLOT)
        }
        if (entered) revert ReentrancyGuardReentrantCall();
        assembly ("memory-safe") {
            tstore(ENTERED_SLOT, 1)
        }
    }

    /// @dev Whether a guarded call is running (for code that must not run inside one, e.g. a permissionless apply).
    function _entered() internal view returns (bool e) {
        assembly ("memory-safe") {
            e := tload(ENTERED_SLOT)
        }
    }

    function _nonReentrantAfter() internal {
        assembly ("memory-safe") {
            tstore(ENTERED_SLOT, 0)
        }
    }
}
