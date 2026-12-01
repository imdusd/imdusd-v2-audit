// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./ParametersBase.sol";
import {ParametersRules} from "./ParametersRules.sol";

/// @notice Collateral types ("ilks") and every economic knob, each bounded in source, behind a 48h timelock.
/// @dev What governance can and cannot do, which is the point of this contract:
///  - CAN: tune a type's risk values inside the bounds below; add a new type;
///    set the bridge minter once; set the savers' share of interest
///    within 0-50% (MAX_SAVINGS_SHARE), at most 10 points per change (MAX_SAVINGS_STEP); open a fee-note series
///    (tenor 30/90/180 days, discount <= 10%, a size cap); move a capped chain's `chainLine` within MAX_CHAIN_LINE
///    (never uncap it). Freezing a type is `line = 0`. The risk-reducing direction is INSTANT by the governor, also
///    after the seal (the `lower*` acts, `disableSleeveIlk`); raising waits 48h.
///  - CANNOT: change a type's token, custody (join) or price feeds once registered (v1's rule: a feed
///    that breaks is wound down, never re-pointed), seize collateral, or mint directly. It CAN create a borrowable type
///    (ADD_ILK takes any token, join and feeds whose views report the wiring), so the reach of a compromised Safe is a new
///    type, 48 h in public, inside the chain line.
/// Genesis types are registered by the deployer (`wirer`) before `seal()`, so a launch does not wait
/// 48h per type; after sealing only the timelock can add one.
contract Parameters is ParametersBase {
    /// @notice The per-kind validate/apply module this contract delegate-calls (fixed).
    ParametersRules public immutable rules;

    /// @param rules_ The ParametersRules module, deployed beforehand by the deployer (audit wave 3: deployed here it put its
    /// whole creation code in this contract's init code, 762 bytes under EIP-3860). It must serve the same governor (its
    /// GovernedByKind immutable runs in this context); the deployment checks its code (DeployBase, Check.s.sol / verify.py).
    constructor(address governor_, address wirer_, ParametersRules rules_) ParametersBase(governor_, wirer_) {
        if (address(rules_).code.length == 0 || rules_.governor() != governor_) revert BadConfig();
        rules = rules_;
    }

    function wire(address ledger_, address token_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (ledger != address(0)) revert AlreadyWired();
        if (ledger_.code.length == 0 || token_.code.length == 0) revert BadConfig();
        ledger = ledger_;
        token = token_;
    }

    /// @notice Register a type at genesis, without the timelock. Only before `seal`.
    function addGenesisIlk(bytes32 ilk, Config calldata config, Risk calldata risk) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        _checkIlk(ilk, config, risk);
        _addIlk(ilk, config, risk);
    }

    /// @notice Name the sImdUSD vault and its starting share. Only before `seal`; the vault is then fixed
    /// and only its share moves, through the timelock (0 switches the savings rate off).
    function setGenesisSavings(address vault, uint64 share) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (token == address(0) || vault.code.length == 0 || IAssetView(vault).asset() != token) revert BadConfig();
        if (share > MAX_SAVINGS_SHARE) revert OutOfBounds();
        savings = vault;
        savingsShare = share;
        emit SavingsSet(vault, share);
    }

    /// @notice Name the fee-notes contract at genesis. Only before `seal`; fixed afterwards. Opening a series is
    /// always a timelocked proposal (OPEN_NOTE_SERIES), never a genesis act.
    function setGenesisNotes(address notes_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (
            token == address(0) || notes_.code.length == 0 || INoteSeries(notes_).token() != token
                || INoteSeries(notes_).params() != address(this)
        ) revert BadConfig();
        notes = notes_;
        emit NotesSet(notes_);
    }

    /// @notice Cap this chain's total debt at genesis. Only before `seal`; afterwards only SET_CHAIN_LINE moves it.
    function setGenesisChainLine(uint256 line) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (line > MAX_CHAIN_LINE) revert OutOfBounds();
        chainCapped = true;
        chainLine = uint128(line);
        emit ChainLineSet(line);
    }

    /// @notice The exotic margin at genesis (SET_EXOTIC_MARGIN). Only before `seal`.
    function setGenesisExoticMargin(uint256 margin) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (margin > MAX_EXOTIC_MARGIN) revert OutOfBounds();
        exoticMargin = margin;
        emit ExoticMarginSet(margin);
    }

    /// @notice A type's borrow price ceiling at genesis (0 = none). Only before `seal`; afterwards `lowerCap` / SET_CAP.
    function setGenesisCap(bytes32 ilk, uint256 cap_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (!exists(ilk)) revert UnknownIlk();
        _setCap(ilk, cap_);
    }

    /// @notice The Backstop sleeve, once, before the seal.
    function setGenesisBackstops(address blue) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (blueBackstop != address(0)) revert BadConfig();
        blueBackstop = blue;
        emit BackstopsSet(blue);
    }

    /// @notice A type's liquidation target buffer at genesis (0 = close in full). Afterwards SET_TARGET.
    function setGenesisTarget(bytes32 ilk, uint64 buffer) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed();
        if (!exists(ilk)) revert UnknownIlk();
        if (buffer > MAX_TARGET_BUFFER) revert OutOfBounds();
        targetBuffer[ilk] = buffer;
        emit TargetSet(ilk, buffer);
    }

    /// @notice Stop the sleeve's standing bid on a type at once (the safe direction; liquidations fall back to the
    /// caller path). ADD_SLEEVE_ILK (48h) lists it again.
    function disableSleeveIlk(bytes32 ilk) external onlyGovernor {
        address sleeve = blueBackstop;
        if (sleeve == address(0)) revert BadConfig();
        _cancelPending(ADD_SLEEVE_ILK, ilk); // or anyone's applyPending would undo the stop
        ISleeve(sleeve).disableIlk(ilk);
        emit SleeveIlkDisabled(ilk);
    }

    /// @notice Set a ceiling on a type with none, or lower one, at once. Every adjust that is not a de-risking
    /// repay-and-withdraw is measured at the borrow price min(low, cap), so a low cap also refuses plain collateral
    /// withdrawals from an indebted position (repay first) until SET_CAP lifts it; repay, deposit, redemption and
    /// liquidation are unaffected.
    /// Refused below 1/100 of the live low (a unit error, e.g. a per-token figure for an 8-decimal token).
    /// A cap at or above the one standing (set by a matured tightening a stranger applied first, or
    /// already there) is a no-op, never a revert; the pending SET_CAP it would fight is dropped either way.
    function lowerCap(bytes32 ilk, uint256 cap_) external onlyGovernor {
        if (!exists(ilk)) revert UnknownIlk();
        if (cap_ == 0 || cap_ < _liveLow(ilk) / 100) revert OutOfBounds(); // a unit error, not a tightening
        _cancelPending(SET_CAP, ilk);
        uint256 cur = cap[ilk];
        if (cur == 0 || cap_ < cur) _setCap(ilk, cap_);
    }


    /// @notice Lower ANY type's line at once (a type that has just booked bad debt must be stoppable without a
    /// 48h wait). Strictly lowering; raising stays a SET_RISK proposal. It stops new draws and, because the line binds the
    /// cooldown premium too, an in-cooldown rate change; repay, deposit, redemption and liquidation carry on.
    function lowerLine(bytes32 ilk, uint128 line) external onlyGovernor {
        if (!exists(ilk)) revert UnknownIlk();
        _lowerLine(ilk, line);
    }

    /// @dev Never reverts on a line already at or below `line` (a no-op); the pending SET_RISK for the type is
    /// dropped either way.
    function _lowerLine(bytes32 ilk, uint128 line) private {
        _cancelPending(SET_RISK, ilk);
        if (line >= _risk[ilk].line) return;
        _risk[ilk].line = line;
        emit RiskSet(ilk, _risk[ilk]);
    }

    /// @notice Lower the exotic margin at once (raising is SET_EXOTIC_MARGIN, 48 h): exotic losses brake core borrowing
    /// sooner. A no-op at or above the margin in force, never a revert.
    function lowerExoticMargin(uint256 margin) external onlyGovernor {
        _cancelPending(SET_EXOTIC_MARGIN, 0);
        if (margin >= exoticMargin) return;
        exoticMargin = margin;
        emit ExoticMarginSet(margin);
    }

    /// @notice Tighten the unbacked-supply brake at once (loosening is SET_UNBACKED_BRAKE, 48h).
    function lowerUnbackedBrake(uint64 brake) external onlyGovernor {
        _cancelPending(SET_UNBACKED_BRAKE, 0);
        if (brake >= unbackedBrake) return; // a no-op, never a revert
        unbackedBrake = brake;
        emit UnbackedBrakeSet(brake);
    }

    /// @dev An instant lower wins over every older proposal that would change the same field. It cancels the
    /// pending slot carrying `kind` (its own slot, or the BATCH carrying it), and for a per-type field (`ilk` != 0: SET_RISK's
    /// line, SET_CAP) only when that proposal touches this type. The Safe re-proposes whatever else the batch carried.
    function _cancelPending(uint8 kind, bytes32 ilk) private {
        if (locked & (uint256(1) << kind) == 0) return;
        uint8 slot = pendingKinds & (uint256(1) << kind) != 0 ? kind : BATCH;
        if (ilk != bytes32(0) && !_touches(_slots[slot].payload, kind, ilk)) return;
        cancel(slot); // the caller is the governor (every lower is onlyGovernor)
    }

    function _touches(bytes memory p, uint8 kind, bytes32 ilk) private pure returns (bool) {
        // Every per-type payload has a kind word and an ilk word; a shorter item names no type, and must never make an
        // instant lower revert (audit wave 1: one malformed batch item blocked every type's brakes).
        if (p.length < 64) return false;
        (uint8 k, bytes32 i) = abi.decode(p, (uint8, bytes32));
        if (k == BATCH) {
            (, bytes[] memory items) = abi.decode(p, (uint8, bytes[]));
            for (uint256 j; j < items.length; ++j) {
                if (_touches(items[j], kind, ilk)) return true;
            }
            return false;
        }
        return k == kind && i == ilk;
    }

    /// @notice End genesis. From here on the wirer has no power; every change is the timelock's, except the governor's
    /// instant risk-reducing acts (the `lower*` functions, `disableSleeveIlk`).
    function seal() external {
        if (msg.sender != wirer) revert Unauthorized();
        if (sealed_) revert Sealed(); // one-shot: a second seal would restart every type's redemption base rate
        if (ledger == address(0)) revert BadConfig();
        sealed_ = true;
        sealedAt = uint64(block.timestamp);
    }

    /// @notice When a type went live: the seal for a genesis type, its addition for a later one; 0 before the seal.
    /// The Redeemer starts each type's redemption base rate at LISTING_BASE (0.5%) from this moment (audit wave 2; it was the cap).
    function listedAt(bytes32 ilk) external view returns (uint256) {
        if (!sealed_) return 0;
        uint256 a = _addedAt[ilk];
        return a > sealedAt ? a : sealedAt;
    }

    // ---------------------------------------------------------------- views

    function config(bytes32 ilk) external view returns (Config memory) {
        return _config[ilk];
    }

    /// @notice A type's risk (the stored risk, as `storedRisk`).
    function risk(bytes32 ilk) external view returns (Risk memory r) {
        r = _risk[ilk];
    }

    /// @notice The newest liquidation-risk version of a type: what a position binds to when it takes on risk.
    function riskVersion(bytes32 ilk) external view returns (uint256) {
        return _versions[ilk].length - 1;
    }

    /// @notice The mat and chop that bind a position on version `v` now: its own version, or the newest version whose
    /// `bindAt` has passed if that is later.
    function liqRisk(bytes32 ilk, uint256 v) external view returns (uint256 mat, uint256 chop) {
        LiqRisk[] storage vs = _versions[ilk];
        uint256 n = vs.length;
        uint256 e = v < n ? v : n - 1;
        for (uint256 i = n - 1; i > e; --i) {
            if (vs[i].bindAt <= block.timestamp) {
                e = i;
                break;
            }
        }
        LiqRisk storage x = vs[e];
        return (x.mat, x.chop);
    }

    function storedRisk(bytes32 ilk) external view returns (Risk memory) {
        return _risk[ilk];
    }


    /// @notice Where the Ledger sends savers' interest, and what share of it.
    function savingsSplit() external view returns (address, uint256) {
        return (savings, savingsShare);
    }

    function chainCap() external view returns (bool, uint256) {
        return (chainCapped, chainLine);
    }

    function ilkCount() external view returns (uint256) {
        return ilks.length;
    }

    // ---------------------------------------------------------------- governance







    // ---------------------------------------------------------------- checks

    // ---------------------------------------------------------------- governance (in ParametersRules)

    /// @notice A BATCH's check at propose. Property (audit waves 2 and 3, low): every item is checked against the items before
    /// it, and the check fits one transaction. ONE in-order dry run, rolled back: each item is validated and applied on the
    /// state the earlier items left, and an item that fails there is skipped (its own frame is rolled back) and recorded.
    /// Then each recorded item is dry-run ALONE against the state before the batch: if it applies alone, an earlier item
    /// broke it: refused (BadConfig); if it fails alone too it is waiting on state (a retire before its feed stops), as a single proposal may: allowed. At most n + (failures) item applications (wave 2's version
    /// re-ran every prefix: quadratic, 17.85M gas for 8 items, and it stopped at the first waiting item).
    /// Residual: a waiting item is skipped in the dry run, so a later item that only the waiting item (once applicable)
    /// would break is not caught at propose; the apply then reverts as a whole and the Safe cancels.
    /// Only this contract may call it (ParametersRules' BATCH check runs in this context).
    function checkBatch(bytes[] calldata items) external {
        if (msg.sender != address(this)) revert Unauthorized();
        uint256 all = (uint256(1) << items.length) - 1;
        uint256 failed = _dry(items, 0);
        for (uint256 i; failed != 0; ++i) {
            uint256 bit = uint256(1) << i;
            if (failed & bit == 0) continue;
            failed &= ~bit;
            if (_dry(items, all & ~bit) == 0) revert BadConfig();
        }
    }

    /// @notice Validate and apply, in order, every item whose bit is clear in `skip`, skipping (rolling back) any that fails;
    /// always revert `DryRunDone(failed)`, the bit set of items that failed. Self only.
    function dryRun(bytes[] calldata items, uint256 skip) external {
        if (msg.sender != address(this)) revert Unauthorized();
        uint256 failed;
        for (uint256 i; i < items.length; ++i) {
            if (skip & (uint256(1) << i) != 0) continue;
            if (
                !_try(abi.encodeCall(ParametersRules.validateKind, (items[i])))
                    || !_try(abi.encodeCall(ParametersRules.applyKind, (items[i])))
            ) failed |= uint256(1) << i;
        }
        revert DryRunDone(failed);
    }

    /// @dev The failed set of a dry run; anything but `DryRunDone` (out of gas, a revert outside the items) is all failed.
    function _dry(bytes[] calldata items, uint256 skip) private returns (uint256) {
        (, bytes memory ret) = address(this).call(abi.encodeCall(this.dryRun, (items, skip)));
        if (ret.length != 36 || bytes4(ret) != DryRunDone.selector) return type(uint256).max;
        uint256 failed;
        assembly ("memory-safe") {
            failed := mload(add(ret, 36))
        }
        return failed;
    }

    /// @dev Run `data` in ParametersRules on this contract's storage; false (its changes rolled back) if it reverts.
    function _try(bytes memory data) private returns (bool ok) {
        address m = address(rules);
        assembly ("memory-safe") {
            ok := delegatecall(gas(), m, add(data, 0x20), mload(data), 0, 0)
        }
    }

    /// @dev At application a BATCH is not dry-run again: its apply validates and applies each item in order and reverts as a
    /// whole on the first that fails (audit wave 3: the re-run doubled the apply's gas).
    function _validateAtApply(bytes memory payload) internal override {
        if (abi.decode(payload, (uint8)) != BATCH) _validate(payload);
    }

    function _validate(bytes memory payload) internal override {
        _delegate(abi.encodeCall(ParametersRules.validateKind, (payload)));
    }

    function _apply(bytes memory payload) internal override {
        _delegate(abi.encodeCall(ParametersRules.applyKind, (payload)));
    }

    /// @dev Run `data` in ParametersRules on this contract's storage; bubble any revert unchanged.
    function _delegate(bytes memory data) private {
        address m = address(rules);
        assembly ("memory-safe") {
            let ok := delegatecall(gas(), m, add(data, 0x20), mload(data), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
        }
    }
}
