// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./ParametersBase.sol";
import {ParametersRulesCommon, ILedgerAccrue, IBatchCheck} from "./common/ParametersRulesCommon.sol";

/// @notice The core's ParametersRules: ParametersRulesCommon plus its own kinds (type records, the bridge, the unbacked brake, the
/// exotic margin, its one sleeve). Run ONLY by delegatecall from Parameters.
contract ParametersRules is ParametersBase, ParametersRulesCommon {
    constructor(address timelock_) ParametersBase(timelock_, address(1)) {}

    function _validateKind(uint8 kind, bytes memory payload) internal view override {
        if (kind == SET_RISK) {
            (, bytes32 ilk, Risk memory r) = abi.decode(payload, (uint8, bytes32, Risk));
            if (!exists(ilk)) revert UnknownIlk();
            _checkRisk(_config[ilk], r);
            _checkDust(_risk[ilk].dust, r.dust);
        } else if (kind == ADD_ILK) {
            (, bytes32 ilk, Config memory c, Risk memory r) = abi.decode(payload, (uint8, bytes32, Config, Risk));
            _checkIlk(ilk, c, r);
        } else if (kind == SET_BRIDGE) {
            (, address minter) = abi.decode(payload, (uint8, address));
            // Audit wave 1: ImdUSD names the bridge once (AlreadySet), so a second proposal could never apply. Wave-5 pre-fix
            // audit wave 5: a bridge must be an ImdBridge wired to this chain (ImdUSD.checkBridge reverts otherwise, here and at apply).
            if (minter.code.length == 0 || IBridgeSettable(token).checkBridge(minter) != address(0)) revert BadConfig();
        } else if (kind == SET_UNBACKED_BRAKE) {
            (, uint64 brake) = abi.decode(payload, (uint8, uint64));
            if (brake > MAX_UNBACKED_BRAKE) revert OutOfBounds();
        } else if (kind == SET_EXOTIC_MARGIN) {
            (, uint256 margin) = abi.decode(payload, (uint8, uint256));
            if (margin > MAX_EXOTIC_MARGIN) revert OutOfBounds();
        } else if (kind == ADD_SLEEVE_ILK) {
            (, bytes32 ilk) = abi.decode(payload, (uint8, bytes32));
            if (!exists(ilk)) revert UnknownIlk();
            Config memory c = _config[ilk];
            address sleeve = blueBackstop;
            if (sleeve == address(0)) revert BadConfig();
            (address listed,, bool on) = ISleeve(sleeve).ilks(ilk);
            if (listed != address(0) && (on || listed != c.token)) revert BadConfig(); // a disabled type may be re-listed
            _checkSleeveRoom(ISleeveList(sleeve), ilk, c.token, listed);
        } else if (kind == RETIRE_SLEEVE_TOKEN) {
            // Wave-6 hub J4: the tuple `_apply` decodes, so a short payload is refused here (alone and inside a BATCH).
            (, address t,) = abi.decode(payload, (uint8, address, bool));
            address sleeve = blueBackstop;
            if (sleeve == address(0) || !ISleeve(sleeve).isToken(t)) revert BadConfig();
        } else {
            revert UnknownKind();
        }
    }

    function _applyKind(uint8 kind, bytes memory payload) internal override {
        if (kind == SET_RISK) {
            (, bytes32 ilk, Risk memory r) = abi.decode(payload, (uint8, bytes32, Risk));
            _version(ilk, _liqOf(ilk, _core(r), 0));
            _risk[ilk] = r;
            emit RiskSet(ilk, r);
        } else if (kind == ADD_ILK) {
            (, bytes32 ilk, Config memory c, Risk memory r) = abi.decode(payload, (uint8, bytes32, Config, Risk));
            _addIlk(ilk, c, r);
        } else if (kind == SET_BRIDGE) {
            (, address bridge) = abi.decode(payload, (uint8, address));
            IBridgeSettable(token).setBridge(bridge);
        } else if (kind == SET_UNBACKED_BRAKE) {
            (, uint64 brake) = abi.decode(payload, (uint8, uint64));
            unbackedBrake = brake;
            emit UnbackedBrakeSet(brake);
        } else if (kind == SET_EXOTIC_MARGIN) {
            (, uint256 margin) = abi.decode(payload, (uint8, uint256));
            exoticMargin = margin;
            emit ExoticMarginSet(margin);
        } else if (kind == ADD_SLEEVE_ILK) {
            (, bytes32 ilk) = abi.decode(payload, (uint8, bytes32));
            address sleeve = blueBackstop;
            address token = _config[ilk].token;
            _mapSleeveToken(ISleeveList(sleeve), ilk, token);
            ISleeve(sleeve).addIlk(ilk, token);
            emit SleeveIlkAdded(ilk);
        } else if (kind == RETIRE_SLEEVE_TOKEN) {
            (, address t, bool on) = abi.decode(payload, (uint8, address, bool));
            ISleeve(blueBackstop).retire(t, on);
        }
    }

    /// @dev Goal audit: interest earned so far is split at the share it was earned under.
    function _beforeSavingsShare() internal override {
        _accrueAll();
    }
}
