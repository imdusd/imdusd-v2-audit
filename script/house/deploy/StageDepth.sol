// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {DeployTypes} from "../DeployConfig.sol";
import {DeployBase} from "./DeployBase.sol";
import {ImdDepth} from "../../../src/house/feeds/ImdDepth.sol";
import {DepthSampler} from "../../../src/house/feeds/DepthSampler.sol";
import {IFeed} from "../../../src/interfaces/IFeed.sol";

/// @notice The measured IMD depth: ImdDepth + one DepthSampler per exit pool, listed before the seal.
abstract contract StageDepth is DeployBase {
    function _stageDepth(DeployTypes.Config memory cfg, Deployed memory d) internal {
        uint256 g;
        // A resume never re-points Parameters (audit wave 3, low): wired to an ImdDepth the record does not name is a Mismatch,
        // as for the sleeves, not a second wiring (the first one's hourly lows would be orphaned and the depth rule restart).
        address wired = address(d.params.imdDepth());
        if (wired != address(0) && wired != address(d.imdDepth)) revert Mismatch("Parameters points at another ImdDepth");
        if (!(_has(address(d.imdDepth)) && _ok(d.imdDepth.params() == address(d.params), "ImdDepth"))) {
            g = gasleft();
            d.imdDepth = new ImdDepth(address(d.params));
            _rec("ImdDepth", g, type(ImdDepth).creationCode.length + 32);
        }
        uint256 n = cfg.depth.samplers.length;
        if (d.samplers.length != n) {
            // Keep the recorded ones (each is still compared with its spec below): discarding the array redeployed samplers
            // the first run had already listed (audit wave 2, low).
            DepthSampler[] memory kept = new DepthSampler[](n);
            for (uint256 i; i < n && i < d.samplers.length; ++i) kept[i] = d.samplers[i];
            d.samplers = kept;
        }
        address[] memory list = new address[](n);
        for (uint256 i; i < n; ++i) {
            DeployTypes.SamplerSpec memory sp = cfg.depth.samplers[i];
            PoolKey memory key = PoolKey({
                currency0: Currency.wrap(sp.currency0),
                currency1: Currency.wrap(sp.currency1),
                fee: sp.fee,
                tickSpacing: sp.tickSpacing,
                hooks: IHooks(sp.hooks)
            });
            require(keccak256(abi.encode(key)) == sp.poolId, "depth sampler: key does not hash to its pool id");
            IFeed f0 = sp.feed0 == DeployTypes.NO_FEED ? IFeed(address(0)) : d.feeds[sp.feed0];
            IFeed f1 = sp.feed1 == DeployTypes.NO_FEED ? IFeed(address(0)) : d.feeds[sp.feed1];
            if (!(_has(address(d.samplers[i])) && _ok(_samplerIs(d.samplers[i], sp, f0, f1, cfg.poolManager), "DepthSampler"))) {
                g = gasleft();
                d.samplers[i] = new DepthSampler(
                    IPoolManager(cfg.poolManager), key, f0, f1, sp.bandBps, sp.maxDeviationTicks, sp.maxSteps, sp.soldIsToken0
                );
                _rec("DepthSampler", g, type(DepthSampler).creationCode.length + 448);
            }
            list[i] = address(d.samplers[i]);
        }
        if (address(d.params.imdDepth()) != address(d.imdDepth)) {
            g = gasleft();
            d.params.setGenesisImdDepth(address(d.imdDepth), list);
            _rec("params.setGenesisImdDepth", g, CALL_DATA + 32 * n);
        } else if (keccak256(abi.encode(d.imdDepth.samplers())) != keccak256(abi.encode(list))) {
            // A resume found ImdDepth already listing samplers: they must be the config's, in its order (audit wave 2, low:
            // a changed list redeployed samplers that were never listed, and the run sealed measuring the old ones).
            revert Mismatch("ImdDepth samplers");
        }
    }

    /// @dev A recorded sampler is kept only if it is the one this spec builds (pool, feeds, band, guard, walk bound, side).
    function _samplerIs(DepthSampler s, DeployTypes.SamplerSpec memory sp, IFeed f0, IFeed f1, address manager)
        internal
        view
        returns (bool)
    {
        return PoolId.unwrap(s.poolId()) == sp.poolId && address(s.manager()) == manager && s.feed0() == f0
            && s.feed1() == f1 && s.bandBps() == sp.bandBps && s.maxDeviationTicks() == sp.maxDeviationTicks
            && s.maxSteps() == sp.maxSteps && s.soldIsToken0() == sp.soldIsToken0;
    }
}
