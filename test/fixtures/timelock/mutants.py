"""Mutation check for the governance mechanism of the structure pass: src/gov/Timelock.sol and src/Governed.sol.
Each row applies ONE textual change, runs the Timelock suites and the per-contract gates under Solar, and requires a named test
to fail (test/fixtures/mutlib.py: a harness error is an ERROR, never a kill). Run from the repo root, in a worktree no other
build is using: python3 -I test/fixtures/timelock/mutants.py"""
import os, sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import mutlib

T = "src/gov/Timelock.sol"
G = "src/Governed.sol"
ROWS = [
    ("T7 isLive ignores the epoch (a cancelAll-killed operation reads live)", T, "        return eta != 0 && op.epoch == epochOf[op.target] && block.timestamp <= eta + EXPIRY;\n", "        return eta != 0 && block.timestamp <= eta + EXPIRY;\n", "testFuzz_T7_isLiveEqualsOperationLive"),
    ("T7 isLive ignores the expiry", T, "        return eta != 0 && op.epoch == epochOf[op.target] && block.timestamp <= eta + EXPIRY;\n", "        return eta != 0 && op.epoch == epochOf[op.target];\n", "testFuzz_T7_isLiveEqualsOperationLive"),
    # T1: the window
    ("T1 execute before the ETA", T, "        if (block.timestamp < op.eta) revert TooEarly(op.eta);\n", "", "test_T1_window|testFuzz_T1_executesOnlyInsideItsWindow"),
    ("T1 no expiry", T, "        if (block.timestamp > uint256(op.eta) + EXPIRY) revert Expired(op.eta);\n", "", "test_T1_window|testFuzz_T1_executesOnlyInsideItsWindow"),
    ("T1 expiry one second early", T, "if (block.timestamp > uint256(op.eta) + EXPIRY) revert Expired(op.eta);", "if (block.timestamp >= uint256(op.eta) + EXPIRY) revert Expired(op.eta);", "test_T1_window"),
    ("T1 the delay is 24 h", T, "uint256 public constant DELAY = 48 hours;", "uint256 public constant DELAY = 24 hours;", "test_constants_and_wiring|test_T1_window"),
    ("T1 the window is 14 days", T, "uint256 public constant EXPIRY = 7 days;", "uint256 public constant EXPIRY = 14 days;", "test_constants_and_wiring|test_T1_window"),
    ("T1 executes twice", T, "        delete _ops[id];\n        IGoverned(op.target).execute(id, op.payload);", "        IGoverned(op.target).execute(id, op.payload);", "test_T1_window|testFuzz_T1_executesOnlyInsideItsWindow"),
    ("T1 a cancelAll'd operation executes", T, "if (op.eta == 0 || op.epoch != epochOf[op.target]) revert NothingPending();", "if (op.eta == 0) revert NothingPending();", "test_T3_cancelAllKillsBeforeNotAfter_andOnlyItsTarget|testFuzz_T1_executesOnlyInsideItsWindow"),
    # T2: the governor only
    ("T2 anyone queues", T, "    function queue(address target, bytes calldata payload) external onlyGovernor returns (uint256 id) {", "    function queue(address target, bytes calldata payload) external returns (uint256 id) {", "testFuzz_T2_onlyTheGovernor|test_G1_onlyTheSafeThroughTheTimelock"),
    ("T2 anyone executes", T, "    function execute(uint256 id) external onlyGovernor {", "    function execute(uint256 id) external {", "testFuzz_T2_onlyTheGovernor|test_G1_onlyTheSafeThroughTheTimelock"),
    ("T2 anyone cancels", T, "    function cancel(uint256 id) external onlyGovernor {", "    function cancel(uint256 id) external {", "testFuzz_T2_onlyTheGovernor|test_G1_onlyTheSafeThroughTheTimelock"),
    ("T2 anyone cancels all", T, "    function cancelAll(address target) external onlyGovernor {", "    function cancelAll(address target) external {", "testFuzz_T2_onlyTheGovernor|test_G1_onlyTheSafeThroughTheTimelock"),
    # T3: cancel never reverts, cancelAll kills before and nothing after
    ("T3 cancel reverts on an id that is not queued", T, "        if (op.eta == 0) return;\n", "        if (op.eta == 0) revert NothingPending();\n", "testFuzz_T3_cancelNeverReverts"),
    ("T3 cancel leaves the operation", T, "        bool live = op.epoch == epochOf[target];\n        delete _ops[id];", "        bool live = op.epoch == epochOf[target];", "testFuzz_T1_executesOnlyInsideItsWindow|testFuzz_T3_cancelNeverReverts"),
    ("T3 cancelAll kills nothing", T, "            e = ++epochOf[target];", "            e = epochOf[target];", "test_T3_cancelAllKillsBeforeNotAfter_andOnlyItsTarget|testFuzz_T3_incidentBatch"),
    ("T3 cancelAll overflows instead of wrapping", T, "        unchecked {\n            e = ++epochOf[target];\n        }", "        if (target == address(0)) revert ZeroAddress();\n        e = ++epochOf[target];", "testFuzz_T3_cancelNeverReverts"),
    ("T3 an operation queued after cancelAll is dead (epoch not recorded)", T, "_ops[id] = Op(target, uint48(eta), epochOf[target], payload);", "_ops[id] = Op(target, uint48(eta), epochOf[target] + 1, payload);", "test_T3_cancelAllKillsBeforeNotAfter_andOnlyItsTarget|test_T1_window"),
    # T4: validated at queue and at execute
    ("T4 the queue does not ask the target", T, "        IGoverned(target).onQueue(id, payload);\n", "", "test_T4_validatedAtQueueAndAtExecute"),
    ("T4 onQueue does not validate", G, "        _validate(payload);\n        _queued(id, payload);", "        _queued(id, payload);", "test_T4_validatedAtQueueAndAtExecute"),
    ("T4 onQueue skips the queue-time hook", G, "        _validate(payload);\n        _queued(id, payload);", "        _validate(payload);", "test_T1_window|test_J0_backedRaiseApplies_lateTopUpDoesNot"),
    ("T4 execute does not validate again", G, "        _validateAtApply(id, payload);\n        _apply(payload);", "        _apply(payload);", "test_T4_validatedAtQueueAndAtExecute"),
    # T5: onQueue / execute are the Timelock's only
    ("T5 anyone calls onQueue", G, "    function onQueue(uint256 id, bytes calldata payload) external {\n        if (msg.sender != timelock) revert NotTimelock();", "    function onQueue(uint256 id, bytes calldata payload) external {", "testFuzz_T5_onQueueAndExecuteAreTheTimelocksOnly|test_G1_onlyTheSafeThroughTheTimelock"),
    ("T5 anyone calls execute", G, "    function execute(uint256 id, bytes calldata payload) external {\n        if (msg.sender != timelock) revert NotTimelock();", "    function execute(uint256 id, bytes calldata payload) external {", "testFuzz_T5_onQueueAndExecuteAreTheTimelocksOnly|test_G1_onlyTheSafeThroughTheTimelock"),
    ("T5 the governor executes directly", G, "    function execute(uint256 id, bytes calldata payload) external {\n        if (msg.sender != timelock) revert NotTimelock();", "    function execute(uint256 id, bytes calldata payload) external {\n        if (msg.sender != timelock && msg.sender != governor) revert NotTimelock();", "testFuzz_T5_onQueueAndExecuteAreTheTimelocksOnly|test_G1_onlyTheSafeThroughTheTimelock"),
    # T6 (G2): the id handed to the target is the operation's
    ("T6 onQueue is handed the id before this one", T, "        id = ++count;\n        IGoverned(target).onQueue(id, payload);", "        IGoverned(target).onQueue(count, payload);\n        id = ++count;", "testFuzz_T6_theTargetIsHandedTheOperationsId"),
    ("T6 execute is handed a fixed id", T, "IGoverned(op.target).execute(id, op.payload);\n        emit", "IGoverned(op.target).execute(0, op.payload);\n        emit", "testFuzz_T6_theTargetIsHandedTheOperationsId|test_G2_samePayloadTwice_eachOperationItsOwnMark"),
    ("T6 the base drops the id on the way to the hook", G, "        _queued(id, payload);", "        _queued(0, payload);", "testFuzz_T6_theTargetIsHandedTheOperationsId"),
    ("wiring: a contract's governor is not its Timelock's", G, "        address governor_ = ITimelockGovernor(timelock_).governor();", "        address governor_ = timelock_;", "test_constants_and_wiring|test_G1_onlyTheSafeThroughTheTimelock"),
    ("wiring: a Timelock with no code accepted", G, "        if (timelock_.code.length == 0) revert ZeroAddress();\n", "", "test_constants_and_wiring"),
]

MATCH = "{test/unit/Timelock.t.sol,test/invariant/TimelockInvariants.t.sol,test/unit/GovGates.t.sol,test/unit/AuditW6JudgeHub.t.sol,test/unit/GovHubMarks.t.sol}"
mutlib.main("timelock", ROWS, sys.argv[1:], mutlib.solar(MATCH, "solar-timelock-mut"))
