// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IFeed} from "../../src/interfaces/IFeed.sol";
import {ChainlinkFeed} from "../../src/feeds/ChainlinkFeed.sol";
import {ProductFeed} from "../../src/feeds/ProductFeed.sol";
import {RateFeed} from "../../src/feeds/RateFeed.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {DeployTypes} from "../DeployConfig.sol";
import {DeployBase} from "./DeployBase.sol";

/// @notice Stage 2, the feeds: every node of `cfg.feeds`, in node order (a node only uses earlier nodes).
abstract contract StageFeeds is DeployBase {
    function _stageFeeds(DeployTypes.Config memory cfg, Deployed memory d) internal {
        d.feeds = new IFeed[](cfg.feeds.length);
        for (uint256 i; i < cfg.feeds.length; ++i) {
            uint256 g = gasleft();
            d.feeds[i] = _feed(cfg.feeds[i], d.feeds, i);
            if (cfg.feeds[i].kind != DeployTypes.EXISTING) _rec("feed node", g, _initLen(cfg.feeds[i].kind));
        }
    }

    /// @dev The node's init code (creation code + a bound on its constructor arguments) for the gas log's calldata term
    /// (audit wave 1: a flat 3,000 B under-counted the swarm leaves, whose question constants make them 11-13 KB).
    function _initLen(uint8 kind) internal pure returns (uint256 len) {
        if (kind == DeployTypes.CHAINLINK) len = type(ChainlinkFeed).creationCode.length;
        else if (kind == DeployTypes.PRODUCT) len = type(ProductFeed).creationCode.length;
        else if (kind == DeployTypes.RATE) len = type(RateFeed).creationCode.length;
        return len + 192;
    }

    function _feed(DeployTypes.FeedNode memory n, IFeed[] memory built, uint256 i) internal returns (IFeed) {
        // EXISTING (kind 0): no launch config uses one (offline suites pass mocks). Refused unless it PROVES a capped stale
        // allowance. No transaction: the plan reads it.
        if (n.kind == DeployTypes.EXISTING) {
            if (n.source.code.length == 0) revert BadNode(i);
            (bool ok, bytes memory ret) = n.source.staticcall(abi.encodeWithSignature("MAX_ALLOWANCE_BPS()"));
            if (!ok || ret.length != 32 || abi.decode(ret, (uint256)) > 20_000) revert BadNode(i);
            return IFeed(n.source);
        }
        if (n.kind == DeployTypes.CHAINLINK) return new ChainlinkFeed(n.source, n.decimals, n.maxAge);
        if (n.kind == DeployTypes.PRODUCT) {
            if (n.a >= i || n.b >= i) revert BadNode(i);
            return new ProductFeed(built[n.a], built[n.b]);
        }
        if (n.kind == DeployTypes.RATE) {
            if (n.a >= i) revert BadNode(i);
            return new RateFeed(n.source, n.selector, n.passOneE18, built[n.a], n.cap);
        }
        revert BadNode(i);
    }
}
