// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ImdBridge} from "../../src/bridge/ImdBridge.sol";
import {LzChains, LzPaths} from "../LzPaths.sol";

interface IEndpointConfigView {
    function getConfig(address oapp, address lib, uint32 eid, uint32 configType) external view returns (bytes memory);
    function receiveLibraryTimeout(address oapp, uint32 eid) external view returns (address lib, uint256 expiry);
}

/// @notice What file B2 (BridgeBatch.path) checks on the SIMULATED bridge after its BATCH applied: every value the BATCH
/// writes, compared to the one source, script/LzPaths.sol (goal audit lzpaths F2: the check used to accept limits 5x the
/// launch values and 20 confirmations from 4663, since it read only that the path existed, was configured and was paused).
/// Peer; both libraries pinned to the local chain's ULN302 pair and configured; enforced options; both limits and windows;
/// paused; the delay settings and no claim cutoff (`cancelledFrom` 0); no receive-library grace at the endpoint (the old
/// library verifies nothing: LzPaths pins grace 0; a review: both were written by the BATCH but not compared); and, as the endpoint holds them, the send-side executor (max message size, executor) and both
/// ULN configs (the local chain's three DVNs sorted, 3 required, no optional DVN, the LOCAL chain's confirmations out and
/// the REMOTE chain's in). A library may report a NIL optional count as set (255) or as resolved (0): both mean none.
library BridgePathCheck {
    function check(ImdBridge b, uint256 localChainId, uint256 remoteChainId, bytes32 peer32) internal view {
        LzChains.Chain memory c = LzChains.byId(localChainId);
        LzChains.Chain memory r = LzChains.byId(remoteChainId);
        LzPaths.Link memory l = LzPaths.link(localChainId, remoteChainId);
        uint32 eid = r.eid;
        require(b.peers(eid) == peer32, "simulated: peer");
        require(b.sendLibrary(eid) == c.sendUln && b.receiveLibrary(eid) == c.receiveUln, "simulated: libraries = LzPaths");
        require(b.configured(c.sendUln, eid) && b.configured(c.receiveUln, eid), "simulated: ULN configs set");
        require(keccak256(b.enforcedOptions(eid)) == keccak256(LzPaths.enforcedOptions(remoteChainId)), "simulated: enforced options");
        (uint256 out_, uint256 in_) =
            localChainId == LzChains.ETHEREUM ? (l.fromEthereum, l.toEthereum) : (l.toEthereum, l.fromEthereum);
        (uint128 ol, uint32 ow,,) = b.outbound(eid);
        (uint128 il, uint32 iw,,) = b.inbound(eid);
        require(ol == out_ && il == in_ && ow == l.window && iw == l.window, "simulated: limits and windows = LzPaths");
        require(b.paused(eid), "simulated: path paused until SET_BRIDGE, the void sweep and file B3");
        (,, uint64 capSD) = b.instantIn(eid);
        (, bool tripped, uint64 breakerSD, uint32 delay, uint40 cutoff) = b.breakers(eid);
        // wave 8b L17: two fields the BATCH does not write but that decide what the opened path does
        require(!tripped, "simulated: queue breaker not tripped");
        require(b.feeBps(eid) == 0, "simulated: no bridge fee (LzPaths states none)");
        require(
            uint256(capSD) * 1e12 == l.instantCap && delay == l.claimDelay && uint256(breakerSD) * 1e12 == l.queueBreaker,
            "simulated: delay settings (instant cap, claim delay, queue breaker)"
        );
        require(cutoff == 0, "simulated: no claim cutoff");
        IEndpointConfigView ep = IEndpointConfigView(address(b.endpoint()));
        (, uint256 graceEnd) = ep.receiveLibraryTimeout(address(b), eid);
        require(graceEnd == 0, "simulated: no receive-library grace");
        LzPaths.ExecutorConfig memory x = abi.decode(ep.getConfig(address(b), c.sendUln, eid, 1), (LzPaths.ExecutorConfig));
        require(x.maxMessageSize == LzPaths.MAX_MESSAGE_SIZE && x.executor == c.executor, "simulated: executor = LzPaths");
        _uln(ep.getConfig(address(b), c.sendUln, eid, 2), c.confirmations, c, "simulated: send ULN config = LzPaths");
        _uln(ep.getConfig(address(b), c.receiveUln, eid, 2), r.confirmations, c, "simulated: receive ULN config = LzPaths");
    }

    function _uln(bytes memory raw, uint64 confirmations, LzChains.Chain memory c, string memory what) private pure {
        LzPaths.UlnConfig memory u = abi.decode(raw, (LzPaths.UlnConfig));
        address[] memory d = LzPaths.sortedDvns(c);
        bool ok = u.confirmations == confirmations && u.requiredDVNCount == 3 && u.requiredDVNs.length == 3
            && (u.optionalDVNCount == LzPaths.NIL || u.optionalDVNCount == 0) && u.optionalDVNThreshold == 0
            && u.optionalDVNs.length == 0;
        for (uint256 i; ok && i < 3; ++i) ok = u.requiredDVNs[i] == d[i];
        require(ok, what);
    }
}
