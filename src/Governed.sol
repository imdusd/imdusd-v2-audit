// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

interface ITimelockGovernor {
    function governor() external view returns (address);
}

/// @notice The base of every governed contract.
/// @dev A governed contract keeps its change kinds, its payload encodings, its `_validate` and its `_apply`, and holds NO
/// pending change of its own: every loosening is queued in the chain's `Timelock` (src/gov/Timelock.sol) by the governor,
/// waits 48 h in public there, and lands only when the governor executes it (within 7 days of its ETA). So nobody but the
/// governor chooses the moment or the order a rule change lands; the governor withdraws by `Timelock.cancel(id)` /
/// `Timelock.cancelAll(target)`, which never revert.
///  - `onQueue(id, payload)`, Timelock only: validate now, then the contract's queue-time hook (`_queued`).
///  - `execute(id, payload)`, Timelock only: validate against the state THEN in force (`_validateAtApply`), apply, `Applied`.
///  `id` is the Timelock's operation id (1, 2, 3, ..., never reused): what a contract keys a per-operation record by.
///  - The governor's instant, tightening-only acts stay `onlyGovernor` functions of each contract. They read nothing that
///    is queued and drop nothing: the incident batch is [timelock.cancelAll(this), this.<act>()].
/// The governor is the Timelock's (read once, immutable): one Safe queues, executes, cancels and acts at once.
abstract contract Governed {
    /// @notice Who acts at once (tightening only) and who alone drives the Timelock.
    address public immutable governor;
    /// @notice The chain's Timelock: the only caller of `onQueue` and `execute`.
    address public immutable timelock;

    error NotGovernor();
    error NotTimelock();
    error ZeroAddress();

    event Applied(bytes payload);

    constructor(address timelock_) {
        if (timelock_.code.length == 0) revert ZeroAddress();
        address governor_ = ITimelockGovernor(timelock_).governor();
        if (governor_ == address(0)) revert ZeroAddress();
        (timelock, governor) = (timelock_, governor_);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    /// @notice The Timelock is queuing `payload`: refuse it now if it is not valid now.
    function onQueue(uint256 id, bytes calldata payload) external {
        if (msg.sender != timelock) revert NotTimelock();
        _validate(payload);
        _queued(id, payload);
    }

    /// @notice The Timelock is landing `payload` (its delay has run, the governor chose this moment).
    function execute(uint256 id, bytes calldata payload) external {
        if (msg.sender != timelock) revert NotTimelock();
        _validateAtApply(id, payload);
        _apply(payload);
        emit Applied(payload);
    }

    function _validate(bytes memory payload) internal virtual;

    /// @dev Called once a valid payload is being queued as operation `id`. Default: nothing. MinterHub starts the
    /// operation's reserve low-water mark here.
    function _queued(uint256 id, bytes memory payload) internal virtual {}

    /// @dev The check `execute` runs before applying: `_validate` unless a kind's apply checks itself.
    function _validateAtApply(uint256, bytes memory payload) internal virtual {
        _validate(payload);
    }

    function _apply(bytes memory payload) internal virtual;
}
