// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";

/// @notice WHAT A CHAIN IS to LayerZero: one description per chain, nothing about any path. Addresses: LayerZero's metadata API
/// (metadata.layerzero-api.com/v1/metadata, V2 deployments and the NON-lzRead DVN entries: the ones ULN302 uses) checked on
/// chain against the endpoint (`eid()`, default send / receive library) and the library's default ULN config.
/// Adding a chain = one more entry here + one Link in LzPaths.
library LzChains {
    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant ROBINHOOD = 4663;
    uint256 internal constant BASE = 8453;

    uint32 internal constant ETHEREUM_EID = 30101;
    uint32 internal constant ROBINHOOD_EID = 30416;
    uint32 internal constant BASE_EID = 30184;

    /// @notice Destination gas for ImdBridge.lzReceive, enforced on every path: without it a sender's own
    /// options set the delivery gas, and an under-funded message waits at the endpoint (retryable, but stuck until someone
    /// pays). MEASURED on the real mainnet EndpointV2 WITH THE REAL ImdUSD (test/fork/AuditW4BridgeEndpoint.t.sol
    /// test_fork_lzReceiveGasRealImdUsd): a path's first message on a token's first mint 192,299 (198,721 once the first
    /// message after SET_BRIDGE also starts the meter and queues); re-measured after the structure pass (the hold
    /// is gone): first message 192,538; first message to a new holder after a lifted refusal (it queues) 145,822; a steady path
    /// to a new holder 124,926, 129,454 after a lifted refusal with the fee-base bucket rolled. On Base's
    /// real EndpointV2: test/fork/BasePaths.fork.t.sol (the same EVM execution gas; wave-6 swarm J6: the file was misnamed here). 250,000 covers all today.
    /// GLAMSTERDAM (EIP-8037/8038 as published, not final: a new slot 22,100 -> 110,020, an update 5,000 -> 12,100) would
    /// make them ~653,175 / 466,072 / 261,703 / 270,447 (estimate from the slots written): 250,000 would NOT cover a path's
    /// first messages nor a steady-path worst case. Raise it (SET_PATH, 48 h) before the fork reaches a chain; a short
    /// message only waits at the endpoint (anyone retries with more gas). A sender's extra options ADD to this.
    uint128 internal constant RECEIVE_GAS = 250_000;

    struct Chain {
        bytes32 name; // the launch config's name (CONFIG=<name>)
        uint256 chainId;
        uint32 eid;
        address endpoint; // EndpointV2
        address sendUln; // SendUln302
        address receiveUln; // ReceiveUln302
        address executor;
        address dvnLzLabs; // the three required DVNs, by operator
        address dvnTwinstake;
        address dvnP2p;
        uint64 confirmations; // blocks of THIS chain the DVNs wait on a message LEAVING it
        uint128 receiveGas; // enforced lzReceive gas of a message ARRIVING here
    }

    error UnknownChain(uint256 chainId);

    /// @notice Every chain imdUSD is on. Ethereum first: the hub of the star (LzPaths).
    function all() internal pure returns (Chain[] memory c) {
        c = new Chain[](3);
        c[0] = ethereum();
        c[1] = robinhood();
        c[2] = base();
    }

    function byId(uint256 chainId) internal pure returns (Chain memory) {
        Chain[] memory c = all();
        for (uint256 i; i < c.length; ++i) {
            if (c[i].chainId == chainId) return c[i];
        }
        revert UnknownChain(chainId);
    }

    function byName(bytes32 name) internal pure returns (Chain memory) {
        Chain[] memory c = all();
        for (uint256 i; i < c.length; ++i) {
            if (c[i].name == name) return c[i];
        }
        revert UnknownChain(0);
    }

    /// @notice 15 confirmations = LayerZero's default for Ethereum sources and ImdBridge's floor.
    function ethereum() internal pure returns (Chain memory c) {
        c = Chain({
            name: "eth",
            chainId: ETHEREUM,
            eid: ETHEREUM_EID,
            endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
            sendUln: 0xbB2Ea70C9E858123480642Cf96acbcCE1372dCe1,
            receiveUln: 0xc02Ab410f0734EFa3F14628780e6e695156024C2,
            executor: 0x173272739Bd7Aa6e4e214714048a9fE699453059,
            dvnLzLabs: 0x589dEDbD617e0CBcB916A9223F4d1300c294236b,
            dvnTwinstake: 0xa59BA433ac34D2927232918Ef5B2eaAfcF130BA5,
            dvnP2p: 0x06559EE34D85a88317Bf0bfE307444116c631b67,
            confirmations: 15,
            receiveGas: RECEIVE_GAS
        });
    }

    /// @notice Robinhood Chain (the IMD OFT's two DVNs on this path + P2P; a 3-DVN decision
    /// 2026-10-31). Confirmations: see ROBINHOOD_CONFIRMATIONS (was 20 = ImdBridge.MIN_CONFIRMATIONS_FROM_OTHER, 2.2 s here).
    function robinhood() internal pure returns (Chain memory c) {
        c = Chain({
            name: "robinhood",
            chainId: ROBINHOOD,
            eid: ROBINHOOD_EID,
            endpoint: 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B,
            sendUln: 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7,
            receiveUln: 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043,
            executor: 0x4208D6E27538189bB48E603D6123A94b8Abe0A0b,
            dvnLzLabs: 0xd01ae6905d48315f7bE10C7330aeCF8360Ef5b12,
            dvnTwinstake: 0x0Ffe02DF012299A370D5dd69298A5826EAcaFdF8,
            dvnP2p: 0x8ed0A851964604BB1b6b1a703F4c8234EE684d76,
            confirmations: ROBINHOOD_CONFIRMATIONS,
            receiveGas: RECEIVE_GAS
        });
    }

    /// @notice Base. Confirmations: see BASE_CONFIRMATIONS.
    function base() internal pure returns (Chain memory c) {
        c = Chain({
            name: "base",
            chainId: BASE,
            eid: BASE_EID,
            endpoint: 0x1a44076050125825900e736c501f859c50fE728c,
            sendUln: 0xB5320B0B3a13cC860893E2Bd79FCd7e13484Dda2,
            receiveUln: 0xc70AB6f32772f59fBfc23889Caf4Ba3376C84bAf,
            executor: 0x2CCA08ae69E0C44b18a57Ab2A87644234dAebaE4,
            dvnLzLabs: 0x9e059a54699a285714207b43B055483E78FAac25,
            dvnTwinstake: 0xcd37CA043f8479064e10635020c65FfC005d36f6,
            dvnP2p: 0x5b6735c66d97479cCD18294fc96B3084EcB2fa3f,
            confirmations: BASE_CONFIRMATIONS,
            receiveGas: RECEIVE_GAS
        });
    }

    /// @notice PROPERTY F (which reorg a mint survives): while Base posts batches and Ethereum finalizes normally, no mint on
    /// Ethereum is verified before the Base block of its burn is FINAL (its batch is in a finalized Ethereum block), so only an
    /// Ethereum finality failure can un-burn it. 9,000 blocks x 0.2 s = 30 min, over the worst of: batch gap on L1 (max 31 L1
    /// blocks = 372 s over 3 days, p99.9 96 s) + L1 finality (2 to 3 epochs, up to 1,152 s) = 1,524 s; the finalized head was
    /// seen to trail the tip by at most 1,249 s (6,248 blocks; 334 samples), 2026-11-25. LayerZero's default for
    /// Base sources (10) and the code floor (20) are 2 and 4 SECONDS here since the 0.2 s blocks (2026-11-05): unsafe head.
    /// It is a COUNT. It stops holding if the batcher stalls for over ~5 min (blocks go on unposted) or the block time drops;
    /// the keeper watches both (bridge-finality-<peer>: the finalized head trails by more than this) and the path's own bounds
    /// (C at once, D, B) are what stand then. Re-measure when Base's block time changes.
    uint64 internal constant BASE_CONFIRMATIONS = 9_000;

    /// @notice PROPERTY F for Robinhood Chain. 4663 is
    /// an Arbitrum Orbit rollup whose PARENT IS ETHEREUM (its SequencerInbox 0xBd0D…ba96 posts batches on mainnet; rollup
    /// 0x23A1…2D94 answers chainId 4663; `l1BlockNumber` in its headers is mainnet's head). While 4663 posts batches and Ethereum
    /// finalizes normally, no mint on Ethereum is verified before the 4663 block of its burn is in a batch inside a FINALIZED
    /// Ethereum block, so only an Ethereum finality failure (or a 4663 rollup fraud the bridge cannot see) can un-burn it.
    /// Measured 2026-11-29: batch gaps on L1 over 7 days p50 4, p99 12, max 27 L1 blocks
    /// (324 s) + L1 finality up to 3 epochs (1,152 s) = 1,476 s; the RPC's `finalized` head trailed the tip by 826 to 1,261 s
    /// (at most 11,025 blocks; 262 samples over 45 min). Blocks come ON DEMAND, at most about one per 0.1 s: the fastest sustained rate seen is 10.08 blocks/s (1,000
    /// blocks never in under 99 s, 20,000 never in under 1,992 s; 13 in one second once). 18,000 blocks at that rate = 1,786 s.
    /// It is a COUNT: it stops holding if the sequencer makes blocks faster (a MaxBlockSpeed under ~0.08 s) or the batcher stalls
    /// over ~5 min more than seen; the keeper's bridge-finality-4663 fires when the finalized head trails by more. Cost: a 4663 ->
    /// Ethereum transfer waits ~30-35 min (longer in quiet hours: blocks are slower then). Ethereum -> 4663 stays 15 (3 min).
    uint64 internal constant ROBINHOOD_CONFIRMATIONS = 18_000;
}

