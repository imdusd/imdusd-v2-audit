// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice A Chainlink proxy as measured on 4663 (as read on chain): round id = `phase << 64 | round`,
/// rounds start at 1, a round its aggregator never had answers zeros, a phase that does not exist reverts. Rounds are loaded
/// up front and revealed by a cursor (`show`), so a replay advances the feed without rewriting storage.
contract MockPhasedFeed {
    struct Round {
        int192 answer;
        uint64 updatedAt;
    }

    uint8 public decimals;
    uint16 public phaseId = 1;
    bool public broken;
    mapping(uint256 phase => Round[]) internal _rounds; // [0] = round 1
    mapping(uint256 phase => uint256) public shown; // rounds of the phase the proxy has "printed"

    constructor(uint8 dec) {
        decimals = dec;
    }

    /// @notice Print a round now.
    function push(int256 answer) external {
        pushAt(answer, block.timestamp);
    }

    function pushAt(int256 answer, uint256 at) public {
        _rounds[phaseId].push(Round(int192(answer), uint64(at)));
        shown[phaseId] = _rounds[phaseId].length;
    }

    /// @notice Load rounds without revealing them: `packed` = n x (uint32 updatedAt, uint64 answer), big-endian.
    function load(bytes calldata packed) external {
        Round[] storage r = _rounds[phaseId];
        for (uint256 i; i + 12 <= packed.length; i += 12) {
            r.push(Round(int192(uint192(uint64(bytes8(packed[i + 4:i + 12])))), uint64(uint32(bytes4(packed[i:i + 4])))));
        }
    }

    /// @notice Reveal the first `n` rounds of the current phase.
    function show(uint256 n) external {
        require(n <= _rounds[phaseId].length, "show");
        shown[phaseId] = n;
    }

    /// @notice Rewrite a round (a hole: answer 0 and updatedAt 0).
    function setRound(uint256 phase, uint256 n, int256 answer, uint256 at) external {
        _rounds[phase][n - 1] = Round(int192(answer), uint64(at));
    }

    /// @notice The proxy moves to a new aggregator: a new phase with no rounds yet.
    function newPhase() external {
        ++phaseId;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function count(uint256 phase) external view returns (uint256) {
        return shown[phase];
    }

    function latestId() public view returns (uint80) {
        return uint80(uint256(phaseId) << 64 | shown[phaseId]);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "broken");
        return getRoundData(latestId());
    }

    function getRoundData(uint80 id) public view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "broken");
        uint256 phase = uint256(id) >> 64;
        uint256 n = uint64(id);
        require(phase != 0 && phase <= phaseId, "no phase");
        if (n == 0 || n > shown[phase]) return (id, 0, 0, 0, id);
        Round memory r = _rounds[phase][n - 1];
        return (id, r.answer, r.updatedAt, r.updatedAt, id);
    }
}

/// @notice Anything with `decimals()`.
contract MockDecimals {
    uint8 public immutable decimals;

    constructor(uint8 d) {
        decimals = d;
    }
}
