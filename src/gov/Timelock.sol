// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice What the Timelock calls on a governed contract (src/Governed.sol).
interface IGoverned {
    function onQueue(uint256 id, bytes calldata payload) external;
    function execute(uint256 id, bytes calldata payload) external;
}

/// @notice The one timelock of a chain: every loosening of every governed contract waits
/// here for `DELAY`, in public, and lands only when the governor (the chain's Safe) executes it.
/// @dev PROPERTY: nobody but the governor chooses whether, when (inside [eta, eta + EXPIRY]) and in which order a queued
/// change lands. Nothing here is permissionless: a stranger can neither queue, execute nor cancel.
///  - `queue` asks the target to validate the payload (`onQueue`) and stores it; `execute` deletes it and hands it to the
///    target (`execute`), which validates it again against the state then in force and applies it. Both calls carry the
///    operation's id (never reused), so a target can keep a record per queued operation (MinterHub's reserve mark).
///  - `cancel` and `cancelAll` NEVER revert, whatever the state (nothing queued, executed, expired, cancelled before), so
///    they can lead any incident batch: [timelock.cancelAll(target), target.<instant act>()].
///  - `cancelAll(target)` kills every operation queued for the target BEFORE the call (an epoch per target); one queued
///    after it is live.
/// No value, no delegatecall, no upgrade path, no role but the immutable governor.
contract Timelock {
    uint256 public constant DELAY = 48 hours;
    uint256 public constant EXPIRY = 7 days;

    /// @notice The only caller of every function that writes.
    address public immutable governor;

    struct Op {
        address target;
        uint48 eta; // 0 = none (never queued, executed or cancelled)
        uint48 epoch; // the target's epoch at the queue; live only while it is still the target's epoch
        bytes payload;
    }

    /// @notice Operations ever queued; ids are 1..count, in queue order.
    uint256 public count;
    mapping(uint256 id => Op) internal _ops;
    /// @notice Bumped by `cancelAll(target)`: every operation queued for the target under an older epoch is dead.
    mapping(address target => uint48) public epochOf;

    error NotGovernor();
    error ZeroAddress();
    error NothingPending();
    error TooEarly(uint256 eta);
    error Expired(uint256 eta);

    event Queued(uint256 indexed id, address indexed target, bytes payload, uint256 eta);
    event Executed(uint256 indexed id, address indexed target, bytes payload);
    event Cancelled(uint256 indexed id, address indexed target);
    event CancelledAll(address indexed target, uint256 epoch);

    constructor(address governor_) {
        if (governor_ == address(0)) revert ZeroAddress();
        governor = governor_;
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    /// @notice Queue `payload` for `target`. The target validates it now (and runs its queue-time hook) and again at execute.
    function queue(address target, bytes calldata payload) external onlyGovernor returns (uint256 id) {
        id = ++count;
        IGoverned(target).onQueue(id, payload);
        uint256 eta = block.timestamp + DELAY;
        _ops[id] = Op(target, uint48(eta), epochOf[target], payload);
        emit Queued(id, target, payload, eta);
    }

    /// @notice Land a queued operation, from its ETA until `EXPIRY` after it. Once.
    function execute(uint256 id) external onlyGovernor {
        Op memory op = _ops[id];
        if (op.eta == 0 || op.epoch != epochOf[op.target]) revert NothingPending();
        if (block.timestamp < op.eta) revert TooEarly(op.eta);
        if (block.timestamp > uint256(op.eta) + EXPIRY) revert Expired(op.eta);
        delete _ops[id];
        IGoverned(op.target).execute(id, op.payload);
        emit Executed(id, op.target, op.payload);
    }

    /// @notice Withdraw one operation. Never reverts: an id that is not live is left as it is.
    function cancel(uint256 id) external onlyGovernor {
        Op storage op = _ops[id];
        if (op.eta == 0) return;
        address target = op.target;
        bool live = op.epoch == epochOf[target];
        delete _ops[id];
        if (live) emit Cancelled(id, target);
    }

    /// @notice Withdraw every operation queued for `target` so far. Never reverts.
    function cancelAll(address target) external onlyGovernor {
        uint48 e;
        unchecked {
            e = ++epochOf[target];
        }
        emit CancelledAll(target, e);
    }

    /// @notice An operation: its target, payload and ETA, and whether it can still land (now or later). An id never
    /// queued, executed or cancelled reads (0, "", 0, false); one killed by `cancelAll` or expired keeps its fields, not live.
    function operation(uint256 id) public view returns (address target, bytes memory payload, uint256 eta, bool live) {
        Op storage op = _ops[id];
        (target, payload, eta) = (op.target, op.payload, op.eta);
        live = eta != 0 && op.epoch == epochOf[target] && block.timestamp <= eta + EXPIRY;
    }

    /// @notice Whether operation `id` can still land (now or later): `operation`'s `live` without reading the payload, so a
    /// caller that checks many ids pays no payload copies (the bridge's reopen check).
    function isLive(uint256 id) external view returns (bool) {
        Op storage op = _ops[id];
        uint256 eta = op.eta;
        return eta != 0 && op.epoch == epochOf[op.target] && block.timestamp <= eta + EXPIRY;
    }

    /// @notice The ids of the live operations queued for `target`, in queue order (for scripts and watchers; scans every id).
    function liveOf(address target) external view returns (uint256[] memory ids) {
        uint256 n = count;
        ids = new uint256[](n);
        uint256 k;
        for (uint256 id = 1; id <= n; ++id) {
            Op storage op = _ops[id];
            if (op.target == target && op.eta != 0 && op.epoch == epochOf[target] && block.timestamp <= uint256(op.eta) + EXPIRY) {
                ids[k++] = id;
            }
        }
        assembly ("memory-safe") {
            mstore(ids, k)
        }
    }
}
