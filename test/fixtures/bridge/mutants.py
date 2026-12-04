"""Mutation check for the bridge's wave-7 panel-5 fixes (no bridge list existed before; this one covers the lines the wave-7
judge fixes changed, AuditW7JudgeBridge.t.sol + the suites that encode the rules they replaced). Each row applies ONE textual
change to src/bridge/ImdBridge.sol, runs the bridge suites under Solar, and requires a named test to fail. Restores the file
after each row (git checkout), so run it only on COMMITTED source, in a worktree no other build is using:
    python3 -I test/fixtures/bridge/mutants.py
Fresh fuzz / invariant failure dirs per row (as the stable module's list), so no counterexample is replayed into a later row.
An internal review: runs through test/fixtures/mutlib.py (a harness error is an ERROR, exit 1, never a kill; every row
names the test that must fail)."""
import os, sys

S = "src/bridge/ImdBridge.sol"
ROWS = [
    ("W7 M1 DROP is a toggle again (only until 2 closes)", S, ": r.until != 0 && (r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH) ? (bytes32(uint256(1)), uint64(1))", ": r.until == 2 ? (bytes32(uint256(1)), uint64(1))",
     "test_M1_thirdDropKeepsTheNonceClosed|test_M1_dropAfterReleaseStillRefusesTheReplay|test_M1_strangerApplyInFrontDoesNotReopenTheDroppedNonce"),
    ("W7 M1 the specialists' incomplete form (hash 1 or until 2)", S, ": r.until != 0 && (r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH) ? (bytes32(uint256(1)), uint64(1))",
     ": r.until == 2 || r.payloadHash == bytes32(uint256(1)) ? (bytes32(uint256(1)), uint64(1))", "test_M1_dropAfterReleaseStillRefusesTheReplay"),
    ("W7 M1 a DROP closes a never-held nonce too", S, ": r.until != 0 && (r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH) ? (bytes32(uint256(1)), uint64(1))", ": r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH ? (bytes32(uint256(1)), uint64(1))",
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
    ("FR2 a DROP over a NIL-bound hold refuses NIL only again", S, "(r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH)", "r.until < 3",
     "test_FR_nilHoldThenDropLetsTheReplayIn"),
    ("FR2 the NIL term closes any hold (a live non-NIL hold DROPped closes too)", S, "(r.until < 3 || r.payloadHash == NIL_PAYLOAD_HASH)", "(r.until < 3 || r.payloadHash != NIL_PAYLOAD_HASH)",
     'testFuzz_FR_dropNeverLoosensANonce|test_nextHonestMessageAtTheDroppedNonceRuns'),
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
]
SUITES = ("{test/unit/{AuditW5Bridge*,AuditW5SetBridge,AuditD1Bridge*,AuditW4Bridge*,AuditW6Bridge*,AuditW6JudgeBridge*,AuditW7JudgeBridge,"
          "Bridge*,LzPaths,LzAggregate,ThreePaths},test/invariant/BridgeInvariants}.t.sol")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import mutlib  # the shared runner: a harness error is an ERROR (exit 1), never a kill; killed = a named test failed
mutlib.main("bridge", ROWS, sys.argv[1:], mutlib.solar(SUITES, "solar-d1br-mut"))
