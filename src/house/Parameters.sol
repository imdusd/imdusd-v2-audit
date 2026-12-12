// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./ParametersBase.sol";
import {ParametersActions} from "../common/ParametersActions.sol";
import {ParametersRules, ILedgerAccrue} from "./ParametersRules.sol";

/// @notice The house's Parameters: ParametersActions (the shared public surface) plus its type records and its own knobs at genesis
/// and downward (instant): the grace cap, the IMD depth rule, debt-cap groups, and the two sleeves with the edge premium. It
/// cannot mint.
contract Parameters is ParametersBase, ParametersActions {
    constructor(address timelock_, address wirer_, ParametersRules rules_)
        ParametersBase(timelock_, wirer_)
        ParametersActions(address(rules_))
    {}

    /// @notice The per-kind validate/apply module this contract delegate-calls (fixed).
    function rules() external view returns (ParametersRules) {
        return ParametersRules(_rules);
    }

    /// @notice Register a type at genesis, without the timelock. Only before `seal`.
    function addGenesisIlk(bytes32 ilk, Config calldata config, Risk calldata risk) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        _checkIlk(ilk, config, risk);
        _addIlk(ilk, config, risk);
    }

    /// @notice Cap the NHI-linked liquidation grace at genesis (the beta: 0). Only before `seal`; afterwards SET_MAX_LULL.
    function setGenesisMaxLull(uint256 lull) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (lull > MAX_LULL) revert OutOfBounds();
        maxLull = uint64(lull);
        emit MaxLullSet(lull);
    }

    /// @notice D1 at genesis: the depth-gated type, k and the first posted depth. Only before `seal`; the rule is not
    /// checked here (the beta's sIMD line is 0 at genesis and opens through the day-7 batch, which must satisfy it).
    function setGenesisDepthRule(bytes32 ilk, uint64 k, uint256 depth, uint256 otherLines, uint64 otherChop) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (!exists(ilk)) revert UnknownIlk();
        // A review (FR5; the deployer is an attacker until sealed): the same bound as SET_OTHER_IMD, so a wrong genesis
        // value cannot make depthLine(), _depthNeed() and every SET_OTHER_IMD apply (`otherImdLines * (1e18 + chop)`) panic
        // goal audit GPA-1 / HPL-F2: the posted depth too (depthK x depth must not overflow in depthRule / depthLine)
        if (k > MAX_DEPTH_K || otherChop > 1e18 || otherLines > type(uint128).max || depth > type(uint128).max) {
            revert OutOfBounds();
        }
        (depthIlk, depthK, depthCap, otherImdLines, otherImdChop) = (ilk, k, depth, otherLines, otherChop);
        emit DepthRuleSet(ilk, k, depth);
        emit OtherImdSet(otherLines, otherChop);
    }

    /// @notice The measured IMD depth at genesis. Only before `seal`, and once (audit wave 3, low: a second call
    /// re-pointed it); once set the posted figure is only a cap.
    function setGenesisImdDepth(address imdDepth_, address[] calldata samplers) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (address(imdDepth) != address(0) || imdDepth_.code.length == 0 || IImdDepth(imdDepth_).params() != address(this)) revert BadConfig();
        imdDepth = IImdDepth(imdDepth_);
        for (uint256 i; i < samplers.length; ++i) IImdDepth(imdDepth_).addSampler(samplers[i]);
        emit ImdDepthSet(imdDepth_);
    }

    /// @notice Unlist an IMD exit-pool sampler at once (its pool was drained or is suspect). Lowers depth only.
    function removeDepthSampler(address sampler) external onlyGovernor {
        if (address(imdDepth) == address(0)) revert OutOfBounds();
        imdDepth.removeSampler(sampler);
        _flagDepth();
    }

    /// @notice The Backstop sleeves and the edge premium, once, before the seal.
    function setGenesisBackstops(address blue, address edge, uint64 premium) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (blueBackstop != address(0) || edgeBackstop != address(0)) revert BadConfig();
        if (premium > MAX_EDGE_PREMIUM || (edge == address(0) && premium != 0)) revert OutOfBounds();
        (blueBackstop, edgeBackstop, edgePremium) = (blue, edge, premium);
        emit BackstopsSet(blue, edge, premium);
    }

    /// @notice Make `ilk` an edge type (its bid and first loss are the edge sleeve's), before the seal.
    function setGenesisEdgeIlk(bytes32 ilk) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (!exists(ilk)) revert UnknownIlk();
        if (edgeBackstop == address(0) || edgeIlk[ilk]) revert BadConfig();
        if (ledger != address(0)) ILedgerAccrue(ledger).accrue(ilk); // goal-2 LRH-1: the split moves only forward
        edgeIlk[ilk] = true;
        edgeIlks.push(ilk);
        emit EdgeIlkSet(ilk);
    }

    /// @notice Lower the edge premium at once.
    function lowerEdgePremium(uint64 premium) external onlyGovernor {
        if (premium >= edgePremium) return; // a no-op, never a revert
        // Goal-2 LRH-1 (sibling): interest already earned keeps the premium it was earned at (SET_EDGE_PREMIUM settles too)
        for (uint256 i; i < edgeIlks.length; ++i) ILedgerAccrue(ledger).accrue(edgeIlks[i]);
        edgePremium = premium;
        emit EdgePremiumSet(premium);
    }

    /// @notice Stop a sleeve's standing bid on a type at once (the safe direction; liquidations fall back to the
    /// caller/auction path). ADD_SLEEVE_ILK (48h) lists it again. On an EDGE type it also ends the type's first-loss cover
    /// and its edge capacity reads 0, so while any edge debt exists every borrow and charged rate change on that type
    /// reverts (`EdgeCapacityExceeded`) until the re-listing. A re-listing restarts the type's bootstrap allowance
    /// (`listedAt`, `genesisLine`): edge capacity is bounded by vested imdUSD only as far as the Safe does not re-list.
    function disableSleeveIlk(bytes32 ilk, bool edge) external onlyGovernor {
        address sleeve = edge ? edgeBackstop : blueBackstop;
        if (sleeve == address(0)) revert BadConfig();
        ISleeve(sleeve).disableIlk(ilk);
        emit SleeveIlkDisabled(ilk, edge);
    }

    function edgeIlkCount() external view returns (uint256) {
        return edgeIlks.length;
    }

    /// lowerOtherImdLines (an instant act) was REMOVED (audit wave 2, low): less exposure counted on other chains is more room
    /// here, so it could only ever widen the sIMD line; wave 1 refused it while the depth line bound, but a lower made while
    /// depth was slack still raised the enforced line once depth fell, without the timelock. SET_OTHER_IMD (48h) changes it.

    // ---------------------------------------------------------------- D1: instant lowering (governor, no delay)

    /// @notice Lower the depth-gated type's line at once. It stops new draws and, because the line binds the cooldown
    /// premium too, an in-cooldown rate change; repay, deposit, redemption and liquidation carry on.
    function lowerDepthLine(uint128 line) external onlyGovernor {
        if (depthIlk == bytes32(0)) revert OutOfBounds();
        _lowerLine(depthIlk, line);
    }

    /// @notice Lower k at once.
    function lowerDepthK(uint64 k) external onlyGovernor {
        if (depthIlk == bytes32(0)) revert OutOfBounds();
        if (k >= depthK) return; // a no-op, never a revert
        depthK = k;
        emit DepthKSet(k);
        _flagDepth();
    }

    /// @notice Post a LOWER depth ceiling at once (a higher one, or none, goes through SET_DEPTH and the timelock). With no
    /// ImdDepth the posted figure IS the depth, so 0 means zero, not "no ceiling" (audit wave 1).
    function postLowerDepth(uint256 depth) external onlyGovernor {
        // goal-2 LRH-3: bounded like every other writer of the depth (SET_DEPTH, setGenesisDepthRule; GPA-1)
        if (depthIlk == bytes32(0) || depth == 0 || depth > type(uint128).max) revert OutOfBounds();
        // a figure not below the posted ceiling is a no-op, never a revert
        if ((depthCap != 0 || address(imdDepth) == address(0)) && depth >= depthCap) return;
        depthCap = depth;
        emit DepthPosted(depth);
        _flagDepth();
    }

    /// @notice Put a type in a debt-cap group, and set a group's line, at genesis. Only before `seal`; afterwards only
    /// SET_GROUP / SET_GROUP_LINE (48h) move them.
    function setGenesisGroup(bytes32 ilk, uint8 group, uint256 line) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        _checkGroup(ilk, group, line);
        _setGroup(ilk, group, line);
    }

    // ---------------------------------------------------------------- views

    function config(bytes32 ilk) external view returns (Config memory) {
        return _config[ilk];
    }

    /// @notice A type's risk. For the depth-gated type `line` is min(stored line, `depthLine()`): the rule binds live.
    /// Governance reads the STORED line through `storedRisk`.
    function risk(bytes32 ilk) external view returns (Risk memory r) {
        r = _risk[ilk];
        if (ilk == depthIlk && ilk != bytes32(0)) {
            uint256 dl = depthLine();
            if (dl < r.line) r.line = uint128(dl);
        }
    }

    function storedRisk(bytes32 ilk) external view returns (Risk memory) {
        return _risk[ilk];
    }

    /// @notice The type's debt-cap group (0 = none) and that group's line.
    function groupCap(bytes32 ilk) external view returns (uint8 group, uint256 line) {
        group = groupOf[ilk];
        line = groupLine[group];
    }

    function _validateAtApply(uint256 id, bytes memory payload) internal override(Governed, ParametersActions) {
        ParametersActions._validateAtApply(id, payload);
    }

    function _lineLowered(bytes32 ilk) internal override {
        emit RiskSet(ilk, _risk[ilk]);
        if (ilk == depthIlk) _flagDepth();
    }
}
