"""Mutation check for the bridge's wave-7 panel-5 fixes (no bridge list existed before; this one covers the lines the wave-7
judge fixes changed, AuditW7JudgeBridge.t.sol + the suites that encode the rules they replaced). Each row applies ONE textual
change to src/bridge/ImdBridge.sol, runs the bridge suites under Solar, and requires a named test to fail. Restores the file
after each row (git checkout), so run it only on COMMITTED source, in a worktree no other build is using. Structure pass
removed hold / RELEASE / DROP, the endpoint acts, the settings version and the trip
numbers, and every row that mutated them; the REFUSE rows cover the two refusals that replace them.
Three rows mutate script/launch/BridgePathCheck.sol:
    python3 -I test/fixtures/bridge/mutants.py
Fresh fuzz / invariant failure dirs per row (as the stable module's list), so no counterexample is replayed into a later row.
An internal review: runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1, never a kill; every row
names the test that must fail)."""
import os, sys

S = "src/bridge/ImdBridge.sol"
P = "script/launch/BridgePathCheck.sol"
# shared with the core (the structure pass: one Ledger)
LC = "src/common/LedgerCommon.sol"
ROWS = [
    ("W7 C14 no gate on a shortening", S, "            if (delay < breakers[eid].delay && !paused[eid]) revert PathOpen(eid);\n", "",
     "test_C14_shorterDelayAtTheForgersMoment"),
    ("W7 C14 the gate refuses a paused path too", S, "if (delay < breakers[eid].delay && !paused[eid]) revert PathOpen(eid);", "if (delay < breakers[eid].delay) revert PathOpen(eid);",
     "test_C14_shorteningOnAPausedPathReopensInOneBatch|test_C14_shorteningAloneOnAPausedPathApplies"),
    ("W7 C14 the gate refuses an unchanged delay", S, "if (delay < breakers[eid].delay && !paused[eid]) revert PathOpen(eid);", "if (delay <= breakers[eid].delay && !paused[eid]) revert PathOpen(eid);",
     "test_C14_unchangedOrLongerDelayNeedsNoPause"),
    ("W7 L3 UNCANCEL refused unless cancelled", S, "if (claims[eid][guid].state == 0) revert BadPayload();", "if (claims[eid][guid].state != CLAIM_CANCELLED) revert BadPayload();",
     "test_L3_strangerApplyDoesNotRevertTheBatchWithAReproposedUncancel"),
    ("W7 L3 UNCANCEL of no claim accepted", S, "            if (claims[eid][guid].state == 0) revert BadPayload();\n", "",
     "test_uncancelRestoresThroughTheTimelock"),
    ("W7 L4 UNPAUSE refused on an open path at propose", S, "        } else if (kind == UNPAUSE) {\n            (, uint32 eid) = abi.decode(payload, (uint8, uint32));\n",
     "        } else if (kind == UNPAUSE) {\n            (, uint32 eid) = abi.decode(payload, (uint8, uint32));\n            if (!paused[eid]) revert PathOpen(eid);\n",
     "test_L4_strangerApplyDoesNotRevertTheBatchWithAReproposedUnpause|test_unpauseOnAnOpenPathIsANoOp"),
    ("W7 L4 UNPAUSE of an open path empties its allowance", S, "            if (!paused[eid]) return;\n", "",
     "test_unpauseOnAnOpenPathIsANoOp"),
    ("W7 size: the whole-unit check (the division-free 64-bit bound relies on it)", S, "cap % CONVERSION != 0 ||", "",
     'test_G2_noBoundOnCapAndBreaker_delayBounded'),
    ("W7 size: the 64-bit bound on cap and breaker dropped", S, "                    || cap > uint256(type(uint64).max) * CONVERSION || breaker > uint256(type(uint64).max) * CONVERSION\n", "\n",
     "test_capAndBreakerAbove64BitsRefused"),
    ("W7 size: a zero-amount message (ZeroAmount folded into BelowMinimum)", S, "        if (amount < MIN_AMOUNT) revert BelowMinimum(amount, MIN_AMOUNT);\n", "",
     'invariant_noZeroAmountExecutes|test_zeroAmountForgedPacketNeverExecutes'),
    ("FR2 size: send's zero/below-minimum refusal dropped (ZeroAmount folded into it)", S, "        if (delivered < MIN_AMOUNT) revert BelowMinimum(delivered, MIN_AMOUNT);\n", "",
     "test_reviewF7_zeroAmountSendRefused"),
    # an internal review: the bridge's safety case (rate limit, breaker windows, chain line, instant cap and delay,
    # void / cancel of a claim, peer and endpoint checks, SET_BRIDGE's one-time rule, the confirmations floor). Tests only.
    ("S12 rate limit: no refusal over the window", S, "        if (amount > available) revert RateLimited(eid, amount, available);\n", "", "invariant_outboundLimit|test_outboundLimitAndDecay"),
    ("S12 rate limit: refills twice as fast", S, "l.lastUpdated) / l.window;\n        uint256 inFlight = l.inFlight > decayed ? l.inFlight - decayed : 0;\n        return", "l.lastUpdated) / l.window * 2;\n        uint256 inFlight = l.inFlight > decayed ? l.inFlight - decayed : 0;\n        return", "test_almostTwiceTheLimitInsideOneWindow|test_outboundLimitAndDecay"),
    ("S12 rate limit: the amount is not counted in flight", S, "        l.inFlight = uint128(l.limit - available + amount);", "        l.inFlight = uint128(l.limit - available); amount;", "test_almostTwiceTheLimitInsideOneWindow|testFuzz_admittedWithinTheStatedBound"),
    ("S12 rate limit: a send is not metered", S, "        _consume(outbound[p.dstEid], p.dstEid, delivered);\n", "", "invariant_outboundLimit|test_outboundLimitAndDecay"),
    ("S12 rate limit: a receipt is not metered", S, "        _consume(inbound[origin.srcEid], origin.srcEid, amount);\n", "", "testFuzz_admittedWithinTheStatedBound|test_almostTwiceTheLimitInsideOneWindow"),
    ("S12 breaker never trips", S, "        if (sum + amount / CONVERSION > b.breakerSD && !b.tripped) _trip(b, origin.srcEid, address(this));\n", "", "invariant_breakerHolds|testFuzz_trippedIffWindowOverB"),
    ("S12 breaker window never forgets a day", S, "            bk &= ~(mask << (63 * (d % BREAKER_DAYS)));\n", "", "test_windowIsFourUtcDays|test_outOfWindowQueuesDoNotTrip"),
    ("S12 breaker sum skips a day", S, "        for (uint256 i; i < BREAKER_DAYS; ++i) {\n            sum += (bk >> (63 * i)) & mask;", "        for (uint256 i = 1; i < BREAKER_DAYS; ++i) {\n            sum += (bk >> (63 * i)) & mask;", "invariant_breakerHolds|testFuzz_trippedIffWindowOverB"),
    ("S12 breaker: a tripped path still claims", S, "        if (b.tripped) revert Tripped(srcEid);\n", "", "test_trippedPathRefusesClaims|invariant_breakerHolds"),
    ("S12 instant cap ignored", S, "if (used + amount > capSD * CONVERSION || r.lifted || unvoided[payloadHash]) {", "if (r.lifted || unvoided[payloadHash]) {", "invariant_unblockedPacketWithinTheRate|testFuzz_anyOrderWithinTheRate"),
    ("S12 instant meter refills twice as fast", S, "uint256 decayed = capSD * CONVERSION * (block.timestamp - m.lastUpdated) / INSTANT_WINDOW;", "uint256 decayed = capSD * CONVERSION * 2 * (block.timestamp - m.lastUpdated) / INSTANT_WINDOW;", "testFuzz_anyOrderWithinTheRate|testFuzz_unblockedPacketWithinTheRate"),
    # (the invariant counterexample replayed as test/unit/BridgeUnblockMeter.t.sol): the two path-level reopenings'
    # meter restarts (wave 5 M2 / round 3), each killed by a named test
    ("M2 UNPAUSE keeps the instant allowance", S, "            _meter(eid, instantIn[eid].capSD, true);\n            emit Unpaused(eid);",
     "            _meter(eid, instantIn[eid].capSD, false);\n            emit Unpaused(eid);", "invariant_unblockedPacketWithinTheRate|testFuzz_unblockedPacketWithinTheRate|testFuzz_reopeningOpensTheInstantAllowanceAtTheRate"),
    ("M2 a reopening SET_PATH keeps the instant allowance", S, "                _meter(eid, instantIn[eid].capSD, true);\n            }\n            emit PathSet",
     "                _meter(eid, instantIn[eid].capSD, false);\n            }\n            emit PathSet",
     "test_reopeningSetPathRestartsTheMeter|test_unblockedForgeryMintsWithinTheRateSinceTheUnblockingAct"),
    ("S12 instant meter starts full, not empty (round 4)", S, "        if (m.lastUpdated == 0) return (capSD * CONVERSION, capSD);", "        if (m.lastUpdated == 0) return (0, capSD);", "test_beforeSetBridgeNothingMints|test_pathBeforeSetBridgeNothingAtOnce"),
    ("S12 delay: a claim before the delay", S, "if (c.state != CLAIM_PENDING || block.timestamp < at) revert NotClaimable(srcEid, guid, at);", "if (c.state != CLAIM_PENDING) revert NotClaimable(srcEid, guid, at);", "test_honestLargeTransferClaimableByAnyoneAfterDelay|test_safeWithinDelayHoldsTheLine"),
    ("S12 delay: a paused path still claims", S, "        if (paused[srcEid]) revert PathPaused(srcEid);\n        if (b.tripped)", "        if (b.tripped)", "test_pauseBlocksClaimsUntilUnpaused"),
    ("S12 cancel: cancelledFrom ignored", S, "        if (cut != 0 && c.queuedAt >= cut) revert CancelledSince(srcEid, cut);\n", "", "testFuzz_oneActCancelsEveryForgery|test_restoreThroughTheTimelock"),
    ("S12 cancel: cancelClaim cancels nothing", S, "        c.state = CLAIM_CANCELLED;\n", "", "invariant_cancelledAndPausedNeverClaim|test_safeCancelsForgedClaim"),
    ("S12 claim: queued never falls", S, "        queued -= amount;\n        received += amount;", "        received += amount;", "invariant_queuedAccounting|testFuzz_queuedEqualsPendingSum"),
    ("S12 void: a voided payload executes", S, "        if (voided[payloadHash]) revert PayloadVoided(payloadHash);\n", "", "invariant_voidedNeverExecutes|invariant_A_refusedNeverRuns|testFuzz_A_refusedNeverRuns"),
    ("S12 peer: any sender on a peered path", S, "if (peer == bytes32(0) || peer != origin.sender) revert OnlyPeer(origin.srcEid, origin.sender);", "if (peer == bytes32(0)) revert OnlyPeer(origin.srcEid, origin.sender);", "test_onlyEndpointAndPeer"),
    ("S12 endpoint: anyone calls lzReceive", S, "        if (msg.sender != address(endpoint)) revert OnlyEndpoint();\n", "", "test_onlyEndpointAndPeer"),
    ("S12 pause: a paused path receives", S, "        if (paused[origin.srcEid]) revert PathPaused(origin.srcEid);\n", "", "test_pauseIsFastUnpauseIsSlow"),
    ("S12 pause: a paused path sends", S, "        if (paused[p.dstEid]) revert PathPaused(p.dstEid);\n", "", "test_pauseIsFastUnpauseIsSlow"),
    ("S12 fee: the destination fee is burned, not minted to the Treasury", S, "            minterBurner.mint(treasury, amount - delivered);\n", "", "test_feeMintedToTreasuryAndSupplyHolds|testFuzz_feeSplitIsExact"),
    ("S12 confirmations: no floor", S, "if (u.confirmations < floor_ || u.confirmations == type(uint64).max) revert WeakConfig(6);", "if (u.confirmations == type(uint64).max) revert WeakConfig(6); floor_;", "test_reviewF2_refusesConfirmationsBelowTheSourceFloor"),
    ("S12 confirmations: Ethereum's floor for every source", S, "uint64 floor_ = fromEthereum ? MIN_CONFIRMATIONS_FROM_ETHEREUM : MIN_CONFIRMATIONS_FROM_OTHER;", "uint64 floor_ = MIN_CONFIRMATIONS_FROM_ETHEREUM; fromEthereum;", "test_reviewF2_refusesConfirmationsBelowTheSourceFloor"),
    ("S12 SET_BRIDGE twice (one-time rule)", "src/ImdUSD.sol", "        if (checkBridge(bridge_) != address(0)) revert AlreadySet();", "        checkBridge(bridge_);", "test_correctlyWiredBridgeAccepted|test_noOwnerAndOnlyTheTimelockMakesItAMinter"),
    ("S12 chain line: a borrow past the chain's line", LC, "        if (capped && total > line) revert ChainLineExceeded();", "", "invariant_chainLineHeld|test_chainLineCapsTheSumOfTypes"),
    # Goal audit, the bridge fixes: each fix's line(s), killed by its regression test.
    ("GOAL BIA-F2: UNVOID refused unless voided again", S, "            abi.decode(payload, (uint8, bytes32)); // any hash: see UNVOID\n",
     "            (, bytes32 h0) = abi.decode(payload, (uint8, bytes32));\n            if (!voided[h0]) revert BadPayload();\n",
     "test_F2_unvoidReproposalLands|testFuzz_reproposalAfterAStrangerApplyLands"),
    ("GOAL BIA class: re-pinning the send library calls the endpoint (LZ_SameValue)", S, "            if (lib == sendLibrary[eid]) return; // already pinned: a no-op (see _check)\n", "",
     "test_samePinAppliesAsANoOp"),
    ("GOAL BIA class: re-pinning the receive library calls the endpoint (LZ_SameValue)", S, "            if (lib == receiveLibrary[eid]) return; // already pinned: a no-op, grace untouched (see _check)\n", "",
     "test_samePinAppliesAsANoOp|test_reproposedPinAfterAStrangerApplyLands"),
    ("G2: GraceRunning never checked", S, "if (block.number < receiveGraceUntil[eid]) revert GraceRunning(eid, receiveGraceUntil[eid]);", "if (false) revert GraceRunning(eid, receiveGraceUntil[eid]);",
     "test_unpauseRefusedWhileTheOldLibraryVerifies"),
    ("R1 S1: UNPAUSE does not wait for the path's last change to stand", S, "        if (pathChangedAt[eid] != 0 && block.timestamp < notBefore) revert ReopenTooSoon(eid, notBefore);\n", "",
     "test_S1_unpauseWaitsForTheDvnFixToStand|test_S1_inboundLowerKeepsThePathClosed96h"),
    ("R1 S1: a config change does not count as a path change", S, "                pathChangedAt[params[i].eid] = block.timestamp;\n", "",
     "test_S1_unpauseWaitsForTheDvnFixToStand"),
    ("R1 S2: a queued change of the path does not block the reopening", S, "            if (ITimelockOps(timelock).isLive(ids[i])) revert ReopenWithQueuedChange(eid, ids[i]);\n", "",
     "test_S2_unpauseRefusedWhileAChangeOfThePathIsQueued|test_S2_aQueuedBatchWithAPathChangeBlocks"),
    ("R1 S2: a queued config change is not noted under its eid", S, "            for (uint256 j; j < params.length; ++j) _pathOps[params[j].eid].push(id);\n", "",
     "test_S2_unpauseRefusedWhileAChangeOfThePathIsQueued"),
    ("R1 S2: a queued BATCH's items are not noted", S, "            for (uint256 i; i < items.length; ++i) _notePathOp(id, items[i]);\n", "",
     "test_S2_aQueuedBatchWithAPathChangeBlocks"),
    ("R1 S4: every live operation of the Timelock counts (cost grows with history)", S, "            if (ITimelockOps(timelock).isLive(ids[i])) revert ReopenWithQueuedChange(eid, ids[i]);\n", "            if (ITimelockOps(timelock).isLive(ids[i])) revert ReopenWithQueuedChange(eid, ids[i]);\n            for (uint256 k; k < 3000; ++k) ITimelockOps(timelock).isLive(k);\n",
     "test_S4_reopenCostIndependentOfHistory"),
    ("R1 S5: a queued SET_DELAY / RESET_BREAKER is not noted (a separate UNPAUSE reopens between its queue and execute)", S, " || kind == SET_DELAY || kind == RESET_BREAKER) {", ") {",
     "test_S5_pausedOnlyActsQueuedBlockASeparateUnpause|test_S5_queuedResetBreakerBlocksASeparateUnpause"),
    ("GOAL lzpaths F2: B2's check skips limits and windows", P, "        require(ol == out_ && il == in_ && ow == l.window && iw == l.window, \"simulated: limits and windows = LzPaths\");\n", "",
     "test_F2_refusesTheProofsOffSpecPath|test_F2_refusesEachOffSpecValue"),
    ("GOAL lzpaths F2: B2's check skips the receive ULN config", P, "        _uln(ep.getConfig(address(b), c.receiveUln, eid, 2), r.confirmations, c, \"simulated: receive ULN config = LzPaths\");\n", "",
     "test_F2_refusesEachOffSpecValue"),
    ("GOAL lzpaths F2: B2's check reads the local chain's confirmations inbound", P, "c.receiveUln, eid, 2), r.confirmations, c,", "c.receiveUln, eid, 2), c.confirmations, c,",
     "test_F2_acceptsTheLaunchBatchEverySide|test_F2_refusesEachOffSpecValue"),
    ("GOAL lzpaths F2: B2's check skips the executor", P, "        require(x.maxMessageSize == LzPaths.MAX_MESSAGE_SIZE && x.executor == c.executor, \"simulated: executor = LzPaths\");\n", "",
     "test_F2_refusesEachOffSpecValue"),
    # A review of the goal-audit fixes (info items): ENDPOINT_SKIP decoded in full at propose; file B2's path
    # check compares the claim cutoff and the receive-library grace the BATCH writes.
    ("FR-info path check ignores the claim cutoff", P, "        require(cutoff == 0, \"simulated: no claim cutoff\");\n", "        cutoff;\n", "test_F2_refusesEachOffSpecValue"),
    ("FR-info path check ignores the receive-library grace", P, "        require(graceEnd == 0, \"simulated: no receive-library grace\");\n", "        graceEnd;\n", "test_F2_refusesEachOffSpecValue"),
    # The structure pass: SET_CONFIG's pin is a plain check again, at queue and at execute (the wave-8 D1 rows that
    # mutated the msg.sig branch and the either-role floor are gone with that code).
    ("G2: SET_CONFIG's pin never checked", S, "                    !isSend && lib != _pinned(SET_RECEIVE_LIBRARY, eid, batch)\n", "                    false && lib != _pinned(SET_RECEIVE_LIBRARY, eid, batch)\n",
     "testFuzz_C2_unpinnedConfigNeverQueuedNorApplied|test_reviewF1_setConfigRefusesAnUnpinnedLibrary"),
    # The structure pass: the two refusals and their lifts; the C14 rows above kept.
    ("REFUSE: a refused payload executes", S, "        if (r.refused) revert PayloadRefused(origin.srcEid, origin.nonce, payloadHash);\n", "",
     "invariant_A_refusedNeverRuns|testFuzz_A_refusedNeverRuns|testFuzz_A_replayRefusedHonestTwinRuns|testFuzz_B_honestArrivesAtAnOccupiedNonce"),
    ("REFUSE: refuse is by hash only (another nonce's replay refused too)", S, "Refusal memory r = refusals[origin.srcEid][origin.nonce][payloadHash];",
     "Refusal memory r = refusals[origin.srcEid][0][payloadHash];",
     "invariant_A_refusedNeverRuns|testFuzz_A_refusedNeverRuns|test_A_refuseNamesExactlyOnePayload"),
    ("REFUSE: refuse records nothing", S, "        refusals[srcEid][nonce][payloadHash].refused = true;\n", "",
     "testFuzz_A_refusedNeverRuns|test_E_authority|invariant_F_liftFreesOnlyItsOwn"),
    ("REFUSE: anyone refuses", S, "    function refuse(uint32 srcEid, bytes32 sender, uint64 nonce, bytes32 payloadHash) external onlyGovernor {",
     "    function refuse(uint32 srcEid, bytes32 sender, uint64 nonce, bytes32 payloadHash) external {", "test_E_authority"),
    ("REFUSE: anyone voids", S, "    function voidPayload(bytes32 payloadHash) external onlyGovernor {", "    function voidPayload(bytes32 payloadHash) external {",
     "test_E_authority"),
    ("REFUSE D: a lifted refusal mints at once", S, "|| r.lifted ||", "||",
     "invariant_D_liftedAlwaysQueues|testFuzz_D_liftedAlwaysQueues|testFuzz_F_liftFreesOnlyItsOwn"),
    ("REFUSE D: an unvoided payload mints at once", S, "|| unvoided[payloadHash]) {", ") {",
     "invariant_D_liftedAlwaysQueues|testFuzz_D_liftedAlwaysQueues|test_D_lateReplaysOfAnUnvoidedPayloadQueue"),
    ("REFUSE D: UNREFUSE does not mark the payload to queue", S, "refusals[eid][nonce][h] = Refusal(false, true);", "refusals[eid][nonce][h] = Refusal(false, false);",
     "invariant_D_liftedAlwaysQueues|testFuzz_D_liftedAlwaysQueues|test_D_unneededUnrefusalOnlyTightens"),
    ("REFUSE F: UNREFUSE also frees the next nonce", S, "refusals[eid][nonce][h] = Refusal(false, true);",
     "refusals[eid][nonce][h] = Refusal(false, true); refusals[eid][nonce + 1][h].refused = false;",
     "invariant_F_liftFreesOnlyItsOwn|testFuzz_F_liftFreesOnlyItsOwn"),
    ("REFUSE F: UNREFUSE also lifts the void", S, "            emit Unrefused(eid, sender, nonce, h);\n", "            emit Unrefused(eid, sender, nonce, h);\n            voided[h] = false;\n",
     "invariant_F_liftFreesOnlyItsOwn|testFuzz_F_liftFreesOnlyItsOwn"),
    ("REFUSE F: UNVOID leaves the void standing", S, "            voided[h] = false;\n            unvoided[h] = true;", "            unvoided[h] = true;",
     "invariant_F_liftFreesOnlyItsOwn|testFuzz_F_liftFreesOnlyItsOwn|test_D_lateReplaysOfAnUnvoidedPayloadQueue"),
    ("REFUSE E: a malformed UNREFUSE accepted at queue", S, "            abi.decode(payload, (uint8, uint32, bytes32, uint64, bytes32)); // any: see UNVOID\n", "",
     "test_E_malformedAndRemovedKindsRefusedAtQueue"),
    ("REFUSE E: cancelClaim reverts on a claim no longer pending", S, "        if (c.state != CLAIM_PENDING) return;\n", "        if (c.state != CLAIM_PENDING) revert BadPayload();\n",
     "testFuzz_E_incidentBatchLands|test_strangerClaimDoesNotRevertTheBatch|testFuzz_batchAlwaysLands"),
    ("REFUSE E: tripBreaker reverts on a tripped path", S, "    function tripBreaker(uint32 srcEid) external onlyGovernor {\n        _trip(",
     "    function tripBreaker(uint32 srcEid) external onlyGovernor {\n        if (breakers[srcEid].tripped) revert BadPayload();\n        _trip(",
     "testFuzz_E_incidentBatchLands|test_noInstantReset"),
    ("W5 L3 kept: RESET_BREAKER accepted on an open path", S, "            if (!paused[eid]) revert PathOpen(eid);\n        } else if (kind == SET_DELAY) {", "        } else if (kind == SET_DELAY) {",
     "test_resetOnAnOpenPathRefused|test_honestClaimResumesAfterTimelockedReset"),
    # Wave 8b L14-L17 (panel 4)
    ("W8b L14 a pause in the execute's own transaction satisfies a lower / shortening", S,
     "        if (held && block.timestamp < pausedSince[e] + REOPEN_GAP) revert PathOpen(e);\n", "",
     "test_inboundLowerKeepsPathClosed96h|test_claimQueuedOpenNotFreedByAOneBlockPause"),
    ("W8b L16 an UNPAUSE queued before the grace lands as it ends", S,
     "            if (_unpauseQueuedAt[id] < receiveGraceUntil[e]) revert GraceRunning(e, receiveGraceUntil[e]);\n", "",
     "test_unpauseQueuedBeforePin_doesNotLandAsGraceEnds|test_unpauseRefusedWhileTheOldLibraryVerifies"),
    ("W8b L17 the path check reads neither tripped nor feeBps", P,
     '        require(!tripped, "simulated: queue breaker not tripped");\n        require(b.feeBps(eid) == 0, "simulated: no bridge fee (LzPaths states none)");\n',
     "", "test_checkRefusesATrippedPathWithAFee"),
]
SUITES = ("{test/unit/{AuditW5Bridge*,AuditW5SetBridge,AuditD1Bridge*,AuditW4Bridge*,AuditW6Bridge*,AuditW6JudgeBridge*,AuditW7JudgeBridge,"
          "Bridge*,W8Bridge*,W8bL14,W8bL14b,W8bL15,W8bL16,W8bL17,LzPaths,LzAggregate,ThreePaths},test/invariant/Bridge*}.t.sol")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("bridge", ROWS, sys.argv[1:], mutlib.solar(SUITES, "solar-d1br-mut"))
