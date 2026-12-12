// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./ParametersBase.sol";
import {ParametersActions} from "./common/ParametersActions.sol";
import {ParametersRules} from "./ParametersRules.sol";

/// @notice The core's Parameters: ParametersActions (the shared public surface) plus its type records, the exotic margin, the
/// unbacked brake and its one Backstop sleeve. It can also set the bridge once and the savers' share of interest, and it never
/// mints directly; ADD_ILK CAN create a borrowable type, so the reach of a compromised Safe is a new type, 48 h in public,
/// inside the chain line.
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

    /// @notice The exotic margin at genesis (SET_EXOTIC_MARGIN). Only before `seal`.
    function setGenesisExoticMargin(uint256 margin) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (margin > MAX_EXOTIC_MARGIN) revert OutOfBounds();
        exoticMargin = margin;
        emit ExoticMarginSet(margin);
    }

    /// @notice The Backstop sleeve, once, before the seal.
    function setGenesisBackstops(address blue) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (blueBackstop != address(0)) revert BadConfig();
        blueBackstop = blue;
        emit BackstopsSet(blue);
    }

    /// @notice Stop the sleeve's standing bid on a type at once (the safe direction; liquidations fall back to the
    /// caller path). ADD_SLEEVE_ILK (48h) lists it again.
    function disableSleeveIlk(bytes32 ilk) external onlyGovernor {
        address sleeve = blueBackstop;
        if (sleeve == address(0)) revert BadConfig();
        ISleeve(sleeve).disableIlk(ilk);
        emit SleeveIlkDisabled(ilk);
    }

    /// @notice Lower the exotic margin at once (raising is SET_EXOTIC_MARGIN, 48 h): exotic losses brake core borrowing
    /// sooner. A no-op at or above the margin in force, never a revert.
    function lowerExoticMargin(uint256 margin) external onlyGovernor {
        if (margin >= exoticMargin) return;
        exoticMargin = margin;
        emit ExoticMarginSet(margin);
    }

    /// @notice Tighten the unbacked-supply brake at once (loosening is SET_UNBACKED_BRAKE, 48h).
    function lowerUnbackedBrake(uint64 brake) external onlyGovernor {
        if (brake >= unbackedBrake) return; // a no-op, never a revert
        unbackedBrake = brake;
        emit UnbackedBrakeSet(brake);
    }

    // ---------------------------------------------------------------- views

    function config(bytes32 ilk) external view returns (Config memory) {
        return _config[ilk];
    }

    /// @notice A type's risk (the stored risk, as `storedRisk`).
    function risk(bytes32 ilk) external view returns (Risk memory r) {
        r = _risk[ilk];
    }

    function storedRisk(bytes32 ilk) external view returns (Risk memory) {
        return _risk[ilk];
    }

    function _validateAtApply(uint256 id, bytes memory payload) internal override(Governed, ParametersActions) {
        ParametersActions._validateAtApply(id, payload);
    }

    function _lineLowered(bytes32 ilk) internal override {
        emit RiskSet(ilk, _risk[ilk]);
    }
}