/// @notice WHAT A PATH IS: one Link per chain beside Ethereum, and one generic builder of both sides' ImdBridge payloads. The
/// two sides are mirrored BY CONSTRUCTION: every number of a path comes from one Link (and the two chain descriptions), never
/// typed twice. TOPOLOGY: A STAR. Every chain connects to Ethereum only; any other pair is refused (`NotAPath`), so a failed
/// chain's forged mints reach another chain only through Ethereum's own limits, and adding a chain changes one path there.
library LzPaths {
    /// @notice The launch numbers every path carries (RAISED per path 2026-11-30: limit
    /// 50,000 per 4-day window, instant cap 10,000 a day, breaker 100,000, both directions; claim delay stays 12 h). Per path.
    /// THE LIMIT IN LAYERZERO'S RATELIMITER FORM: what is in flight decays at limit / window, so in any span t at most
    /// limit + limit x t / window passes (a full window at once, then the refill): LIMIT 50,000 with a 4-day WINDOW passes at
    /// most 50,000 at once and 100,000 in any four days (50,000 + 50,000 refilled), which is the breaker. The largest single
    /// transfer is 50,000.
    /// RULE (pinned by test/unit/LzPaths.t.sol, every declared path, both directions): LIMIT x (1 + BREAKER_SPAN / window)
    /// <= the queue breaker, so traffic the limiter accepts can never queue more than the breaker inside the breaker's window
    /// (the limiter refuses at the source first). Into Ethereum over both paths: 30,000 if the Safe acts within 12 h, 280,000 if
    /// nobody acts for 72 h (test/unit/LzAggregate.t.sol; the limit is in neither bound).
    uint256 internal constant LIMIT = 50_000e18;
    uint256 internal constant LIMIT_WINDOW = 4 days;
    /// @notice ImdBridge's breaker window as a span: BREAKER_DAYS (4) UTC day buckets, so queue times at most 4 days apart.
    uint256 internal constant BREAKER_SPAN = 4 days;
    uint256 internal constant INSTANT_CAP = 10_000e18;
    uint256 internal constant CLAIM_DELAY = 12 hours;
    uint256 internal constant QUEUE_BREAKER = 100_000e18;
    uint32 internal constant MAX_MESSAGE_SIZE = 10_000;
    /// @dev optionalDVNCount = NIL: no optional DVNs. 0 would mean "LayerZero's default optional set" (ULN302 merges it), which
    /// ImdBridge refuses (audit wave 4).
    uint8 internal constant NIL = 255;

    /// @notice One chain's path to Ethereum. Limits: the source's outbound = the destination's inbound (a send the far side would
    /// refuse is refused at the source). Delay settings: the INBOUND protection of each side of this path.
    struct Link {
        uint256 chainId; // the chain beside Ethereum
        uint256 toEthereum; // imdUSD per window: that chain's outbound, Ethereum's inbound
        uint256 fromEthereum; // Ethereum's outbound, that chain's inbound
        uint256 window;
        uint256 instantCap;
        uint256 claimDelay;
        uint256 queueBreaker;
    }

    struct UlnConfig {
        uint64 confirmations;
        uint8 requiredDVNCount;
        uint8 optionalDVNCount;
        uint8 optionalDVNThreshold;
        address[] requiredDVNs;
        address[] optionalDVNs;
    }

    struct ExecutorConfig {
        uint32 maxMessageSize;
        address executor;
    }

    error NotAPath(uint256 localChainId, uint256 remoteChainId);

    /// @notice Every path: one Link per chain beside Ethereum.
    function links() internal pure returns (Link[] memory l) {
        l = new Link[](2);
        l[0] = _launch(LzChains.ROBINHOOD);
        l[1] = _launch(LzChains.BASE); // PLACEHOLDERS: governance's
    }

    /// @notice The path between two chains. Exactly one of them must be Ethereum, and the other must have a Link.
    function link(uint256 localChainId, uint256 remoteChainId) internal pure returns (Link memory) {
        if ((localChainId == LzChains.ETHEREUM) == (remoteChainId == LzChains.ETHEREUM)) revert NotAPath(localChainId, remoteChainId);
        uint256 spoke = localChainId == LzChains.ETHEREUM ? remoteChainId : localChainId;
        Link[] memory l = links();
        for (uint256 i; i < l.length; ++i) {
            if (l[i].chainId == spoke) return l[i];
        }
        revert NotAPath(localChainId, remoteChainId);
    }

    /// @notice The remote chains of `localChainId` (Ethereum: every Link; a spoke: Ethereum).
    function remotes(uint256 localChainId) internal pure returns (uint256[] memory r) {
        Link[] memory l = links();
        if (localChainId == LzChains.ETHEREUM) {
            r = new uint256[](l.length);
            for (uint256 i; i < l.length; ++i) r[i] = l[i].chainId;
            return r;
        }
        link(localChainId, LzChains.ETHEREUM); // reverts for a chain with no Link
        r = new uint256[](1);
        r[0] = LzChains.ETHEREUM;
    }

    /// @notice One side's whole launch BATCH for one path: SET_PATH, the delay settings, both library pins, then the executor +
    /// DVN config on the pinned libraries (one 48h window). `peer` = the far ImdBridge as bytes32.
    function launchBatch(uint256 localChainId, uint256 remoteChainId, bytes32 peer) internal pure returns (bytes memory) {
        return batchWith(localChainId, remoteChainId, setPath(localChainId, remoteChainId, peer));
    }

    /// @notice The same with a SET_PATH item of the caller's (tests).
    function batchWith(uint256 localChainId, uint256 remoteChainId, bytes memory path) internal pure returns (bytes memory) {
        return abi.encode(uint8(6), batchItems(localChainId, remoteChainId, path));
    }

    /// @notice The six items, in order (a file opening several paths in one proposal concatenates them).
    function batchItems(uint256 localChainId, uint256 remoteChainId, bytes memory path) internal pure returns (bytes[] memory items) {
        items = new bytes[](6);
        items[0] = path;
        items[1] = delaySettings(localChainId, remoteChainId);
        (items[2], items[3]) = libraries(localChainId, remoteChainId);
        (items[4], items[5]) = config(localChainId, remoteChainId);
    }

    /// @notice ImdBridge.SET_PATH on `localChainId`'s bridge for `remoteChainId`.
    function setPath(uint256 localChainId, uint256 remoteChainId, bytes32 peer) internal pure returns (bytes memory) {
        Link memory l = link(localChainId, remoteChainId);
        (uint256 out_, uint256 in_) =
            localChainId == LzChains.ETHEREUM ? (l.fromEthereum, l.toEthereum) : (l.toEthereum, l.fromEthereum);
        return abi.encode(
            uint8(1), LzChains.byId(remoteChainId).eid, peer, out_, l.window, in_, l.window, enforcedOptions(remoteChainId)
        );
    }

    /// @notice ImdBridge.SET_DELAY for the path from `remoteChainId`, at the launch values (the bridge also writes its DEFAULT_*
    /// at a path's first SET_PATH; a rule test pins them equal). Governable afterwards: loosening through the
    /// 48h timelock, tightening instantly. No cutoff.
    function delaySettings(uint256 localChainId, uint256 remoteChainId) internal pure returns (bytes memory) {
        Link memory l = link(localChainId, remoteChainId);
        return abi.encode(
            uint8(15), LzChains.byId(remoteChainId).eid, l.instantCap, l.claimDelay, l.queueBreaker, uint256(0)
        );
    }

    /// @notice The items that PIN the local send and receive library for the path (review F1): without them the OApp follows
    /// LayerZero's default library, and a default move would put it where it has no DVN config. Grace 0.
    function libraries(uint256 localChainId, uint256 remoteChainId) internal pure returns (bytes memory send_, bytes memory receive_) {
        link(localChainId, remoteChainId);
        LzChains.Chain memory c = LzChains.byId(localChainId);
        uint32 eid = LzChains.byId(remoteChainId).eid;
        send_ = abi.encode(uint8(3), eid, c.sendUln);
        receive_ = abi.encode(uint8(4), eid, c.receiveUln, uint256(0));
    }

    /// @notice Executor + ULN config on the send library, ULN config on the receive library: the local chain's three DVNs, sorted,
    /// NIL optional; the LOCAL chain's confirmations out, the REMOTE chain's in.
    function config(uint256 localChainId, uint256 remoteChainId) internal pure returns (bytes memory send_, bytes memory receive_) {
        link(localChainId, remoteChainId);
        LzChains.Chain memory c = LzChains.byId(localChainId);
        LzChains.Chain memory r = LzChains.byId(remoteChainId);
        address[] memory dvns = sortedDvns(c);
        SetConfigParam[] memory sp = new SetConfigParam[](2);
        sp[0] = SetConfigParam(r.eid, 1, abi.encode(ExecutorConfig(MAX_MESSAGE_SIZE, c.executor)));
        sp[1] = SetConfigParam(r.eid, 2, abi.encode(UlnConfig(c.confirmations, 3, NIL, 0, dvns, new address[](0))));
        send_ = abi.encode(uint8(2), c.sendUln, sp);
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(r.eid, 2, abi.encode(UlnConfig(r.confirmations, 3, NIL, 0, dvns, new address[](0))));
        receive_ = abi.encode(uint8(2), c.receiveUln, rp);
    }

    /// @notice The enforced options of a path TO `remoteChainId`: one type-3 executor lzReceive option (OptionsBuilder
    /// .addExecutorLzReceiveOption: TYPE_3, worker 1 = executor, size 17, option 1 = LZRECEIVE, uint128 gas; no native value).
    function enforcedOptions(uint256 remoteChainId) internal pure returns (bytes memory) {
        return abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), LzChains.byId(remoteChainId).receiveGas);
    }

    /// @notice A chain's three DVNs in ascending order (ULN302's rule).
    function sortedDvns(LzChains.Chain memory c) internal pure returns (address[] memory d) {
        d = new address[](3);
        (d[0], d[1], d[2]) = (c.dvnLzLabs, c.dvnTwinstake, c.dvnP2p);
        if (d[0] > d[1]) (d[0], d[1]) = (d[1], d[0]);
        if (d[1] > d[2]) (d[1], d[2]) = (d[2], d[1]);
        if (d[0] > d[1]) (d[0], d[1]) = (d[1], d[0]);
    }

    function _launch(uint256 chainId) private pure returns (Link memory) {
        return Link(chainId, LIMIT, LIMIT, LIMIT_WINDOW, INSTANT_CAP, CLAIM_DELAY, QUEUE_BREAKER);
    }
}
