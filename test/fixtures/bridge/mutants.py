"""Mutation check for the bridge's wave-7 panel-5 fixes (no bridge list existed before; this one covers the lines the wave-7
judge fixes changed, AuditW7JudgeBridge.t.sol + the suites that encode the rules they replaced). Each row applies ONE textual
change to src/bridge/ImdBridge.sol, runs the bridge suites under Solar, and requires a named test to fail. Restores the file
after each row (git checkout), so run it only on COMMITTED source, in a worktree no other build is using. Goal audit, the bridge fixes
rewrote the W7 M1 / FR2 rows onto the new RELEASE expression (a DROP closes any held record; the FR2 row "the NIL
term closes any hold" is now the rule itself, so it is gone) and added the GOAL rows (each fix, its regression test), three of
them on script/launch/BridgePathCheck.sol:
    python3 -I test/fixtures/bridge/mutants.py
Fresh fuzz / invariant failure dirs per row (as the stable module's list), so no counterexample is replayed into a later row.
An internal review: runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1, never a kill; every row
names the test that must fail)."""
import os, sys

S = "src/bridge/ImdBridge.sol"
NEWREL = ": r.until != 0 ? (bytes32(uint256(1)), uint64(1)) : (bytes32(0), uint64(2));"
P = "script/launch/BridgePathCheck.sol"
ROWS = [
    # The RELEASE expression as fixed by goal audit hold-drop F1 (DROP closes any held record); the W7 M1 / FR2 rows on it.
    ("W7 M1 DROP is a toggle again (only until 2 closes)", S, NEWREL, ": r.until == 2 ? (bytes32(uint256(1)), uint64(1)) : (r.payloadHash, uint64(2));",
     "test_M1_thirdDropKeepsTheNonceClosed|test_M1_dropAfterReleaseStillRefusesTheReplay|test_M1_strangerApplyInFrontDoesNotReopenTheDroppedNonce"),
    ("W7 M1 a DROP closes a never-held nonce too", S, NEWREL, ": true ? (bytes32(uint256(1)), uint64(1)) : (bytes32(0), uint64(2));",
     "test_M1_dropOnANeverHeldNonceLetsTheHonestMessageRun"),
    ("W7 C14 no gate on a shortening", S, "            if (delay < b.delay && !paused[eid]) revert PathOpen(eid);\n", "",
     "test_C14_shorterDelayAtTheForgersMoment"),
    ("W7 C14 the gate refuses a paused path too", S, "if (delay < b.delay && !paused[eid]) revert PathOpen(eid);", "if (delay < b.delay) revert PathOpen(eid);",
     "test_C14_shorteningOnAPausedPathReopensInOneBatch|test_C14_shorteningAloneOnAPausedPathApplies"),
    ("W7 C14 the gate refuses an unchanged delay", S, "if (delay < b.delay && !paused[eid]) revert PathOpen(eid);", "if (delay <= b.delay && !paused[eid]) revert PathOpen(eid);",
     "test_C14_unchangedOrLongerDelayNeedsNoPause"),
    ("W7 L5 hold skips a NIL hash", S, "if (sender == bytes32(0) || stored == bytes32(0)) return;", "if (sender == bytes32(0) || stored == bytes32(0) || stored == NIL_PAYLOAD_HASH) return;",
     "test_L5_holdOverANilFlip"),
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
    ("FR2 a DROP over a NIL-bound hold refuses NIL only again", S, NEWREL,
     ": r.until != 0 && r.payloadHash != NIL_PAYLOAD_HASH ? (bytes32(uint256(1)), uint64(1)) : (r.payloadHash, uint64(2));",
     "test_FR_nilHoldThenDropLetsTheReplayIn|test_nilFront_dropCloses"),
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
    ("S12 instant cap ignored", S, "if (used + amount > capSD * CONVERSION || until != 0 || unvoided[payloadHash]) {", "if (until != 0 || unvoided[payloadHash]) {", "invariant_unblockedPacketWithinTheRate|testFuzz_anyOrderWithinTheRate"),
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
    ("S12 void: a voided payload executes", S, "        if (voided[payloadHash]) revert PayloadVoided(payloadHash);\n", "", "invariant_voidedNeverExecutes|test_H1_heldForgeryDoesNotExecuteAndAVoidKeepsItDead"),
    ("S12 peer: any sender on a peered path", S, "if (peer == bytes32(0) || peer != origin.sender) revert OnlyPeer(origin.srcEid, origin.sender);", "if (peer == bytes32(0)) revert OnlyPeer(origin.srcEid, origin.sender);", "test_onlyEndpointAndPeer"),
    ("S12 endpoint: anyone calls lzReceive", S, "        if (msg.sender != address(endpoint)) revert OnlyEndpoint();\n", "", "test_onlyEndpointAndPeer"),
    ("S12 pause: a paused path receives", S, "        if (paused[origin.srcEid]) revert PathPaused(origin.srcEid);\n", "", "test_pauseIsFastUnpauseIsSlow"),
    ("S12 pause: a paused path sends", S, "        if (paused[p.dstEid]) revert PathPaused(p.dstEid);\n", "", "test_pauseIsFastUnpauseIsSlow"),
    ("S12 fee: the destination fee is burned, not minted to the Treasury", S, "            minterBurner.mint(treasury, amount - delivered);\n", "", "test_feeMintedToTreasuryAndSupplyHolds|testFuzz_feeSplitIsExact"),
    ("S12 confirmations: no floor", S, "if (u.confirmations < floor_ || u.confirmations == type(uint64).max) revert WeakConfig(6);", "if (u.confirmations == type(uint64).max) revert WeakConfig(6); floor_;", "test_reviewF2_refusesConfirmationsBelowTheSourceFloor"),
    ("S12 confirmations: Ethereum's floor for every source", S, "uint64 floor_ = fromEthereum ? MIN_CONFIRMATIONS_FROM_ETHEREUM : MIN_CONFIRMATIONS_FROM_OTHER;", "uint64 floor_ = MIN_CONFIRMATIONS_FROM_ETHEREUM; fromEthereum;", "test_reviewF2_refusesConfirmationsBelowTheSourceFloor"),
    ("S12 SET_BRIDGE twice (one-time rule)", "src/ImdUSD.sol", "        if (checkBridge(bridge_) != address(0)) revert AlreadySet();", "        checkBridge(bridge_);", "test_correctlyWiredBridgeAccepted|test_noOwnerAndOnlyTheTimelockMakesItAMinter"),
    ("S12 chain line: a borrow past the chain's line", "src/LedgerBase.sol", "        if (capped && total > line) revert ChainLineExceeded();", "", "invariant_chainLineHeld|test_chainLineCapsTheSumOfTypes"),
    # Goal audit, the bridge fixes: each fix's line(s), killed by its regression test.
    ("GOAL hold-drop F1: a DROP over a live hold refuses only the held hash again (pre-fix)", S, NEWREL,
     ": r.until != 0 && (r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH) ? (bytes32(uint256(1)), uint64(1)) : (r.payloadHash, uint64(2));",
     "test_junkFront_dropCloses|test_oneFront_dropCloses|testFuzz_dropOverAnyHeldHashCloses|test_nextHonestMessageAtTheDroppedNonceNeedsARelease"),
    ("GOAL BIA-F1: an endpoint refusal reverts the apply again", S, "            if (!ok && ret.length == 0) revert InfeasibleEndpointAct();\n", "            require(ok);\n",
     "test_GTP1_duplicateEndpointItemsApply|test_infeasibleBurnAppliesAsANoOp|test_infeasibleSkipAppliesAsANoOp"),
    # goal audit 2 M08-F1 / M08-F2: out of gas is never a refusal; RELEASE(h) accepted on a never-held nonce
    ("GOAL2 M08-F1: a starved endpoint call lands as a no-op again", S, "            if (!ok && ret.length == 0) revert InfeasibleEndpointAct();\n", "",
     "test_starvedEndpointActReverts|testFuzz_M08F1_endpointActLandsOrRevertsAtEveryGasLimit"),
    ("GOAL2 M08-F1: only a fixed gas floor (the rule before the fix)", S, "            (bool ok, bytes memory ret) = address(endpoint).call(c);\n            if (!ok && ret.length == 0) revert InfeasibleEndpointAct();\n",
     "            if (gasleft() < 400_000) revert InfeasibleEndpointAct();\n            (bool ok,) = address(endpoint).call(c);\n",
     "testFuzz_M08F1_endpointActLandsOrRevertsAtEveryGasLimit"),
    ("GOAL2 M08-F2: RELEASE(h) needs a landed hold at propose again", S, "            (,,,, bytes32 h) = abi.decode(payload, (uint8, uint32, bytes32, uint64, bytes32));\n",
     "            (, uint32 eid, bytes32 sender, uint64 nonce, bytes32 h) = abi.decode(payload, (uint8, uint32, bytes32, uint64, bytes32));\n            if (h != 0 && holds[eid][sender][nonce].until == 0) revert BadPayload();\n",
     "test_M08F2_releaseBatchLandsAfterAStrangersExecute|testFuzz_M08F2_releaseBatchLandsInEveryOrder|test_H3_releaseRefusedForANonceNeverHeld"),
    ("GOAL2 M08-F2: a NIL release accepted", S, "            if (h == NIL_PAYLOAD_HASH) revert BadPayload();\n", "",
     "test_H3_releaseRefusedForANonceNeverHeld"),
    ("GOAL BIA-F1: NILIFY / BURN refused by the endpoint no longer void the hash", S, "                voided[h] = true;\n", "",
     "test_infeasibleBurnAppliesAsANoOp|testFuzz_F1_endpointActBatchLands"),
    ("GOAL BIA-F1: a live-payload BURN accepted on an open path", S, "            if (!paused[eid] && (kind == ENDPOINT_NILIFY || h != NIL_PAYLOAD_HASH)) revert PathOpen(eid);\n", "",
     "test_reviewF3_timelockedBurnAndSkipOnlyOnAPausedPath"),
    ("GOAL BIA-F1: propose checks SKIP against endpoint state again", S, "            (, uint32 eid) = abi.decode(payload, (uint8, uint32));\n            if (eid == 0 || eid == localEid) revert BadPayload();\n            if (!paused[eid]) revert PathOpen(eid);\n",
     "            (, uint32 eid, bytes32 sender, uint64 nonce) = abi.decode(payload, (uint8, uint32, bytes32, uint64));\n            if (eid == 0 || eid == localEid) revert BadPayload();\n            if (!paused[eid]) revert PathOpen(eid);\n            if (nonce != endpoint.inboundNonce(address(this), eid, sender) + 1) revert InfeasibleEndpointAct();\n",
     "testFuzz_F1_endpointActBatchLands|test_infeasibleSkipAppliesAsANoOp"),
    ("GOAL BIA-F2: a stale reset refused at proposal again", S, " && msg.sig != this.propose.selector)) revert BadPayload();", ")) revert BadPayload();",
     "testFuzz_F2_resetReproposalLands|test_noInstantReset"),
    ("GOAL BIA-F2: a reset of a future trip accepted (parked)", S, "if (trip > b.trips || (b.tripped", "if ((b.tripped",
     "test_noInstantReset"),
    ("GOAL BIA-F2: the apply resets whatever trip stands", S, "            if (!b.tripped || b.trips != trip) return;\n", "            if (!b.tripped) return;\n",
     "test_F2_resetInABatchNeverReleasesATripTheBatchMade"),
    ("GOAL BIA-F2: UNVOID refused unless voided again", S, "            // any hash (goal audit BIA-F2): see UNVOID\n",
     "            (, bytes32 h0) = abi.decode(payload, (uint8, bytes32));\n            if (!voided[h0]) revert BadPayload();\n",
     "test_F2_unvoidReproposalLands|testFuzz_reproposalAfterAStrangerApplyLands"),
    ("GOAL BIA class: re-pinning the send library calls the endpoint (LZ_SameValue)", S, "            if (lib == sendLibrary[eid]) return; // already pinned: a no-op (see _check)\n", "",
     "test_samePinAppliesAsANoOp"),
    ("GOAL BIA class: re-pinning the receive library calls the endpoint (LZ_SameValue)", S, "            if (lib == receiveLibrary[eid]) return; // already pinned: a no-op, grace untouched (see _check)\n", "",
     "test_samePinAppliesAsANoOp|test_reproposedPinAfterAStrangerApplyLands"),
    ("GOAL BIA class: GraceRunning refused at proposal again", S, "if (block.number < receiveGraceUntil[eid] && msg.sig != this.propose.selector)", "if (block.number < receiveGraceUntil[eid])",
     "test_unpauseRefusedWhileTheOldLibraryVerifies"),
    ("GOAL BIA class: GraceRunning never checked", S, "if (block.number < receiveGraceUntil[eid] && msg.sig != this.propose.selector)", "if (false)",
     "test_unpauseRefusedWhileTheOldLibraryVerifies"),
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
    ("FR-info ENDPOINT_SKIP decodes only (kind, eid) at propose", S, "            (, uint32 eid,,) = abi.decode(payload, (uint8, uint32, bytes32, uint64));\n            if (eid == 0 || eid == localEid) revert BadPayload();\n            if (!paused[eid]) revert PathOpen(eid);",
     "            (, uint32 eid) = abi.decode(payload, (uint8, uint32));\n            if (eid == 0 || eid == localEid) revert BadPayload();\n            if (!paused[eid]) revert PathOpen(eid);", "test_malformedSkipRefusedAtPropose"),
    ("FR-info path check ignores the claim cutoff", P, "        require(cutoff == 0, \"simulated: no claim cutoff\");\n", "        cutoff;\n", "test_F2_refusesEachOffSpecValue"),
    ("FR-info path check ignores the receive-library grace", P, "        require(graceEnd == 0, \"simulated: no receive-library grace\");\n", "        graceEnd;\n", "test_F2_refusesEachOffSpecValue"),
]
SUITES = ("{test/unit/{AuditW5Bridge*,AuditW5SetBridge,AuditD1Bridge*,AuditW4Bridge*,AuditW6Bridge*,AuditW6JudgeBridge*,AuditW7JudgeBridge,"
          "Bridge*,Goal2Bridge,LzPaths,LzAggregate,ThreePaths},test/invariant/BridgeInvariants}.t.sol")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("bridge", ROWS, sys.argv[1:], mutlib.solar(SUITES, "solar-d1br-mut"))
