// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {SetConfigParam} from "layerzero-v2/protocol/interfaces/IMessageLibManager.sol";

/// @notice FROZEN COPY of the hand-written Ethereum-4663 bridge payload builder (script/DeployConfig.sol RobinhoodConfig before
/// the generic builder replaced it, the code every earlier audit of the bridge files read), verbatim but for this header and the four constants it used.
/// It exists only as the golden side of test/unit/LzPaths.t.sol: the generic builder (script/LzPaths.sol) must produce these
/// bytes. Never edit it to make a test pass: a deliberate change of the 4663 path is listed, word by word, in the golden test
/// (testFuzz_goldenEthereum4663), which checks that nothing else moved.
library GoldenRobinhoodPath {
    uint32 internal constant EID = 30416;
    uint32 internal constant MAINNET_EID = 30101;
    uint256 internal constant OUT_LIMIT = 50_000e18;
    uint256 internal constant IN_LIMIT = 50_000e18;
    uint256 internal constant LIMIT_WINDOW = 1 days;

    // ---- LayerZero libraries and the DVN SET (the IMD OFT's two DVNs on this path + P2P, 3 required =
    // ImdBridge.MIN_REQUIRED_DVNS; P2P serves both chains (LayerZero metadata, V2, dstConfig
    // set both ways, checked 2026-10-31) and is neither LayerZero nor the USDG issuer (Paxos). The endpoint's defaults are a
    // dead DVN for a new OApp, so a path needs its own config before it sends).
    address internal constant SEND_ULN = 0xC39161c743D0307EB9BCc9FEF03eeb9Dc4802de7;
    address internal constant RECEIVE_ULN = 0xe1844c5D63a9543023008D332Bd3d2e6f1FE1043;
    address internal constant LZ_EXECUTOR = 0x4208D6E27538189bB48E603D6123A94b8Abe0A0b;
    address internal constant DVN_TWINSTAKE = 0x0Ffe02DF012299A370D5dd69298A5826EAcaFdF8; // sorted ascending
    address internal constant DVN_P2P = 0x8ed0A851964604BB1b6b1a703F4c8234EE684d76;
    address internal constant DVN_LZ_LABS = 0xd01ae6905d48315f7bE10C7330aeCF8360Ef5b12;
    address internal constant M_SEND_ULN = 0xbB2Ea70C9E858123480642Cf96acbcCE1372dCe1;
    address internal constant M_RECEIVE_ULN = 0xc02Ab410f0734EFa3F14628780e6e695156024C2;
    address internal constant M_LZ_EXECUTOR = 0x173272739Bd7Aa6e4e214714048a9fE699453059;
    address internal constant M_DVN_P2P = 0x06559EE34D85a88317Bf0bfE307444116c631b67; // sorted ascending
    address internal constant M_DVN_LZ_LABS = 0x589dEDbD617e0CBcB916A9223F4d1300c294236b;
    address internal constant M_DVN_TWINSTAKE = 0xa59BA433ac34D2927232918Ef5B2eaAfcF130BA5;
    // 4663 -> mainnet: 20 (ImdBridge.MIN_CONFIRMATIONS_FROM_OTHER, LayerZero's Arbitrum-family default). The IMD
    // OFT uses 5 (~1-2 s of sequencer soft confirmations), which the bridge now refuses.
    uint64 internal constant CONF_FROM_4663 = 20;
    uint64 internal constant CONF_FROM_MAINNET = 15; // mainnet -> 4663
    /// @dev optionalDVNCount = NIL: no optional DVNs. 0 would mean "LayerZero's default optional set" (ULN302 merges it), which
    /// ImdBridge refuses (audit wave 4).
    uint8 internal constant NIL = 255;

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

    /// @notice ImdBridge BATCH items for 4663's side of the mainnet path: executor + DVNs on the send library, DVNs on the
    /// receive library. Append to the SET_PATH item in one BATCH proposal (one 48h window).
    function lzConfig4663() internal pure returns (bytes memory send_, bytes memory receive_) {
        (send_, receive_) = _lzConfig(
            MAINNET_EID,
            SEND_ULN,
            RECEIVE_ULN,
            LZ_EXECUTOR,
            [DVN_TWINSTAKE, DVN_P2P, DVN_LZ_LABS],
            CONF_FROM_4663,
            CONF_FROM_MAINNET
        );
    }

    /// @notice The same for mainnet's ImdBridge on its 4663 path.
    function lzConfigMainnet() internal pure returns (bytes memory send_, bytes memory receive_) {
        (send_, receive_) = _lzConfig(
            EID,
            M_SEND_ULN,
            M_RECEIVE_ULN,
            M_LZ_EXECUTOR,
            [M_DVN_P2P, M_DVN_LZ_LABS, M_DVN_TWINSTAKE],
            CONF_FROM_MAINNET,
            CONF_FROM_4663
        );
    }

    /// @notice ImdBridge BATCH items that PIN 4663's send and receive library for the mainnet path: without them
    /// the OApp follows LayerZero's default library, and a default move would put it where it has no DVN config. Grace 0.
    function lzLibraries4663() internal pure returns (bytes memory send_, bytes memory receive_) {
        send_ = abi.encode(uint8(3), MAINNET_EID, SEND_ULN);
        receive_ = abi.encode(uint8(4), MAINNET_EID, RECEIVE_ULN, uint256(0));
    }

    /// @notice The same pins on mainnet's ImdBridge for its 4663 path.
    function lzLibrariesMainnet() internal pure returns (bytes memory send_, bytes memory receive_) {
        send_ = abi.encode(uint8(3), EID, M_SEND_ULN);
        receive_ = abi.encode(uint8(4), EID, M_RECEIVE_ULN, uint256(0));
    }

    /// @notice The inbound delay settings both paths launch with, set per path by ImdBridge.SET_DELAY
    /// (kind 15) in the launch BATCH; the bridge also writes the same values at a path's first SET_PATH (its DEFAULT_*), so a
    /// rule test pins these to them. Governable afterwards: loosening through the 48h timelock, tightening
    /// instantly (`tighten`, which also takes the bulk-cancel cutoff); no bound on the cap and the breaker, the delay within [1 h, 7 days].
    /// INSTANT_CAP: most imdUSD a path mints at once per day (decaying); a larger message, or one past what is left, waits.
    uint256 internal constant INSTANT_CAP = 5_000e18;
    /// CLAIM_DELAY: how long a queued transfer waits before anyone may claim it: the Safe's window to pause or cancel.
    uint256 internal constant CLAIM_DELAY = 12 hours;
    /// QUEUE_BREAKER: most imdUSD a path may queue in 4 UTC days before its claims stop until a timelocked RESET_BREAKER
    /// (50,000 for whales: with no human action a 72 h weekend can lose 4 x 5,000 + 50,000 = 70,000, above the
    /// 30,000 chain line, accepted; the line holds when the Safe acts within CLAIM_DELAY: 5,000 + 2,500 = 7,500).
    uint256 internal constant QUEUE_BREAKER = 50_000e18;

    /// @notice ImdBridge.SET_DELAY for the path from `srcEid`, at the launch values.
    function delaySettings(uint32 srcEid) internal pure returns (bytes memory) {
        return abi.encode(uint8(15), srcEid, INSTANT_CAP, CLAIM_DELAY, QUEUE_BREAKER, uint256(0), uint256(0)); // no cutoff; version 0: a fresh path
    }

    /// @notice 4663's whole launch BATCH for the mainnet path: SET_PATH, the delay settings, both library pins, then the
    /// executor + DVN config on the pinned libraries (one 48h window). `path` = `mainnetPath(...)`.
    function launchBatch4663(bytes memory path) internal pure returns (bytes memory) {
        (bytes memory sl, bytes memory rl) = lzLibraries4663();
        (bytes memory sc, bytes memory rc) = lzConfig4663();
        return _batch6(path, delaySettings(MAINNET_EID), sl, rl, sc, rc);
    }

    /// @notice Mainnet's launch BATCH for the 4663 path. `path` = `robinhoodPathOnMainnet(...)`.
    function launchBatchMainnet(bytes memory path) internal pure returns (bytes memory) {
        (bytes memory sl, bytes memory rl) = lzLibrariesMainnet();
        (bytes memory sc, bytes memory rc) = lzConfigMainnet();
        return _batch6(path, delaySettings(EID), sl, rl, sc, rc);
    }

    function _batch6(bytes memory a, bytes memory f, bytes memory b, bytes memory c, bytes memory d, bytes memory e)
        private
        pure
        returns (bytes memory)
    {
        bytes[] memory items = new bytes[](6);
        (items[0], items[1], items[2], items[3], items[4], items[5]) = (a, f, b, c, d, e);
        return abi.encode(uint8(6), items);
    }

    function _lzConfig(
        uint32 remote,
        address sendLib,
        address receiveLib,
        address executor,
        address[3] memory sorted,
        uint64 sendConf,
        uint64 receiveConf
    ) private pure returns (bytes memory send_, bytes memory receive_) {
        address[] memory dvns = new address[](3);
        (dvns[0], dvns[1], dvns[2]) = (sorted[0], sorted[1], sorted[2]);
        SetConfigParam[] memory sp = new SetConfigParam[](2);
        sp[0] = SetConfigParam(remote, 1, abi.encode(ExecutorConfig(10_000, executor)));
        sp[1] = SetConfigParam(remote, 2, abi.encode(UlnConfig(sendConf, 3, NIL, 0, dvns, new address[](0))));
        send_ = abi.encode(uint8(2), sendLib, sp);
        SetConfigParam[] memory rp = new SetConfigParam[](1);
        rp[0] = SetConfigParam(remote, 2, abi.encode(UlnConfig(receiveConf, 3, NIL, 0, dvns, new address[](0))));
        receive_ = abi.encode(uint8(2), receiveLib, rp);
    }

    /// @notice Destination gas for ImdBridge.lzReceive, enforced on both paths: without it a sender's own
    /// options set the delivery gas, and an under-funded message waits at the endpoint (retryable, but stuck until someone
    /// pays). MEASURED on the real mainnet EndpointV2 WITH THE REAL ImdUSD (test/fork/AuditW4BridgeEndpoint.t.sol
    /// test_fork_lzReceiveGasRealImdUsd; re-measured on the audited code after the instant meter + governable delay: the earlier
    /// 155,179 / 163,815 used a two-slot stub token): a path's first message on a token's first mint 192,299; first message to
    /// a new holder after an expired hold 166,812; a steady path to a new holder 124,083, 132,827 after an expired hold with
    /// the fee-base bucket rolled. 250,000 covers all today.
    /// GLAMSTERDAM (EIP-8037/8038 as published, not final: a new slot 22,100 -> 110,020, an update 5,000 -> 12,100) would
    /// make them ~653,175 / 466,072 / 261,703 / 270,447 (estimate from the slots written): 250,000 would NOT cover a path's
    /// first messages nor a steady-path worst case. Raise it (SET_PATH, 48 h) before the fork; a short message only waits at
    /// the endpoint (anyone retries with more gas). The 4663 side runs the same code (ArbOS meters EVM execution like L1).
    /// A sender's extra options ADD to this.
    uint128 internal constant LZ_RECEIVE_GAS = 250_000;

    /// @notice The enforced options for SET_PATH: one type-3 executor lzReceive option (OptionsBuilder.addExecutorLzReceiveOption:
    /// TYPE_3, worker 1 = executor, size 17, option 1 = LZRECEIVE, uint128 gas; no native value).
    function enforcedOptions() internal pure returns (bytes memory) {
        return abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), LZ_RECEIVE_GAS);
    }

    /// @notice The Safe's ImdBridge.SET_PATH payload for the 4663 -> mainnet path (after SET_BRIDGE on both chains), with the
    /// enforced delivery gas.
    function mainnetPath(bytes32 mainnetPeer) internal pure returns (bytes memory) {
        return abi.encode(uint8(1), MAINNET_EID, mainnetPeer, OUT_LIMIT, LIMIT_WINDOW, IN_LIMIT, LIMIT_WINDOW, enforcedOptions());
    }

    /// @notice The mirror on mainnet's bridge: out = 4663's in, in = 4663's out (a forged 4663 message mints at most that).
    function robinhoodPathOnMainnet(bytes32 robinhoodPeer) internal pure returns (bytes memory) {
        return abi.encode(uint8(1), EID, robinhoodPeer, IN_LIMIT, LIMIT_WINDOW, OUT_LIMIT, LIMIT_WINDOW, enforcedOptions());
    }
}
